#pragma once
#include "net/input_cadence.h"
#include <cstdint>
#include <optional>

namespace isaac::runtime {
// Input service runs at several boundaries within each native render frame.
// Guest samples are coalesced there; host samples follow simulation calls.
class InputSchedule {
    std::optional<std::uint32_t> capturedFrame;
    unsigned intervalFrames;

  public:
    explicit InputSchedule(unsigned hz = 60) : intervalFrames(hz == 30 ? 2 : 1) {}
    bool capture(bool host, bool simulationStep, std::uint32_t frame) {
        if (host ? !simulationStep : capturedFrame && frame - *capturedFrame < intervalFrames)
            return false;
        capturedFrame = frame;
        return true;
    }
    // A preview sampled on this physical frame can already be in flight.
    // Unsent changes (including a skipped 30 Hz sample) belong to the next slot.
    std::uint32_t previewSequence(std::uint32_t next, std::uint32_t frame, bool matches) const {
        return next && matches && capturedFrame == frame ? next - 1 : next;
    }
};

// Observe consumption at completed simulation boundaries, not network arrival
// times. No extrapolation across a command gap, pause or room handoff.
class InputConsumption {
    static constexpr unsigned stableSteps = 3;
    std::uint32_t lastTick = 0, lastSequence = 0;
    unsigned pairs = 0;
    std::uint8_t heldTicks = 0;
    bool live = false;

  public:
    void observe(std::uint32_t tick, std::uint32_t sequence, bool enabled) {
        const bool continuous = live && enabled && tick == lastTick + 1;
        if (continuous && sequence == lastSequence) {
            if (heldTicks < lan::InputCadence::maxHeldTicks)
                ++heldTicks;
        } else
            heldTicks = 0;
        if (continuous && sequence == lastSequence + 2) {
            if (pairs < stableSteps)
                ++pairs;
        } else
            pairs = 0;
        lastSequence = sequence;
        lastTick = tick;
        live = enabled;
    }
    std::uint32_t sequence() const {
        return lastSequence;
    }
    lan::InputCadence cadence() const {
        return {pairs == stableSteps, heldTicks};
    }
};
} // namespace isaac::runtime
