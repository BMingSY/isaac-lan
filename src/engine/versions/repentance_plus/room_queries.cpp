#include "engine/versions/common/room_query_bindings.h"
#include "engine/versions/repentance_plus/entrypoints.h"

namespace isaac::engine::native_room_queries {
const Bindings bindings{
    .findType = repentance_plus::entry::playerManagerFindPlayerType,
    .hasType = repentance_plus::entry::playerManagerHasPlayerType,
    .birthright = repentance_plus::entry::playerManagerFindBirthright,
    .hasBirthright = repentance_plus::entry::playerManagerHasBirthright,
    .trinket = repentance_plus::entry::playerManagerHasTrinket,
    .trinketReturnsPointer = false,
    .trinketMultiplier = repentance_plus::entry::playerManagerTrinketMultiplier,
};
} // namespace isaac::engine::native_room_queries
