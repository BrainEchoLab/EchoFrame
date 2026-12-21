// Checks the RF time-tag integrity check against synthetic ensembles: a healthy
// one, a stall of the sequencer, the patterns a DMA race could leave in the
// buffer, the gaps between ensembles, and the cases that must be ruled out.
// Needs no MATLAB or GPU.
//
//   g++ -std=c++17 -I .. time_tag_check_test.cpp ../time_tag_check.cpp -o
//   time_tag_check_test
//
// Exits non-zero on failure.

#include "time_tag_check.h"

#include <cstdint>
#include <cstdio>
#include <functional>
#include <vector>

#include "time_tag_reference.h"

using namespace EchoFrame;

namespace {

int failures = 0;

void expect(const char *what, bool got, bool want) {
    if (got != want) {
        std::printf("  FAIL %-58s got %d, want %d\n", what, got, want);
        ++failures;
    } else {
        std::printf("  ok   %-58s %d\n", what, got);
    }
}

void expectNear(const char *what, double got, double want, double tolerance) {
    const bool ok = got >= want - tolerance && got <= want + tolerance;
    if (!ok) {
        std::printf("  FAIL %-58s got %.6f, want %.6f\n", what, got, want);
        ++failures;
    } else {
        std::printf("  ok   %-58s %.6f\n", what, got);
    }
}

void expectCount(const char *what, int64_t got, int64_t want) {
    if (got != want) {
        std::printf("  FAIL %-58s got %lld, want %lld\n", what,
                    static_cast<long long>(got), static_cast<long long>(want));
        ++failures;
    } else {
        std::printf("  ok   %-58s %lld\n", what, static_cast<long long>(got));
    }
}

constexpr int64_t kSamples = 4;
constexpr int64_t kEvents = 600;
constexpr int64_t kChannels = 16;
constexpr double kEventPeriodSeconds = 67e-6;
constexpr double kPeriodTicks =
    kEventPeriodSeconds / Beamform::kDefaultTimeTagTickSeconds;
// Ticks between the starts of two consecutive ensembles.
constexpr uint32_t kEnsembleTicks = 1608;

struct Ensemble {
    TimeTagLayout layout{kSamples, kEvents, kChannels};
    std::vector<int16_t> rf;

    Ensemble() : rf(kSamples * kEvents * kChannels) {
        // Content other than the tags, so a tag is not mistaken for data.
        for (size_t i = 0; i < rf.size(); ++i) {
            rf[i] =
                static_cast<int16_t>(static_cast<int>(i * 31 % 2001) - 1000);
        }
    }

    void setTag(int64_t channel, int64_t event, uint32_t tick) {
        int16_t *p =
            rf.data() + channel * kEvents * kSamples + event * kSamples;
        p[0] = static_cast<int16_t>(static_cast<uint16_t>(tick & 0xFFFF));
        p[1] = static_cast<int16_t>(static_cast<uint16_t>(tick >> 16));
    }

    uint32_t tag(int64_t channel, int64_t event) const {
        const int16_t *p =
            rf.data() + channel * kEvents * kSamples + event * kSamples;
        return static_cast<uint16_t>(p[0]) |
               (static_cast<uint32_t>(static_cast<uint16_t>(p[1])) << 16);
    }

    // Add ticks to the tags of events [e0, e1] on channels [c0, c1].
    void shift(int64_t c0, int64_t c1, int64_t e0, int64_t e1, uint32_t ticks) {
        for (int64_t c = c0; c <= c1; ++c) {
            for (int64_t e = e0; e <= e1; ++e) {
                setTag(c, e, tag(c, e) + ticks);
            }
        }
    }
};

Ensemble healthy(uint32_t startTick = 1000000) {
    Ensemble ensemble;
    for (int64_t c = 0; c < kChannels; ++c) {
        for (int64_t e = 0; e < kEvents; ++e) {
            ensemble.setTag(
                c, e, startTick + static_cast<uint32_t>(e * kPeriodTicks));
        }
    }
    return ensemble;
}

TimeTagCheckSpec makeSpec() {
    TimeTagCheckSpec spec;
    spec.eventPeriodSeconds = kEventPeriodSeconds;
    return spec;
}

// Judge an ensemble on its own.
TimeTagReport judge(const Ensemble &e, const TimeTagCheckSpec &spec) {
    return buildTimeTagReport(summarizeReference(e.rf.data(), e.layout),
                              e.layout, spec);
}

TimeTagSummary summaryOf(const Ensemble &e) {
    return summarizeReference(e.rf.data(), e.layout);
}

void run(const char *title) { std::printf("%s\n", title); }

}  // namespace

int main() {
    const TimeTagCheckSpec spec = makeSpec();

    run("healthy ensemble");
    {
        const Ensemble e = healthy();
        const TimeTagReport r = judge(e, spec);
        expect("checked", r.checked, true);
        expect("not corrupted", r.corrupted, false);
        expect("not delayed", r.delayed, false);
        expectCount("no channel disagrees", r.nChannelDisagreements, 0);
        expectCount("every event is checked", r.nEventsChecked, kEvents);
        expectNear("span is (events - 1) periods", r.spanSeconds,
                   (kEvents - 1) * kEventPeriodSeconds,
                   2 * Beamform::kDefaultTimeTagTickSeconds);
        expect("steps are two or three ticks",
               r.minStepTicks == 2 && r.maxStepTicks == 3, true);
    }

    run("stall of the sequencer: every channel lengthened by the same amount");
    {
        Ensemble e = healthy();
        e.shift(0, kChannels - 1, 300, kEvents - 1, 4000);
        const TimeTagReport r = judge(e, spec);
        expect("delayed", r.delayed, true);
        expect("not corrupted", r.corrupted, false);
        expectNear("span error is the stall", r.spanErrorSeconds,
                   4000 * Beamform::kDefaultTimeTagTickSeconds,
                   2 * Beamform::kDefaultTimeTagTickSeconds);
        expectCount("the long step is found at the stall", r.maxStepEvent, 299);
        expectNear("the long step is the stall", r.maxStepErrorSeconds,
                   4000 * Beamform::kDefaultTimeTagTickSeconds,
                   2 * Beamform::kDefaultTimeTagTickSeconds);
    }

    run("tolerance: a few ticks of lengthening are not a delay");
    {
        Ensemble within = healthy();
        within.shift(0, kChannels - 1, 300, kEvents - 1, 2);
        expect("2 ticks is within tolerance", judge(within, spec).delayed,
               false);
        Ensemble beyond = healthy();
        beyond.shift(0, kChannels - 1, 300, kEvents - 1, 6);
        expect("6 ticks is a delay", judge(beyond, spec).delayed, true);
    }

    run("time steps backwards while every channel agrees");
    {
        Ensemble e = healthy();
        e.shift(0, kChannels - 1, 300, kEvents - 1, 0u - 1000u);
        const TimeTagReport r = judge(e, spec);
        expect("corrupted", r.corrupted, true);
        expect("not mistaken for a delay", r.delayed, false);
        expectCount("the backward step is found", r.minStepEvent, 299);
        expect("the step is negative", r.minStepTicks < 0, true);
    }

    run("DMA race: the end of memory is a later ensemble");
    {
        Ensemble e = healthy();
        e.shift(5, 5, 200, kEvents - 1, 2 * kEnsembleTicks);
        e.shift(6, kChannels - 1, 0, kEvents - 1, 2 * kEnsembleTicks);
        const TimeTagReport r = judge(e, spec);
        expect("corrupted", r.corrupted, true);
        expect("channels disagree", r.nChannelDisagreements > 0, true);
    }

    run("DMA race: the start of memory is a later ensemble");
    {
        Ensemble e = healthy();
        e.shift(0, 4, 0, kEvents - 1, 3 * kEnsembleTicks);
        e.shift(5, 5, 0, 200, 3 * kEnsembleTicks);
        expect("corrupted", judge(e, spec).corrupted, true);
    }

    run("DMA race: every channel at once, early events new and late events "
        "old");
    {
        Ensemble e = healthy();
        for (int64_t c = 0; c < kChannels; ++c) {
            e.shift(c, c, 0, 100 + 20 * c, 3 * kEnsembleTicks);
        }
        const TimeTagReport r = judge(e, spec);
        expect("corrupted", r.corrupted, true);
        expect("not mistaken for a delay", r.delayed, false);
        // Between the boundaries of two channels, one is new and the other old.
        expect("channels disagree between the boundaries",
               r.nChannelDisagreements > 0, true);
    }

    run("DMA race: blocks of whole channels from the previous frame");
    {
        Ensemble e = healthy();
        e.shift(4, 11, 0, kEvents - 1, kEnsembleTicks);
        const TimeTagReport r = judge(e, spec);
        expect("corrupted", r.corrupted, true);
        expectCount("every event disagrees", r.nChannelDisagreements, kEvents);
        expectCount("first event disagrees", r.firstDisagreeingEvent, 0);
    }

    run("a block inside the time series of some channels");
    {
        Ensemble e = healthy();
        e.shift(4, 7, 50, 300, kEnsembleTicks);
        const TimeTagReport r = judge(e, spec);
        expect("corrupted", r.corrupted, true);
        expectCount("the first bad event is the first of the block",
                    r.firstDisagreeingEvent, 50);
        expectCount("every event of the block disagrees",
                    r.nChannelDisagreements, 251);
    }

    run("a single event of a single channel");
    {
        Ensemble e = healthy();
        e.shift(9, 9, 321, 321, 7);
        const TimeTagReport r = judge(e, spec);
        expect("corrupted", r.corrupted, true);
        expectCount("found at that event", r.firstDisagreeingEvent, 321);
        expect("the spread is the difference", r.maxChannelSpreadTicks == 7,
               true);
    }

    run("the 32-bit counter wraps inside an ensemble");
    {
        const Ensemble e = healthy(0xFFFFFF00u);
        const TimeTagReport r = judge(e, spec);
        expect("first tag is near the top of the counter",
               r.firstTick > 0xFFFF0000u, true);
        expect("last tag has wrapped", r.lastTick < 0x10000u, true);
        expect("not corrupted", r.corrupted, false);
        expect("not delayed", r.delayed, false);
    }

    run("no expected period: agreement and direction are still checked");
    {
        TimeTagCheckSpec noPeriod = makeSpec();
        noPeriod.eventPeriodSeconds = 0.0;
        Ensemble stalled = healthy();
        stalled.shift(0, kChannels - 1, 300, kEvents - 1, 4000);
        const TimeTagReport a = judge(stalled, noPeriod);
        expect("a stall is not judged", a.delayed || a.corrupted, false);
        expectNear("span error is left at zero", a.spanErrorSeconds, 0.0, 0.0);
        Ensemble mixed = healthy();
        mixed.shift(4, 11, 0, kEvents - 1, kEnsembleTicks);
        expect("a channel mismatch still is", judge(mixed, noPeriod).corrupted,
               true);
        Ensemble backwards = healthy();
        backwards.shift(0, kChannels - 1, 300, kEvents - 1, 0u - 1000u);
        expect("time going backwards still is",
               judge(backwards, noPeriod).corrupted, true);
    }

    run("layouts that cannot carry tags");
    {
        const Ensemble e = healthy();
        const TimeTagLayout oneEvent{kSamples, 1, kChannels};
        const TimeTagLayout oneSample{1, kEvents, kChannels};
        const TimeTagLayout noChannel{kSamples, kEvents, 0};
        expect("one event", summarizeReference(e.rf.data(), oneEvent).valid,
               false);
        expect("one sample per event",
               summarizeReference(e.rf.data(), oneSample).valid, false);
        expect("no channels", summarizeReference(e.rf.data(), noChannel).valid,
               false);
        expect("no data", summarizeReference(nullptr, e.layout).valid, false);
        expect("an invalid summary is not checked",
               buildTimeTagReport(TimeTagSummary{}, e.layout, spec).checked,
               false);
    }

    run("the GPU time passes through to the report");
    {
        const Ensemble e = healthy();
        TimeTagSummary summary = summaryOf(e);
        summary.elapsedMs = 0.25;
        expectNear("elapsed time",
                   buildTimeTagReport(summary, e.layout, spec).elapsedMs, 0.25,
                   1e-9);
    }

    run("successive ensembles");
    {
        TimeTagMonitor monitor;
        monitor.configure(makeSpec());
        const uint32_t start = 1000000;

        const Ensemble first = healthy(start);
        const TimeTagReport r1 = monitor.update(summaryOf(first), first.layout);
        expect("the first has no previous ensemble", r1.hasPreviousEnsemble,
               false);

        const Ensemble second = healthy(start + kEnsembleTicks);
        const TimeTagReport r2 =
            monitor.update(summaryOf(second), second.layout);
        expect("the second follows the first", r2.hasPreviousEnsemble, true);
        expect("on time: not delayed", r2.delayed, false);
        expect("on time: not corrupted", r2.corrupted, false);
        expectNear("on time: gap error is about zero", r2.gapErrorSeconds, 0.0,
                   2 * Beamform::kDefaultTimeTagTickSeconds);

        const Ensemble third = healthy(start + 2 * kEnsembleTicks + 4000);
        const TimeTagReport r3 = monitor.update(summaryOf(third), third.layout);
        expect("4000 ticks late: delayed", r3.delayed, true);
        expect("4000 ticks late: not corrupted", r3.corrupted, false);
        expectNear("the gap error is the delay", r3.gapErrorSeconds,
                   4000 * Beamform::kDefaultTimeTagTickSeconds,
                   4 * Beamform::kDefaultTimeTagTickSeconds);

        const Ensemble fourth = healthy(start + 3 * kEnsembleTicks);
        const TimeTagReport r4 =
            monitor.update(summaryOf(fourth), fourth.layout);
        expect("starting before the previous ended: corrupted", r4.corrupted,
               true);
        expect("the last report is kept", monitor.lastReport().corrupted, true);

        const TimeTagReport afterCorrupted =
            monitor.update(summaryOf(second), second.layout);
        expect("a corrupted ensemble is not a predecessor",
               afterCorrupted.hasPreviousEnsemble, false);
        expect("a healthy ensemble after a corrupted one is healthy",
               afterCorrupted.corrupted || afterCorrupted.delayed, false);

        monitor.reset();
        const TimeTagReport r5 =
            monitor.update(summaryOf(second), second.layout);
        expect("after a reset there is no previous ensemble",
               r5.hasPreviousEnsemble, false);

        monitor.configure(makeSpec());
        expect("configuring forgets the last report",
               monitor.lastReport().checked, false);
    }

    run("\nsettings follow from the ReceiveSpec");
    {
        Beamform::ReceiveSpec receive;
        expect("tags are absent unless the spec says so", receive.hasTimeTags,
               false);
        const TimeTagCheckSpec derived = timeTagCheckSpecFor(receive);
        expectNear("the default tick is 25 us", derived.tickSeconds, 25e-6,
                   1e-12);
        expectNear("no event period by default", derived.eventPeriodSeconds,
                   0.0, 1e-12);

        receive.timeTagTickSeconds = 50e-6;
        receive.eventPeriodSeconds = 100e-6;
        const TimeTagCheckSpec custom = timeTagCheckSpecFor(receive);
        expectNear("the tick is taken from the spec", custom.tickSeconds, 50e-6,
                   1e-12);
        expectNear("the period is taken from the spec",
                   custom.eventPeriodSeconds, 100e-6, 1e-12);

        const auto rejected = [](double tickSeconds, double periodSeconds) {
            Beamform::ReceiveSpec bad;
            bad.timeTagTickSeconds = tickSeconds;
            bad.eventPeriodSeconds = periodSeconds;
            try {
                validateTimeTagSettings(bad);
            } catch (const std::invalid_argument &) {
                return true;
            }
            return false;
        };
        expect("the default settings are valid", rejected(25e-6, 0.0), false);
        expect("a zero tick is rejected", rejected(0.0, 0.0), true);
        expect("a negative tick is rejected", rejected(-25e-6, 0.0), true);
        expect("a negative period is rejected", rejected(25e-6, -1e-6), true);

        // The same tags mean twice the time with twice the tick, and the
        // period in ticks halves with it, so a healthy ensemble stays healthy.
        const Ensemble e = healthy();
        TimeTagCheckSpec slow = makeSpec();
        const TimeTagReport base = judge(e, slow);
        slow.tickSeconds *= 2.0;
        slow.eventPeriodSeconds *= 2.0;
        const TimeTagReport doubled = judge(e, slow);
        expectNear("a doubled tick doubles the span", doubled.spanSeconds,
                   2.0 * base.spanSeconds, 1e-9);
        expect("a doubled tick with a doubled period is still healthy",
               doubled.corrupted || doubled.delayed, false);
    }

    std::printf("\n%s\n", failures == 0 ? "all checks passed" : "FAILED");
    return failures == 0 ? 0 : 1;
}
