#include "engine/versions/common/references_bindings.h"
#include "engine/versions/repentance/entrypoints.h"
#include "engine/versions/repentance/layout.h"
namespace isaac::engine::native_references {
namespace backend = repentance;
namespace layout = backend::layout;
const Bindings bindings{layout::entity::sprite,
                        backend::entry::entityPtrAssign,
                        backend::entry::bossHeldBombsResize,
                        {layout::entity::type, layout::entity::index, layout::entity::minecart,
                         layout::player::heldEntity, layout::entity::active, layout::entity::parent,
                         layout::entity::child, layout::entity::spawner},
                        {layout::entity::type, layout::entity::index, layout::heldBombs::container,
                         layout::heldBombs::map, layout::heldBombs::capacity,
                         layout::heldBombs::first, layout::heldBombs::count,
                         layout::heldBombs::blockElements}};
} // namespace isaac::engine::native_references
