#include "engine/versions/common/room_query_bindings.h"
#include "engine/versions/repentance/entrypoints.h"

namespace isaac::engine::native_room_queries {
const Bindings bindings{
    .findType = 0,
    .hasType = repentance::entry::playerManagerHasPlayerType,
    .birthright = repentance::entry::playerManagerFindBirthright,
    .hasBirthright = 0,
    .trinket = repentance::entry::playerManagerFindTrinket,
    .trinketReturnsPointer = true,
    .trinketMultiplier = repentance::entry::playerManagerTrinketMultiplier,
};
} // namespace isaac::engine::native_room_queries
