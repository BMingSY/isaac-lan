#pragma once
#include "compat/game_ids.h"

namespace isaac::compat::bosses {
inline constexpr int rotgutStomach = -14, rotgutHeart = -15;
// Rotgut's first phase swallows every player in its room, then requests the
// first stomach with a null actor. Later crawlspace doors remain per player.
inline bool rotgutSwallow(int index, int direction, int animation, int dimension,
                          unsigned entityType, unsigned variant) {
    return index == rotgutStomach && direction == -1 && animation == 2 &&
           (dimension == -1 || dimension == 0) && entityType == ids::entity::rotgut && variant == 0;
}
inline bool rotgutReturnRoute(int source, int index, int origin) {
    return source == rotgutHeart && index == origin && origin >= -20 && origin < 169 &&
           origin != rotgutStomach && origin != rotgutHeart;
}
// The replica can temporarily see an empty heart room while replacing the
// native entities. Only the authority can declare the encounter finished.
inline bool rotgutReplicaReturn(int source, int index, int origin, int sourceDimension,
                                int destinationDimension, bool teleport) {
    return !teleport && sourceDimension == 0 && destinationDimension == 0 &&
           rotgutReturnRoute(source, index, origin);
}
// Once the heart is gone, native Room::Update returns the room's survivors
// together, again without an actor. Ordinary crawlspace exits stay per player.
inline bool rotgutReturn(int source, int index, int origin, int direction, int animation,
                         int dimension) {
    return rotgutReturnRoute(source, index, origin) && direction == -1 && animation == 0 &&
           (dimension == -1 || dimension == 0);
}
} // namespace isaac::compat::bosses
