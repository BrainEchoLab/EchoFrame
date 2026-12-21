#include "time_tag_check.h"

#include <algorithm>

namespace EchoFrame {

namespace {

// Signed difference of two tags that survives the 32-bit counter wrapping.
inline int64_t tickDiff(uint32_t a, uint32_t b) {
    return static_cast<int32_t>(a - b);
}

}  // namespace

TimeTagReport buildTimeTagReport(const TimeTagSummary &summary,
                                 const TimeTagLayout &layout,
                                 const TimeTagCheckSpec &spec) {
    TimeTagReport report;
    if (!summary.valid) return report;

    report.checked = true;
    report.nEventsChecked = layout.nEvents;
    report.nChannelDisagreements = summary.nChannelDisagreements;
    report.firstDisagreeingEvent = summary.firstDisagreeingEvent;
    report.maxChannelSpreadTicks = summary.maxChannelSpreadTicks;
    report.maxSpanDifferenceTicks = summary.maxSpanDifferenceTicks;
    report.elapsedMs = summary.elapsedMs;

    report.firstTick = summary.firstTick;
    report.lastTick = summary.lastTick;
    report.firstTagSeconds = summary.firstTick * spec.tickSeconds;
    report.lastTagSeconds = summary.lastTick * spec.tickSeconds;
    const int64_t spanTicks = tickDiff(summary.lastTick, summary.firstTick);
    report.spanSeconds = spanTicks * spec.tickSeconds;

    report.minStepTicks = summary.minStepTicks;
    report.minStepEvent = summary.minStepEvent;
    report.maxStepTicks = summary.maxStepTicks;
    report.maxStepEvent = summary.maxStepEvent;

    const bool hasPeriod = spec.eventPeriodSeconds > 0.0;
    const double periodTicks =
        hasPeriod ? spec.eventPeriodSeconds / spec.tickSeconds : 0.0;
    const double tolerance = std::max<int32_t>(spec.toleranceTicks, 0);

    double spanErrorTicks = 0.0;
    if (hasPeriod) {
        spanErrorTicks =
            static_cast<double>(spanTicks) - (layout.nEvents - 1) * periodTicks;
        report.spanErrorSeconds = spanErrorTicks * spec.tickSeconds;
        report.maxStepErrorSeconds =
            (summary.maxStepTicks - periodTicks) * spec.tickSeconds;
    }

    // Time never steps back, and never advances by much less than one period.
    const bool backwards = summary.minStepTicks - periodTicks < -tolerance;
    const bool stalled =
        hasPeriod && summary.maxStepTicks - periodTicks > tolerance;

    report.corrupted = report.nChannelDisagreements > 0 ||
                       report.maxSpanDifferenceTicks > tolerance || backwards ||
                       (hasPeriod && spanErrorTicks < -tolerance);
    report.delayed = !report.corrupted &&
                     (stalled || (hasPeriod && spanErrorTicks > tolerance));
    return report;
}

void TimeTagMonitor::configure(const TimeTagCheckSpec &spec) {
    mSpec = spec;
    mLast = TimeTagReport{};
    mHasPrevious = false;
}

TimeTagReport TimeTagMonitor::update(const TimeTagSummary &summary,
                                     const TimeTagLayout &layout) {
    TimeTagReport report = buildTimeTagReport(summary, layout, mSpec);

    if (report.checked) {
        if (mHasPrevious) {
            const int64_t gapTicks =
                tickDiff(report.firstTick, mPreviousLastTick);
            const bool hasPeriod = mSpec.eventPeriodSeconds > 0.0;
            const double expectedGapTicks =
                hasPeriod ? mSpec.eventPeriodSeconds / mSpec.tickSeconds : 0.0;
            const double gapErrorTicks =
                static_cast<double>(gapTicks) - expectedGapTicks;
            report.hasPreviousEnsemble = true;
            report.gapSeconds = gapTicks * mSpec.tickSeconds;
            report.gapErrorSeconds =
                hasPeriod ? gapErrorTicks * mSpec.tickSeconds : 0.0;

            // An ensemble cannot start before the previous one has finished.
            const double tolerance = std::max<int32_t>(mSpec.toleranceTicks, 0);
            if (gapErrorTicks < -tolerance) {
                report.corrupted = true;
                report.delayed = false;
            } else if (!report.corrupted && hasPeriod &&
                       gapErrorTicks > tolerance) {
                report.delayed = true;
            }
        }
        // The tags of a corrupted ensemble cannot be trusted, so the next
        // ensemble is not related to it.
        mPreviousLastTick = report.lastTick;
        mHasPrevious = !report.corrupted;
    }

    mLast = report;
    return report;
}

}  // namespace EchoFrame
