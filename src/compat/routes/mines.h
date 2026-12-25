#pragma once
#include "compat/game_ids.h"

namespace isaac::compat::routes {
inline bool mistNeedsStoreOwnerCheck(int variant) {
    constexpr int bumbo = 88, damocles = 202;
    return variant == bumbo || variant == damocles;
}
inline bool mistFamiliarQuery(bool storing, int type, int variant, int subtype) {
    constexpr int any = -1, abyssLocust = 231;
    return type == ids::entity::familiar && subtype == any &&
           (storing ? variant == any : mistNeedsStoreOwnerCheck(variant) || variant == abyssLocust);
}
inline bool escapeFollower(unsigned entityType, int dimension, bool escaping, bool lastOccupant) {
    return entityType == ids::entity::mothersShadow && dimension == ids::dimension::minesEscape &&
           escaping && lastOccupant;
}
inline bool acceptsShadow(int dimension, bool residentShadow) {
    return dimension == ids::dimension::minesEscape && !residentShadow;
}
} // namespace isaac::compat::routes
