#pragma once
#include "core/input_actions.h"
#include "net/protocol.h"

namespace isaac::input {
// One local source shared by network capture and render-time prediction.
// Stale decisions retain ownership but release gameplay controls.
class AutomationInput {
    bool enabled = false;
    std::uint16_t held = 0, edges = 0;
    std::uint32_t updated = 0;

  public:
    static constexpr std::uint16_t bomb = 1u << action::bomb;
    static constexpr std::uint16_t axes = bomb - 1;
    static constexpr std::uint16_t allowed = axes | bomb;
    void set(bool active, std::uint16_t buttons, std::uint32_t frame) {
        if (!active) {
            clear();
            return;
        }
        if (!enabled || frame - updated > 3)
            held = edges = 0;
        enabled = true;
        buttons &= allowed;
        edges |= buttons & ~held;
        held = buttons;
        updated = frame;
    }
    void clear() {
        enabled = false;
        held = edges = 0;
    }
    lan::InputFrame compose(lan::InputFrame physical, std::uint32_t frame, bool consume) {
        if (!enabled)
            return physical;
        physical.pointer = {};
        if (frame - updated > 3)
            held = edges = 0;
        for (unsigned id = 0; id < action::bomb; ++id)
            physical.values[id] = (held & (1u << id)) ? 65535 : 0;
        // An intentional bomb press is additive. Preserve a human bomb,
        // all other consumables and the menu controls on every sample.
        if (held & bomb)
            physical.values[action::bomb] = 65535;
        physical.triggered = (physical.triggered & ~axes) | edges;
        if (consume)
            edges = 0;
        return physical;
    }
};
} // namespace isaac::input
