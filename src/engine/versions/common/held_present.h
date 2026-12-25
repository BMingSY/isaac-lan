#pragma once
#include "compat/game_ids.h"
#include "engine/versions/common/rooms_bindings.h"
#include <span>
#include <utility>
#include <vector>

namespace isaac::engine::native_rooms {
inline std::uintptr_t heldPresent(std::uintptr_t player, const Bindings::Layout& layout) {
    if (!player || !layout.player.heldEntity)
        return 0;
    // This is the player's live EntityPtr. A present has no Parent link
    // while carried and its room-local index can change during transfer.
    const auto held = *reinterpret_cast<const std::uintptr_t*>(player + layout.player.heldEntity);
    return held && *reinterpret_cast<const unsigned*>(held + layout.entity.type) ==
                       compat::ids::entity::christmasPresent
               ? held
               : 0;
}

inline void withHeldPresents(std::span<const std::uintptr_t> players,
                             const Bindings::Layout& layout, const auto& render) {
    // Player::Render uses the frame's hand attachment only in a carry pose.
    // Borrow it for the replica's draw without running pickup or throw logic.
    constexpr unsigned carrying = 3;
    struct Restore {
        std::vector<std::pair<unsigned*, unsigned>> saved;
        ~Restore() {
            for (auto [field, value] : saved)
                *field = value;
        }
    } restore;
    for (auto player : players) {
        if (!layout.player.carryPhase || !heldPresent(player, layout))
            continue;
        auto& phase = *reinterpret_cast<unsigned*>(player + layout.player.carryPhase);
        if (phase == 0) {
            restore.saved.emplace_back(&phase, phase);
            phase = carrying;
        }
    }
    render();
}
} // namespace isaac::engine::native_rooms
