// Checks the GPU time-tag kernel against a plain CPU reading of the same tags,
// on healthy ensembles and on the patterns a DMA race or a stall could leave,
// with awkward channel counts, random tags that exercise every tie, and a
// checker that is reused across sizes. Needs a CUDA GPU, but no MATLAB.
//
//   nvcc -std=c++17 -I .. time_tag_check_gpu_test.cu ../time_tag_check_gpu.cu
//   ../time_tag_check.cpp -o time_tag_check_gpu_test
//
// Exits non-zero on failure.

#include "time_tag_check_gpu.cuh"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <string>
#include <vector>

#include <cuda_runtime.h>

#include "time_tag_reference.h"

using namespace EchoFrame;

namespace {

int failures = 0;

void check(bool ok, const char *what) {
    if (!ok) {
        std::printf("  FAIL %s\n", what);
        ++failures;
    }
}

void cudaOk(cudaError_t error, const char *what) {
    if (error != cudaSuccess) {
        std::printf("  FAIL %s: %s\n", what, cudaGetErrorString(error));
        std::exit(2);
    }
}

constexpr double kPeriodTicks = 67e-6 / Beamform::kDefaultTimeTagTickSeconds;

struct Ensemble {
    TimeTagLayout layout;
    std::vector<int16_t> rf;

    Ensemble(int64_t nSamples, int64_t nEvents, int64_t nChannels,
             uint32_t start, std::mt19937 &gen)
        : layout{nSamples, nEvents, nChannels},
          rf(static_cast<size_t>(nSamples * nEvents * nChannels)) {
        std::uniform_int_distribution<int> noise(-3000, 3000);
        for (auto &v : rf) v = static_cast<int16_t>(noise(gen));
        for (int64_t c = 0; c < nChannels; ++c) {
            for (int64_t e = 0; e < nEvents; ++e) {
                set(c, e, start + static_cast<uint32_t>(e * kPeriodTicks));
            }
        }
    }

    int16_t *at(int64_t c, int64_t e) {
        return rf.data() + c * layout.nEvents * layout.nSamples +
               e * layout.nSamples;
    }
    uint32_t get(int64_t c, int64_t e) {
        return referenceTag(rf.data(), layout, c, e);
    }
    void set(int64_t c, int64_t e, uint32_t tick) {
        int16_t *p = at(c, e);
        p[0] = static_cast<int16_t>(static_cast<uint16_t>(tick & 0xFFFF));
        p[1] = static_cast<int16_t>(static_cast<uint16_t>(tick >> 16));
    }
    void shift(int64_t c0, int64_t c1, int64_t e0, int64_t e1, uint32_t ticks) {
        for (int64_t c = std::max<int64_t>(c0, 0);
             c <= std::min(c1, layout.nChannels - 1); ++c) {
            for (int64_t e = std::max<int64_t>(e0, 0);
                 e <= std::min(e1, layout.nEvents - 1); ++e) {
                set(c, e, get(c, e) + ticks);
            }
        }
    }
};

bool sameSummary(const TimeTagSummary &g, const TimeTagSummary &r) {
    return g.valid == r.valid && g.firstTick == r.firstTick &&
           g.lastTick == r.lastTick &&
           g.nChannelDisagreements == r.nChannelDisagreements &&
           g.firstDisagreeingEvent == r.firstDisagreeingEvent &&
           g.maxChannelSpreadTicks == r.maxChannelSpreadTicks &&
           g.maxSpanDifferenceTicks == r.maxSpanDifferenceTicks &&
           g.minStepTicks == r.minStepTicks &&
           g.minStepEvent == r.minStepEvent &&
           g.maxStepTicks == r.maxStepTicks && g.maxStepEvent == r.maxStepEvent;
}

void describe(const char *name, const TimeTagSummary &s) {
    std::printf(
        "    %s: n=%lld first=%lld spread=%u span=%u step[%d@%lld .. %d@%lld] "
        "ticks=%u..%u\n",
        name, (long long)s.nChannelDisagreements,
        (long long)s.firstDisagreeingEvent, s.maxChannelSpreadTicks,
        s.maxSpanDifferenceTicks, s.minStepTicks, (long long)s.minStepEvent,
        s.maxStepTicks, (long long)s.maxStepEvent, s.firstTick, s.lastTick);
}

// Run one ensemble through the GPU and compare it to the reference.
bool compare(TimeTagGpuChecker &gpu, Ensemble &e, const char *label) {
    int16_t *device = nullptr;
    cudaOk(cudaMalloc(&device, e.rf.size() * sizeof(int16_t)), "cudaMalloc");
    cudaOk(cudaMemcpy(device, e.rf.data(), e.rf.size() * sizeof(int16_t),
                      cudaMemcpyHostToDevice),
           "upload");
    gpu.launch(device, e.layout);
    const TimeTagSummary g = gpu.collect();
    cudaFree(device);
    const TimeTagSummary r = summarizeReference(e.rf.data(), e.layout);
    const bool ok =
        sameSummary(g, r) && g.elapsedMs >= 0.0 && g.elapsedMs < 1000.0;
    if (!ok) {
        std::printf("  FAIL %s\n", label);
        describe("gpu", g);
        describe("cpu", r);
        ++failures;
    }
    return ok;
}

}  // namespace

int main() {
    std::mt19937 gen(11);
    TimeTagGpuChecker gpu;

    struct Shape {
        int64_t samples, events, channels;
        const char *name;
    };
    const Shape shapes[] = {
        {4, 600, 16, "16 channels"},
        {4, 400, 100, "100 channels, not a multiple of 32"},
        {4, 300, 33, "33 channels"},
        {2, 50, 1024, "1024 channels, more than one block of threads"},
        {8, 3000, 7, "7 channels"},
        {2, 2, 1, "the smallest ensemble"},
        {2, 3, 2, "three events"}};

    std::printf(
        "patterns on a range of shapes, GPU against the CPU reference\n");
    for (const Shape &sh : shapes) {
        int passed = 0, total = 0;
        auto run = [&](Ensemble &e, const char *what) {
            ++total;
            passed +=
                compare(gpu, e, (std::string(sh.name) + ": " + what).c_str());
        };
        const int64_t E = sh.events, C = sh.channels;
        const uint32_t ens = static_cast<uint32_t>(E * kPeriodTicks);

        {
            Ensemble e(sh.samples, E, C, 1000000, gen);
            run(e, "healthy");
        }
        {
            Ensemble e(sh.samples, E, C, 0xFFFFFF00u, gen);
            run(e, "counter wraps");
        }
        for (int t = 0; t < 12; ++t) {
            const uint32_t sh1 = ens * (1 + gen() % 4);
            const int64_t c = gen() % C, ev = gen() % E;
            {
                Ensemble e(sh.samples, E, C, 1000000, gen);
                e.shift(c, c, ev, E - 1, sh1);
                e.shift(c + 1, C - 1, 0, E - 1, sh1);
                run(e, "memory suffix new");
            }
            {
                Ensemble e(sh.samples, E, C, 1000000, gen);
                e.shift(c, c, 0, ev, sh1);
                e.shift(0, c - 1, 0, E - 1, sh1);
                run(e, "memory prefix new");
            }
            {
                Ensemble e(sh.samples, E, C, 1000000, gen);
                for (int64_t cc = 0; cc < C; ++cc)
                    e.shift(cc, cc, 0, E * (20 + 60 * cc / C) / 100, sh1);
                run(e, "all channels at once");
            }
            {
                Ensemble e(sh.samples, E, C, 1000000, gen);
                const int64_t c0 = (gen() % std::max<int64_t>(C / 8, 1)) * 8;
                e.shift(c0, c0 + 7, 0, E - 1, sh1);
                run(e, "whole-channel block");
            }
            {
                Ensemble e(sh.samples, E, C, 1000000, gen);
                const int64_t c0 = gen() % C, e0 = gen() % E;
                e.shift(c0, c0 + 7, e0, e0 + E / 4, sh1);
                run(e, "partial block");
            }
            {
                Ensemble e(sh.samples, E, C, 1000000, gen);
                e.shift(gen() % C, gen() % C, ev, ev, 1 + gen() % 9);
                run(e, "a single tag");
            }
            {
                Ensemble e(sh.samples, E, C, 1000000, gen);
                e.shift(0, C - 1, ev, E - 1, 4000);
                run(e, "stall");
            }
            {
                Ensemble e(sh.samples, E, C, 1000000, gen);
                e.shift(0, C - 1, ev, E - 1, 0u - 1000u);
                run(e, "backward step");
            }
        }
        // Random garbage everywhere, tags included: every tie and extreme.
        for (int t = 0; t < 6; ++t) {
            Ensemble e(sh.samples, E, C, 1000000, gen);
            std::uniform_int_distribution<int> any(-32768, 32767);
            for (auto &v : e.rf) v = static_cast<int16_t>(any(gen));
            run(e, "random tags");
        }
        std::printf("  %-52s %d/%d\n", sh.name, passed, total);
    }

    std::printf("\nthe checker is reused across sizes\n");
    {
        // Larger channel counts grow its buffers, smaller ones must still be
        // right.
        for (int64_t channels : {16, 1024, 16, 300, 5}) {
            Ensemble e(4, 200, channels, 1000000, gen);
            e.shift(0, channels / 2, 100, 199, 4000);
            compare(gpu, e, "reuse after a size change");
        }
        Ensemble corrupt(4, 200, 16, 1000000, gen);
        corrupt.shift(3, 6, 0, 199, static_cast<uint32_t>(200 * kPeriodTicks));
        compare(gpu, corrupt, "a corrupted ensemble");
        Ensemble clean(4, 200, 16, 1000000, gen);
        compare(gpu, clean, "a healthy one after it carries no leftovers");
    }

    std::printf("\nlayouts that cannot carry tags\n");
    {
        Ensemble e(4, 200, 16, 1000000, gen);
        int16_t *device = nullptr;
        cudaOk(cudaMalloc(&device, e.rf.size() * sizeof(int16_t)),
               "cudaMalloc");
        cudaOk(cudaMemcpy(device, e.rf.data(), e.rf.size() * sizeof(int16_t),
                          cudaMemcpyHostToDevice),
               "upload");
        gpu.launch(device, TimeTagLayout{4, 1, 16});
        check(!gpu.collect().valid, "one event is not checked");
        gpu.launch(device, TimeTagLayout{1, 200, 16});
        check(!gpu.collect().valid, "one sample per event is not checked");
        gpu.launch(device, TimeTagLayout{4, 200, 0});
        check(!gpu.collect().valid, "no channels is not checked");
        gpu.launch(nullptr, TimeTagLayout{4, 200, 16});
        check(!gpu.collect().valid, "no data is not checked");
        check(!gpu.collect().valid,
              "collecting twice does not return it again");
        gpu.launch(device, e.layout);
        check(gpu.collect().valid, "a valid layout still works afterwards");
        cudaFree(device);
    }

    std::printf("\n%s\n", failures == 0 ? "all checks passed" : "FAILED");
    return failures == 0 ? 0 : 1;
}
