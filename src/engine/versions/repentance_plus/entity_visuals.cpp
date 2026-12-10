#include "engine/versions/common/entity_visuals_bindings.h"
#include "engine/versions/repentance_plus/entrypoints.h"
#include "engine/versions/repentance_plus/layout.h"
namespace isaac::engine::native_visuals {
namespace backend = repentance_plus;
namespace layout = backend::layout;
const Bindings bindings{
    layout::entity::type,
    layout::entity::sprite,
    layout::sprite::size,
    layout::familiar::extraData,
    backend::entry::nPCNeedlePrepareVisual,
    backend::entry::familiarRenderTether,
    {layout::familiarBody::dataVtable, layout::familiarBody::sprites, layout::familiarBody::layers},
    {layout::tether::dataVtable, layout::tether::points, layout::tether::capacity,
     layout::tether::first, layout::tether::count, layout::tether::sprite, layout::tether::size},
    layout::entity::variant,
    layout::pickup::flipSprite,
    layout::pickup::flipVisible,
    layout::familiar::weapon,
    layout::weapon::chargeBarMethod};
} // namespace isaac::engine::native_visuals
