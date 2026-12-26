#pragma once
#include "net/messages.h"
#include <array>
#include <map>

namespace isaac::lan {
// Reliable events and their short-lived realtime copies share an ordinal.
// Wait for missing predecessors, then consume each press on its own host update.
class InputEvents {
    // Keep 13 copies per press. Space out the tail so realtime packets
    // still cover a 250 ms blackout at 60 Hz while reliable retry backs off.
    static constexpr std::uint32_t continuousAge = 8, maxSampleAge = 120, maxPending = 128;
    static constexpr std::array<std::uint32_t, 4> laterAges{10, 12, 16, 20};
    std::uint32_t sent = 0, consumed = 0;
    std::vector<InputEvent> repeated;
    std::array<InputEvent, maxRepeatedInputEvents> copies{};
    std::map<std::uint32_t, InputSample> pending;

  public:
    std::optional<InputEvent> submit(const InputSample& sample) {
        std::erase_if(repeated, [&](const auto& event) {
            return sample.sequence - event.sample.sequence > laterAges.back();
        });
        if (!sample.input.triggered)
            return {};
        if (repeated.size() == maxRepeatedInputEvents)
            repeated.erase(repeated.begin());
        repeated.push_back({++sent, sample});
        return repeated.back();
    }
    std::span<const InputEvent> recent(std::uint32_t sequence) {
        if (repeated.empty() || sequence - repeated.front().sample.sequence <= continuousAge)
            return repeated;
        const auto end =
            std::copy_if(repeated.begin(), repeated.end(), copies.begin(), [&](const auto& event) {
                const auto age = sequence - event.sample.sequence;
                return age <= continuousAge || std::ranges::find(laterAges, age) != laterAges.end();
            });
        return {copies.begin(), end};
    }
    void receive(const InputEvent& event) {
        if (!event.id || !event.sample.input.triggered)
            throw std::runtime_error("Invalid input event");
        if (event.id <= consumed)
            return;
        if (event.id - consumed > maxPending)
            throw std::runtime_error("Input event queue limit exceeded");
        pending.try_emplace(event.id, event.sample);
    }
    std::uint16_t consume(std::uint32_t sequence, const std::optional<InputRoom>& room,
                          bool fresh) {
        while (!pending.empty()) {
            auto first = pending.begin();
            const auto& sample = first->second;
            if (first->first != consumed + 1 || sample.sequence > sequence)
                break;
            std::uint16_t edges = 0;
            if (fresh && sequence - sample.sequence <= maxSampleAge &&
                (!room || !sample.room || room->epoch == sample.room->epoch))
                edges = retainedInputEdges(sample.input, sample.room, room);
            ++consumed;
            pending.erase(first);
            if (edges)
                return edges;
        }
        return 0;
    }
};
} // namespace isaac::lan
