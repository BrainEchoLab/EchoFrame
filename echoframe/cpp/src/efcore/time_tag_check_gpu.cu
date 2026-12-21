#include "time_tag_check_gpu.cuh"

#include <algorithm>
#include <cstdlib>

#include "../cuda/cuda_error.h"

namespace EchoFrame {

namespace {

__device__ inline uint32_t loadTag(const int16_t *rf, int64_t rows,
                                   int64_t nSamples, int64_t channel,
                                   int64_t event) {
    const int16_t *p = rf + channel * rows + event * nSamples;
    return static_cast<uint32_t>(static_cast<uint16_t>(p[0])) |
           (static_cast<uint32_t>(static_cast<uint16_t>(p[1])) << 16);
}

// One block per event, one thread per channel (looping if there are more).
__global__ void timeTagKernel(const int16_t *rf, TimeTagLayout layout,
                              uint32_t *endTags,
                              TimeTagDeviceSummary *summary) {
    const int64_t event = blockIdx.x;
    const int64_t rows = layout.nEvents * layout.nSamples;
    const uint32_t tag0 = loadTag(rf, rows, layout.nSamples, 0, event);

    uint32_t spread = 0;
    for (int64_t c = threadIdx.x; c < layout.nChannels; c += blockDim.x) {
        const uint32_t tag = loadTag(rf, rows, layout.nSamples, c, event);
        if (event == 0) endTags[c] = tag;
        if (event == layout.nEvents - 1) endTags[layout.nChannels + c] = tag;
        const int32_t d = static_cast<int32_t>(tag - tag0);
        spread = max(spread, d < 0 ? 0u - static_cast<uint32_t>(d)
                                   : static_cast<uint32_t>(d));
    }

    for (int offset = 16; offset > 0; offset >>= 1) {
        spread = max(spread, __shfl_down_sync(0xFFFFFFFFu, spread, offset));
    }
    __shared__ uint32_t warpMax[32];
    if ((threadIdx.x & 31) == 0) warpMax[threadIdx.x >> 5] = spread;
    __syncthreads();
    if (threadIdx.x < 32) {
        const int nWarps = (blockDim.x + 31) >> 5;
        uint32_t v = threadIdx.x < nWarps ? warpMax[threadIdx.x] : 0;
        for (int offset = 16; offset > 0; offset >>= 1) {
            v = max(v, __shfl_down_sync(0xFFFFFFFFu, v, offset));
        }
        if (threadIdx.x == 0 && v > 0) {
            atomicAdd(&summary->nDisagree, 1u);
            atomicMax(&summary->firstDisagreeInverse,
                      0xFFFFFFFFu - static_cast<uint32_t>(event));
            atomicMax(&summary->maxSpread, v);
        }
    }

    // The step to the next event, on channel 0. Where the channels agree it is
    // the same on every channel, and where they do not the ensemble is
    // corrupted anyway.
    if (threadIdx.x == 0 && event + 1 < layout.nEvents) {
        const int32_t step = static_cast<int32_t>(
            loadTag(rf, rows, layout.nSamples, 0, event + 1) - tag0);
        const uint32_t biased = static_cast<uint32_t>(step) ^ 0x80000000u;
        const unsigned long long eventKey =
            0xFFFFFFFFu - static_cast<uint32_t>(event);
        atomicMax(&summary->maxStepKey,
                  (static_cast<unsigned long long>(biased) << 32) | eventKey);
        atomicMax(&summary->minStepKey,
                  (static_cast<unsigned long long>(~biased) << 32) | eventKey);
    }
}

}  // namespace

TimeTagGpuChecker::~TimeTagGpuChecker() { release(); }

void TimeTagGpuChecker::release() {
    // Not gpuErrchk: this runs from the destructor, and the context may be
    // gone.
    if (mDeviceEnd) cudaFree(mDeviceEnd);
    if (mDeviceSummary) cudaFree(mDeviceSummary);
    if (mHostEnd) cudaFreeHost(mHostEnd);
    if (mHostSummary) cudaFreeHost(mHostSummary);
    if (mStart) cudaEventDestroy(mStart);
    if (mDone) cudaEventDestroy(mDone);
    mDeviceEnd = nullptr;
    mDeviceSummary = nullptr;
    mHostEnd = nullptr;
    mHostSummary = nullptr;
    mStart = nullptr;
    mDone = nullptr;
    mCapacity = 0;
}

void TimeTagGpuChecker::ensureCapacity(int64_t nChannels) {
    if (mCapacity >= nChannels && mStart != nullptr) return;
    release();
    gpuErrchk(cudaMalloc(&mDeviceEnd, 2 * nChannels * sizeof(uint32_t)));
    gpuErrchk(cudaMalloc(&mDeviceSummary, sizeof(TimeTagDeviceSummary)));
    gpuErrchk(cudaMallocHost(&mHostEnd, 2 * nChannels * sizeof(uint32_t)));
    gpuErrchk(cudaMallocHost(&mHostSummary, sizeof(TimeTagDeviceSummary)));
    gpuErrchk(cudaEventCreate(&mStart));
    gpuErrchk(cudaEventCreate(&mDone));
    mCapacity = nChannels;
}

void TimeTagGpuChecker::launch(const int16_t *dRf, const TimeTagLayout &layout,
                               cudaStream_t stream) {
    mPending = false;
    // One block per event, and a grid holds at most 2^31 - 1 of them.
    if (dRf == nullptr || layout.nSamples < 2 || layout.nEvents < 2 ||
        layout.nEvents > 0x7FFFFFFF || layout.nChannels < 1) {
        return;
    }
    ensureCapacity(layout.nChannels);
    mLayout = layout;

    const int block = static_cast<int>(
        std::min<int64_t>(256, (layout.nChannels + 31) / 32 * 32));
    gpuErrchk(cudaEventRecord(mStart, stream));
    gpuErrchk(cudaMemsetAsync(mDeviceSummary, 0, sizeof(TimeTagDeviceSummary),
                              stream));
    timeTagKernel<<<static_cast<unsigned>(layout.nEvents), block, 0, stream>>>(
        dRf, layout, mDeviceEnd, mDeviceSummary);
    gpuErrchk(cudaPeekAtLastError());
    gpuErrchk(cudaMemcpyAsync(mHostSummary, mDeviceSummary,
                              sizeof(TimeTagDeviceSummary),
                              cudaMemcpyDeviceToHost, stream));
    gpuErrchk(cudaMemcpyAsync(mHostEnd, mDeviceEnd,
                              2 * layout.nChannels * sizeof(uint32_t),
                              cudaMemcpyDeviceToHost, stream));
    gpuErrchk(cudaEventRecord(mDone, stream));
    mPending = true;
}

TimeTagSummary TimeTagGpuChecker::collect() {
    TimeTagSummary summary;
    if (!mPending) return summary;
    mPending = false;
    gpuErrchk(cudaEventSynchronize(mDone));

    float elapsedMs = 0.0f;
    gpuErrchk(cudaEventElapsedTime(&elapsedMs, mStart, mDone));

    const TimeTagDeviceSummary &d = *mHostSummary;
    const int64_t nChannels = mLayout.nChannels;
    summary.valid = true;
    summary.elapsedMs = elapsedMs;
    summary.nChannelDisagreements = d.nDisagree;
    summary.firstDisagreeingEvent =
        d.firstDisagreeInverse == 0
            ? -1
            : static_cast<int64_t>(0xFFFFFFFFu - d.firstDisagreeInverse);
    summary.maxChannelSpreadTicks = d.maxSpread;

    if (d.maxStepKey != 0) {
        const uint32_t biased = static_cast<uint32_t>(d.maxStepKey >> 32);
        summary.maxStepTicks = static_cast<int32_t>(biased ^ 0x80000000u);
        summary.maxStepEvent = static_cast<int64_t>(
            0xFFFFFFFFu - static_cast<uint32_t>(d.maxStepKey));
    }
    if (d.minStepKey != 0) {
        const uint32_t biased = ~static_cast<uint32_t>(d.minStepKey >> 32);
        summary.minStepTicks = static_cast<int32_t>(biased ^ 0x80000000u);
        summary.minStepEvent = static_cast<int64_t>(
            0xFFFFFFFFu - static_cast<uint32_t>(d.minStepKey));
    }

    // The span of every channel, from the tags of its first and last event.
    summary.firstTick = mHostEnd[0];
    summary.lastTick = mHostEnd[nChannels];
    const int64_t span0 =
        static_cast<int32_t>(mHostEnd[nChannels] - mHostEnd[0]);
    uint32_t maxSpanDifference = 0;
    for (int64_t c = 1; c < nChannels; ++c) {
        const int64_t span =
            static_cast<int32_t>(mHostEnd[nChannels + c] - mHostEnd[c]);
        maxSpanDifference = std::max<uint32_t>(
            maxSpanDifference, static_cast<uint32_t>(std::llabs(span - span0)));
    }
    summary.maxSpanDifferenceTicks = maxSpanDifference;
    return summary;
}

}  // namespace EchoFrame
