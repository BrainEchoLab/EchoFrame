/**
 * @file time_tag_check_gpu.cuh
 * @brief Reads the RF time tags on the GPU, for the integrity check.
 *
 * @details The check reads the tag of every event on every channel from the RF
 * in device memory, which is the copy the beamformer uses, so a corruption that
 * happened during the host-to-device transfer shows too. It costs a few hundred
 * microseconds on the clinic protocol, against tens of milliseconds for the
 * transfer itself. See time_tag_check.h for what the tags mean.
 */
#pragma once

#include <cstdint>

#include <cuda_runtime.h>

#include "time_tag_check.h"

namespace EchoFrame {

/// What the kernel accumulates on the device.
struct TimeTagDeviceSummary {
    uint32_t nDisagree;
    uint32_t firstDisagreeInverse;  ///< 0xFFFFFFFF minus the event; 0 for none.
    uint32_t maxSpread;
    uint32_t pad;
    // A step and its event in one word, so one atomicMax tracks both. The step
    // is biased to sort as unsigned, and ties go to the earlier event.
    unsigned long long maxStepKey;
    unsigned long long minStepKey;
};

/**
 * @class TimeTagGpuChecker
 * @brief Launches the check on a stream and collects what it found.
 *
 * @details launch() only queues work. collect() waits for it, so call it after
 * something that already synchronises, such as the PDI transfer, and it costs
 * nothing extra.
 */
class TimeTagGpuChecker {
   public:
    TimeTagGpuChecker() = default;
    ~TimeTagGpuChecker();
    TimeTagGpuChecker(const TimeTagGpuChecker &) = delete;
    TimeTagGpuChecker &operator=(const TimeTagGpuChecker &) = delete;

    /**
     * @brief Queue the check of one ensemble.
     * @param dRf Device pointer to the RF, int16, laid out as layout describes.
     * @param layout Shape of the ensemble.
     * @param stream Stream to run on. The default stream if omitted.
     * @note Does nothing if the layout cannot carry tags; collect() then
     * returns an invalid summary.
     */
    void launch(const int16_t *dRf, const TimeTagLayout &layout,
                cudaStream_t stream = 0);

    /**
     * @brief Wait for the last launch and return what it found.
     * @return The summary, with valid false if nothing was launched.
     */
    TimeTagSummary collect();

   private:
    void ensureCapacity(int64_t nChannels);
    void release();

    uint32_t *mDeviceEnd{nullptr};  ///< Tags of the first and last event.
    TimeTagDeviceSummary *mDeviceSummary{nullptr};
    uint32_t *mHostEnd{nullptr};  ///< Pinned copies of the above.
    TimeTagDeviceSummary *mHostSummary{nullptr};
    int64_t mCapacity{0};  ///< Channels the buffers have room for.

    cudaEvent_t mStart{nullptr};
    cudaEvent_t mDone{nullptr};
    TimeTagLayout mLayout{};
    bool mPending{false};
};

}  // namespace EchoFrame
