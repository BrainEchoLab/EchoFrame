// Times the GPU time-tag check on an ensemble of realistic size, next to the
// host-to-device copy it follows. Needs a CUDA GPU, but no MATLAB.
//
//   nvcc -std=c++17 -O3 -I .. time_tag_check_gpu_bench.cu
//   ../time_tag_check_gpu.cu ../time_tag_check.cpp -o time_tag_check_gpu_bench
//   ./time_tag_check_gpu_bench [nSamples nTX nRepeats nChannels]
//
// The defaults are the clinic protocol: 512 samples, 30 angles, 300 repeats and
// 128 channels, an ensemble of about 1.18 GB.

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <vector>

#include <cuda_runtime.h>

#include "time_tag_check_gpu.cuh"

using namespace EchoFrame;
using Clock = std::chrono::steady_clock;

namespace {

void cudaOk(cudaError_t error, const char *what) {
    if (error != cudaSuccess) {
        std::printf("%s: %s\n", what, cudaGetErrorString(error));
        std::exit(2);
    }
}

struct Stats {
    double min, median, max;
};

Stats summarise(std::vector<double> &v) {
    std::sort(v.begin(), v.end());
    return {v.front(), v[v.size() / 2], v.back()};
}

}  // namespace

int main(int argc, char **argv) {
    TimeTagLayout layout;
    layout.nSamples = argc > 1 ? std::atoll(argv[1]) : 512;
    const int64_t nTX = argc > 2 ? std::atoll(argv[2]) : 30;
    const int64_t nRepeats = argc > 3 ? std::atoll(argv[3]) : 300;
    layout.nChannels = argc > 4 ? std::atoll(argv[4]) : 128;
    layout.nEvents = nTX * nRepeats;

    cudaDeviceProp prop;
    cudaOk(cudaGetDeviceProperties(&prop, 0), "device");
    const size_t samples = static_cast<size_t>(
        layout.nSamples * layout.nEvents * layout.nChannels);
    std::printf("%s, %.0f MB L2\n", prop.name, prop.l2CacheSize / 1048576.0);
    std::printf(
        "ensemble: %lld samples x %lld events x %lld channels = %.2f GB\n",
        static_cast<long long>(layout.nSamples),
        static_cast<long long>(layout.nEvents),
        static_cast<long long>(layout.nChannels), samples * 2.0 / 1e9);

    int16_t *host = nullptr;
    int16_t *device = nullptr;
    cudaOk(cudaMallocHost(&host, samples * sizeof(int16_t)),
           "pinned host buffer");
    cudaOk(cudaMalloc(&device, samples * sizeof(int16_t)), "device buffer");
    std::mt19937 generator(1);
    std::uniform_int_distribution<int> noise(-3000, 3000);
    for (size_t i = 0; i < samples; ++i)
        host[i] = static_cast<int16_t>(noise(generator));
    const double periodTicks = 67e-6 / Beamform::kDefaultTimeTagTickSeconds;
    const int64_t rows = layout.nEvents * layout.nSamples;
    for (int64_t c = 0; c < layout.nChannels; ++c) {
        for (int64_t e = 0; e < layout.nEvents; ++e) {
            const uint32_t tick =
                1000000 + static_cast<uint32_t>(e * periodTicks);
            int16_t *p = host + c * rows + e * layout.nSamples;
            p[0] = static_cast<int16_t>(static_cast<uint16_t>(tick & 0xFFFF));
            p[1] = static_cast<int16_t>(static_cast<uint16_t>(tick >> 16));
        }
    }

    std::vector<double> copies;
    for (int i = 0; i < 8; ++i) {
        const auto t0 = Clock::now();
        cudaOk(cudaMemcpy(device, host, samples * sizeof(int16_t),
                          cudaMemcpyHostToDevice),
               "upload");
        copies.push_back(
            std::chrono::duration<double, std::milli>(Clock::now() - t0)
                .count());
    }
    const Stats copy = summarise(copies);
    std::printf(
        "host-to-device copy of the ensemble: %.1f ms (min %.1f, max %.1f)\n\n",
        copy.median, copy.min, copy.max);

    void *flush = nullptr;
    const size_t flushBytes = 512ull << 20;
    cudaOk(cudaMalloc(&flush, flushBytes), "flush buffer");

    TimeTagGpuChecker gpu;
    std::vector<double> gpuMs, wallUs;
    bool flagged = false;
    for (int i = 0; i < 100; ++i) {
        // Evict the L2 first, as the copy would have left it.
        cudaOk(cudaMemset(flush, i & 0xFF, flushBytes), "flush");
        cudaOk(cudaDeviceSynchronize(), "sync");
        const auto t0 = Clock::now();
        gpu.launch(device, layout);
        const TimeTagSummary summary = gpu.collect();
        wallUs.push_back(
            std::chrono::duration<double, std::micro>(Clock::now() - t0)
                .count());
        gpuMs.push_back(summary.elapsedMs * 1000.0);
        flagged = flagged || summary.nChannelDisagreements > 0;
    }
    const Stats g = summarise(gpuMs);
    const Stats w = summarise(wallUs);
    std::printf("every event of every channel, caches cold, 100 runs\n");
    std::printf(
        "  GPU timeline (memset, kernel, copies back): %7.1f us  (min %.1f, "
        "max %.1f)\n",
        g.median, g.min, g.max);
    std::printf(
        "  launch to result on the host:               %7.1f us  (min %.1f, "
        "max %.1f)\n",
        w.median, w.min, w.max);
    std::printf("  share of the host-to-device copy:           %7.2f %%\n",
                100.0 * (w.median / 1000.0) / copy.median);
    std::printf("  ensemble period at 15 kHz and %lld events:   %7.0f ms\n",
                static_cast<long long>(layout.nEvents),
                layout.nEvents * 67e-6 * 1e3);
    return flagged ? 1 : 0;
}
