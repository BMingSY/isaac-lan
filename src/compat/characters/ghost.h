#pragma once
#include <optional>
#include <span>

namespace isaac::compat::characters {
struct GhostRoomActor {
    unsigned slot;
    int dimension, room;
    bool ghost, connected;
    float x, y;
};
inline bool canWatch(const GhostRoomActor& actor, const GhostRoomActor& target) {
    return actor.ghost && actor.connected && target.connected && !target.ghost &&
           actor.slot != target.slot;
}
inline std::optional<GhostRoomActor>
ghostFollowTarget(const GhostRoomActor& actor, std::span<const GhostRoomActor> actors,
                  std::optional<unsigned> preferred = std::nullopt) {
    if (!actor.ghost || !actor.connected)
        return std::nullopt;
    if (preferred)
        for (const auto& candidate : actors)
            if (candidate.slot == *preferred && canWatch(actor, candidate)) {
                if (candidate.dimension == actor.dimension && candidate.room == actor.room)
                    return std::nullopt;
                return candidate;
            }
    std::optional<GhostRoomActor> survivor;
    for (const auto& candidate : actors) {
        if (candidate.ghost || !candidate.connected)
            continue;
        if (candidate.dimension == actor.dimension && candidate.room == actor.room)
            return std::nullopt;
        if (!survivor)
            survivor = candidate;
    }
    // A follower arrives beside the survivor in the destination's coordinates.
    // Retaining the departure coordinates can place it in an L-room's void.
    return survivor;
}
} // namespace isaac::compat::characters
