/**
 * @file time_tag_check.h
 * @brief Integrity checks on the hardware time tags carried by Verasonics RF.
 *
 * @details The Verasonics hardware writes a 32-bit counter into the first two
 * samples of every channel of every TX/RX event, in 25 us ticks. The tags are
 * set by the hardware sequencer when the event is acquired, so every channel of
 * a healthy ensemble carries the same tag for an event, and the tag advances by
 * one event period from one event to the next. A buffer that mixes data from
 * two ensembles, as a DMA race does, shows tags that disagree between channels,
 * or that step backwards. A stall of the hardware sequencer shows as one long
 * step.
 *
 * The GPU gathers the evidence from the RF in device memory (see
 * time_tag_check_gpu.cuh) as a TimeTagSummary. This file turns it into a
 * verdict. It has no CUDA dependency, so the verdicts can be tested without a
 * GPU.
 */
#pragma once

#include <cstdint>
#include <stdexcept>

#include "../beamformer/resources.h"

namespace EchoFrame {

/**
 * @struct TimeTagLayout
 * @brief Shape of an RF ensemble in memory: int16, column-major, with one
 * column per channel and nSamples * nEvents rows per column.
 */
struct TimeTagLayout {
    int64_t nSamples{0};   ///< Rows per TX/RX event.
    int64_t nEvents{0};    ///< TX/RX events per ensemble (nRepeats * nTX).
    int64_t nChannels{0};  ///< Columns.
};

/**
 * @struct TimeTagCheckSpec
 * @brief What the tags mean and how strictly to judge them.
 */
struct TimeTagCheckSpec {
    /// Seconds per tick.
    double tickSeconds{Beamform::kDefaultTimeTagTickSeconds};
    /// Expected time between consecutive TX/RX events. Zero skips every check
    /// that compares against an expected time; channel agreement and backwards
    /// steps are still checked.
    double eventPeriodSeconds{0.0};
    /// Allowed deviation of a step, a span or a gap, in ticks. The tags are
    /// quantised, so a step carries up to one tick of rounding.
    int32_t toleranceTicks{3};
};

/**
 * @brief Rejects time-tag settings that no hardware can have.
 * @param receiveSpec Carries the tick length and the event period.
 * @throws std::invalid_argument Unless the tick is positive and the period is
 * not negative. The messages name the fields the front ends read.
 */
inline void validateTimeTagSettings(const Beamform::ReceiveSpec &receiveSpec) {
    if (!(receiveSpec.timeTagTickSeconds > 0.0)) {
        throw std::invalid_argument("Field 'timeTagTickMus' must be positive.");
    }
    if (!(receiveSpec.eventPeriodSeconds >= 0.0)) {
        throw std::invalid_argument(
            "Field 'transmitReceiveTimeMus' must not be negative.");
    }
}

/**
 * @brief The check settings that follow from how an acquisition is described.
 * @param receiveSpec Carries the tick length and the event period.
 */
inline TimeTagCheckSpec timeTagCheckSpecFor(
    const Beamform::ReceiveSpec &receiveSpec) {
    TimeTagCheckSpec spec;
    spec.tickSeconds = receiveSpec.timeTagTickSeconds;
    spec.eventPeriodSeconds = receiveSpec.eventPeriodSeconds;
    return spec;
}

/**
 * @struct TimeTagSummary
 * @brief What the check found in the tags of one ensemble: every event of every
 * channel was read.
 */
struct TimeTagSummary {
    bool valid{false};  ///< False when the layout cannot carry tags.

    uint32_t firstTick{0};  ///< Channel 0, first event.
    uint32_t lastTick{0};   ///< Channel 0, last event.

    int64_t nChannelDisagreements{0};  ///< Events where channels differ.
    int64_t firstDisagreeingEvent{-1};
    uint32_t maxChannelSpreadTicks{
        0};  ///< Largest difference between channels.
    uint32_t maxSpanDifferenceTicks{0};  ///< Largest difference between spans.

    /// Steps between consecutive events on channel 0, and the event before
    /// each.
    int32_t minStepTicks{0};
    int64_t minStepEvent{-1};
    int32_t maxStepTicks{0};
    int64_t maxStepEvent{-1};

    double elapsedMs{0.0};  ///< GPU time of the check.
};

/**
 * @struct TimeTagReport
 * @brief The verdict on one ensemble.
 *
 * @details An ensemble is corrupted when its channels disagree, when their
 * spans differ, when time steps backwards, or when it is shorter than
 * physically possible. It is delayed when the channels agree and the sequencer
 * took longer than expected, inside the ensemble or since the previous one.
 */
struct TimeTagReport {
    bool checked{false};  ///< False when the acquisition has no time tags or
                          ///< the layout is wrong.

    int64_t nEventsChecked{0};  ///< Every event of the ensemble.
    int64_t nChannelDisagreements{0};
    int64_t firstDisagreeingEvent{-1};
    uint32_t maxChannelSpreadTicks{0};
    uint32_t maxSpanDifferenceTicks{0};

    uint32_t firstTick{0};        ///< Channel 0, first event, in ticks.
    uint32_t lastTick{0};         ///< Channel 0, last event, in ticks.
    double firstTagSeconds{0.0};  ///< The same in seconds.
    double lastTagSeconds{0.0};
    double spanSeconds{0.0};  ///< Last minus first tag of channel 0.
    /// Span minus the expected span. Zero without an expected event period.
    double spanErrorSeconds{0.0};

    /// Shortest and longest step between consecutive events, with the event
    /// that comes before each. A long step is a stall; a negative one is time
    /// going backwards.
    int32_t minStepTicks{0};
    int64_t minStepEvent{-1};
    int32_t maxStepTicks{0};
    int64_t maxStepEvent{-1};
    /// Longest step minus one event period. Zero without an expected period.
    double maxStepErrorSeconds{0.0};

    bool hasPreviousEnsemble{false};
    /// First tag of this ensemble minus the last tag of the previous one.
    double gapSeconds{0.0};
    /// Gap minus one event period. Zero without a previous ensemble or a
    /// period.
    double gapErrorSeconds{0.0};

    bool corrupted{false};
    bool delayed{false};

    double elapsedMs{0.0};  ///< GPU time of the check.
};

/**
 * @brief Turn the evidence from one ensemble into a verdict.
 *
 * @details Does not look at the previous ensemble; TimeTagMonitor adds that.
 * @param summary What the GPU found.
 * @param layout Shape of the ensemble.
 * @param spec What the tags mean and how strictly to judge them.
 */
TimeTagReport buildTimeTagReport(const TimeTagSummary &summary,
                                 const TimeTagLayout &layout,
                                 const TimeTagCheckSpec &spec);

/**
 * @class TimeTagMonitor
 * @brief Judges successive ensembles and relates each to the previous one.
 */
class TimeTagMonitor {
   public:
    /// Set how to judge. The previous ensemble and the last report are
    /// forgotten.
    void configure(const TimeTagCheckSpec &spec);

    const TimeTagCheckSpec &spec() const { return mSpec; }

    /// Forget the previous ensemble, for example after the sequence restarted.
    void reset() { mHasPrevious = false; }

    /// Judge an ensemble and the gap since the previous one.
    TimeTagReport update(const TimeTagSummary &summary,
                         const TimeTagLayout &layout);

    const TimeTagReport &lastReport() const { return mLast; }

   private:
    TimeTagCheckSpec mSpec{};
    TimeTagReport mLast{};
    bool mHasPrevious{false};
    uint32_t mPreviousLastTick{0};
};

}  // namespace EchoFrame
