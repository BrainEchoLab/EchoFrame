// A plain CPU reading of the time tags, to check the GPU against. It reads
// every event of every channel the slow way and is only meant for small
// ensembles.
#pragma once

#include <algorithm>
#include <cstdint>
#include <cstdlib>

#include "time_tag_check.h"

namespace EchoFrame {

inline uint32_t referenceTag(const int16_t *rf, const TimeTagLayout &layout,
                             int64_t channel, int64_t event) {
    const int16_t *p = rf + channel * layout.nEvents * layout.nSamples +
                       event * layout.nSamples;
    return static_cast<uint32_t>(static_cast<uint16_t>(p[0])) |
           (static_cast<uint32_t>(static_cast<uint16_t>(p[1])) << 16);
}

inline TimeTagSummary summarizeReference(const int16_t *rf,
                                         const TimeTagLayout &layout) {
    TimeTagSummary s;
    if (rf == nullptr || layout.nSamples < 2 || layout.nEvents < 2 ||
        layout.nChannels < 1) {
        return s;
    }
    s.valid = true;
    s.firstTick = referenceTag(rf, layout, 0, 0);
    s.lastTick = referenceTag(rf, layout, 0, layout.nEvents - 1);

    for (int64_t e = 0; e < layout.nEvents; ++e) {
        const uint32_t tag0 = referenceTag(rf, layout, 0, e);
        uint32_t spread = 0;
        for (int64_t c = 1; c < layout.nChannels; ++c) {
            const int32_t d =
                static_cast<int32_t>(referenceTag(rf, layout, c, e) - tag0);
            spread =
                std::max<uint32_t>(spread, static_cast<uint32_t>(std::abs(d)));
        }
        if (spread > 0) {
            ++s.nChannelDisagreements;
            if (s.firstDisagreeingEvent < 0) s.firstDisagreeingEvent = e;
        }
        s.maxChannelSpreadTicks = std::max(s.maxChannelSpreadTicks, spread);
    }

    // Strict comparisons in event order keep the earliest event on a tie.
    for (int64_t e = 0; e + 1 < layout.nEvents; ++e) {
        const int32_t step =
            static_cast<int32_t>(referenceTag(rf, layout, 0, e + 1) -
                                 referenceTag(rf, layout, 0, e));
        if (e == 0 || step > s.maxStepTicks) {
            s.maxStepTicks = step;
            s.maxStepEvent = e;
        }
        if (e == 0 || step < s.minStepTicks) {
            s.minStepTicks = step;
            s.minStepEvent = e;
        }
    }

    const int64_t span0 = static_cast<int32_t>(s.lastTick - s.firstTick);
    for (int64_t c = 1; c < layout.nChannels; ++c) {
        const int64_t span = static_cast<int32_t>(
            referenceTag(rf, layout, c, layout.nEvents - 1) -
            referenceTag(rf, layout, c, 0));
        s.maxSpanDifferenceTicks =
            std::max<uint32_t>(s.maxSpanDifferenceTicks,
                               static_cast<uint32_t>(std::llabs(span - span0)));
    }
    return s;
}

}  // namespace EchoFrame
