#pragma once
#include "net/protocol.h"
#include <algorithm>
#include <limits>

namespace isaac::lan {
struct PersonalCompletion {
    unsigned seatMask = 0, markBits = 0;
    std::span<const bool> markCounters, achievements;
};

inline Progress mergeProgress(const Progress& local, const Progress& common,
                              const Progress& current, PersonalCompletion personal = {}) {
    Progress result = local;
    result.earned = {};
    for (unsigned i = 0; i < result.achievements.size(); ++i) {
        const bool completion = i < personal.achievements.size() && personal.achievements[i];
        if ((current.earned.achievements[i] & personal.seatMask) ||
            (!completion && current.achievements[i] && !common.achievements[i]))
            result.achievements[i] = 1;
    }
    for (unsigned i = 0; i < result.counters.size(); ++i) {
        if (i < personal.markCounters.size() && personal.markCounters[i]) {
            if (current.earned.counters[i] & personal.seatMask)
                result.counters[i] |= personal.markBits;
            continue;
        }
        const auto delta =
            static_cast<std::int64_t>(static_cast<std::int32_t>(current.counters[i])) -
            static_cast<std::int32_t>(common.counters[i]);
        result.counters[i] = static_cast<std::uint32_t>(
            std::clamp<std::int64_t>(static_cast<std::int32_t>(local.counters[i]) + delta, 0,
                                     std::numeric_limits<std::int32_t>::max()));
    }
    return result;
}
} // namespace isaac::lan
