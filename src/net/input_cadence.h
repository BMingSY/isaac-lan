#pragma once
#include <chrono>
#include <cstdint>
#include <stdexcept>

namespace isaac::lan {
// Timing of the movement sample represented by one authority pose. Reusing
// that sample advances the simulation but never acknowledges another input.
struct InputCadence {
    static constexpr auto holdLimit = std::chrono::milliseconds(500);
    static constexpr unsigned ticksPerSecond = 30;
    static constexpr unsigned maxHeldTicks = holdLimit.count() * ticksPerSecond / 1000;
    static_assert(maxHeldTicks <= 0xf, "Held input duration exceeds the four-bit wire field");
    bool paired = false;
    std::uint8_t heldTicks = 0;

    bool operator==(const InputCadence&) const = default;

    // Both the motion header and the high bits of the complete view carry
    // this same code. A repeated input cannot also be a fresh pair.
    std::uint8_t encode() const {
        validate();
        return (heldTicks << heldShift) | (paired ? pairFlag : 0);
    }
    static InputCadence decode(std::uint8_t code) {
        InputCadence value{(code & pairFlag) != 0, static_cast<std::uint8_t>(code >> heldShift)};
        value.validate();
        return value;
    }

  private:
    static constexpr unsigned pairFlag = 1, heldShift = 1;
    void validate() const {
        if (heldTicks > maxHeldTicks || (paired && heldTicks))
            throw std::runtime_error("Invalid input cadence");
    }
};
} // namespace isaac::lan
