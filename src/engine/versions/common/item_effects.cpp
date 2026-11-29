#include "engine/versions/common/player_seats.h"
#include "engine/item_effects.h"
#include "engine/moving_box.h"
#include "engine/rooms.h"
#include "engine/versions/common/item_bindings.h"
#include "compat/items/starting_rewards.h"
#include <MinHook.h>
#include "engine/lua_api.h"
#include "runtime/session.h"
#include "net/protocol.h"
#include <cstring>
#include <array>

namespace isaac::engine::items {
namespace {
const auto& binding = native_items::bindings;
const auto& layout = binding.layout;
using Address = std::uintptr_t;
Address image;
isaac::lua::API lua;
using Queue = void(__attribute__((thiscall)) *)(void*, void*, int, unsigned char, int, int);
using Drop = Address(__attribute__((thiscall)) *)(void*, int, void*, bool);
Queue originalQueue;
void* originalQueueEntry;
void* originalAddEntry;
bool installed;
using LegacyQueue = void(__attribute__((thiscall)) *)(void*, void*, int, unsigned char, int);
using LegacyAdd = void(__attribute__((thiscall)) *)(void*, int, int, bool, int, int);
constexpr unsigned spriteWrapperBytes = 8;
constexpr unsigned playerEntity = 1, maxRoster = 32;
template <class T> T engine(unsigned offset) {
    return reinterpret_cast<T>(image + offset);
}
compat::items::StartingRewards rewards;
template <class T> T& at(Address p, unsigned offset) {
    return *reinterpret_cast<T*>(p + offset);
}
using Add = void(__attribute__((thiscall)) *)(void*, int, int, bool, int, int, int);
Add originalAdd;
void __attribute__((thiscall)) forwardAdd(void* player, int item, int charge, bool first, int slot,
                                          int data, int pool) {
    if (layout.pickup.pool)
        reinterpret_cast<Add>(originalAddEntry)(player, item, charge, first, slot, data, pool);
    else
        reinterpret_cast<LegacyAdd>(originalAddEntry)(player, item, charge, first, slot, data);
}
void __attribute__((thiscall)) forwardQueue(void* player, void* config, int charge,
                                            unsigned char flags, int data, int pool) {
    if (layout.pickup.pool)
        reinterpret_cast<Queue>(originalQueueEntry)(player, config, charge, flags, data, pool);
    else
        reinterpret_cast<LegacyQueue>(originalQueueEntry)(player, config, charge, flags, data);
}
using ReviveCollectible = void(__attribute__((thiscall)) *)(void*, unsigned, bool);
// Both audited versions consume two stack words (RET 8). The second is an unused caller
// scratch word, absent from older public prototypes; preserve it verbatim.
using ReviveTrinket = void(__attribute__((thiscall)) *)(void*, unsigned, unsigned);
ReviveCollectible originalReviveCollectible;
ReviveTrinket originalReviveTrinket;
void inRevivalRoom(void* player, const std::function<void()>& revive) {
    const auto address = reinterpret_cast<Address>(player);
    const auto controller =
        engine::player_seats::owner(address, at<int>(address, layout.player.controller));
    // PlayerManager resolves pending deaths outside Room::Update. Its current
    // viewport is not necessarily the revived actor's room. Existing scopes
    // and solo play already own the correct native context.
    if (!rooms::withPlayer(controller - 1, revive))
        revive();
}
void __attribute__((fastcall)) reviveCollectible(void* player, void*, unsigned item, bool owned) {
    inRevivalRoom(player, [&] { originalReviveCollectible(player, item, owned); });
}
void __attribute__((fastcall)) reviveTrinket(void* player, void*, unsigned item, unsigned scratch) {
    inRevivalRoom(player, [&] { originalReviveTrinket(player, item, scratch); });
}
void addAt(Address caller, void* player, int item, int charge, bool first, int slot, int data,
           int pool) {
    // Only the checked native Blessing site is a starting reward.
    if (caller == image + binding.entry.edensBlessingGranted)
        rewards.record(item);
    originalAdd(player, item, charge, first, slot, data, pool);
}
void __attribute__((fastcall)) add(void* player, void*, int item, int charge, bool first, int slot,
                                   int data, int pool) {
    addAt(reinterpret_cast<Address>(__builtin_return_address(0)), player, item, charge, first, slot,
          data, pool);
}
void __attribute__((fastcall)) addLegacy(void* player, void*, int item, int charge, bool first,
                                         int slot, int data) {
    addAt(reinterpret_cast<Address>(__builtin_return_address(0)), player, item, charge, first, slot,
          data, native_items::unavailablePool);
}
void queueAt(Address caller, void* player, void* config, int charge, unsigned char flags, int data,
             int pool) {
    const auto item = reinterpret_cast<Address>(config), actor = reinterpret_cast<Address>(player);
    // Lua grants, starting items, crafting and restoration retain the native queue.
    if (caller == image + binding.entry.pickupQueuedCollectible && item &&
        at<int>(item, layout.itemConfig.type) != layout.itemConfig.trinket &&
        runtime::takeCollectiblePickup(
            isaac::engine::player_seats::owner(actor, at<int>(actor, layout.player.controller)) - 1,
            at<unsigned>(actor, layout.entity.initSeed), at<int>(item, layout.itemConfig.id),
            charge, flags & 1, data, pool))
        return;
    originalQueue(player, config, charge, flags, data, pool);
}
void __attribute__((fastcall)) queue(void* player, void*, void* config, int charge,
                                     unsigned char flags, int data, int pool) {
    queueAt(reinterpret_cast<Address>(__builtin_return_address(0)), player, config, charge, flags,
            data, pool);
}
void __attribute__((fastcall)) queueLegacy(void* player, void*, void* config, int charge,
                                           unsigned char flags, int data) {
    queueAt(reinterpret_cast<Address>(__builtin_return_address(0)), player, config, charge, flags,
            data, native_items::unavailablePool);
}
enum class PlayerAccess { mutation, view, snapshot };
Address playerArgument(lua_State* L, PlayerAccess access = PlayerAccess::mutation) {
    const bool snapshot = access == PlayerAccess::snapshot;
    if (!rooms::virtualized() || (access == PlayerAccess::mutation && runtime::replica()) ||
        (!snapshot && !rooms::viewReady()) || lua.rawLength(L, 1) != spriteWrapperBytes)
        return 0;
    const auto wrapper = static_cast<Address*>(lua.toUserdata(L, 1));
    if (!wrapper || !wrapper[1])
        return 0;
    const auto actor = wrapper[1] - layout.entity.sprite;
    const auto game = at<Address>(image, binding.globals.game);
    if (!game)
        return 0;
    const auto roster = game + layout.game.players;
    const auto first = at<Address>(roster, layout.vector.begin);
    const auto last = at<Address>(roster, layout.vector.end);
    if (!first || last < first || (last - first) % sizeof(Address) ||
        last - first > maxRoster * sizeof(Address))
        return 0;
    bool found = false;
    for (auto entry = first; entry < last; entry += sizeof(Address))
        found |= at<Address>(entry, 0) == actor;
    const auto controller =
        found ? isaac::engine::player_seats::owner(actor, at<int>(actor, layout.player.controller))
              : 0;
    return found && controller >= 1 && controller <= static_cast<int>(party::maxPlayers) &&
                   (snapshot || (rooms::connected() & (1u << (controller - 1)))) &&
                   at<unsigned>(actor, layout.entity.type) == playerEntity &&
                   (snapshot || at<bool>(actor, layout.entity.active))
               ? actor
               : 0;
}
int smeltedTrinkets(lua_State* L) {
    try {
        const auto actor = playerArgument(L, PlayerAccess::snapshot);
        if (!actor)
            throw std::runtime_error("Smelted trinkets require a listed player");
        namespace smelted = engine::native_smelted_trinkets;
        if (lua.getTop(L) == 1) {
            const auto values = smelted::capture(binding.smeltedTrinkets, actor);
            lan::Writer writer(lan::Message::world);
            writer.u16(values.size());
            for (const auto& entry : values) {
                writer.u16(entry.id);
                writer.u16(entry.counts.normal);
                writer.u16(entry.counts.golden);
            }
            lua.pushLString(L, reinterpret_cast<const char*>(writer.bytes.data() + 1),
                            writer.bytes.size() - 1);
            return 1;
        }
        if (!runtime::replica())
            throw std::runtime_error("Only replicas restore smelted trinkets");
        std::size_t size = 0;
        const auto bytes = lua.checkString(L, 2, &size);
        lan::Reader reader({reinterpret_cast<const std::uint8_t*>(bytes), size});
        const auto count = reader.u16();
        if (count >= smelted::maxTypes)
            throw std::runtime_error("Too many smelted trinkets");
        smelted::State desired;
        desired.reserve(count);
        for (unsigned i = 0; i < count; ++i) {
            const auto id = reader.u16(), normal = reader.u16(), golden = reader.u16();
            if (normal > INT16_MAX || golden > INT16_MAX)
                throw std::runtime_error("Invalid smelted trinket count");
            desired.push_back(
                {id, {static_cast<std::int16_t>(normal), static_cast<std::int16_t>(golden)}});
        }
        reader.finish();
        lua.pushInteger(L, smelted::restore(binding.smeltedTrinkets, actor, desired) ? 1 : 0);
    } catch (const std::exception& error) {
        runtime::abort(error.what());
        lua.pushBoolean(L, false);
    }
    return 1;
}
int inventoryOrder(lua_State* L) {
    try {
        const auto actor = playerArgument(L, PlayerAccess::snapshot);
        if (!actor)
            throw std::runtime_error("Inventory order requires a listed player");
        if (lua.getTop(L) == 1) {
            lan::Writer writer(lan::Message::world);
            for (const auto id :
                 engine::native_inventory_order::capture(binding.inventoryOrder, actor))
                writer.u32(static_cast<std::uint32_t>(id));
            lua.pushLString(L, reinterpret_cast<const char*>(writer.bytes.data() + 1),
                            writer.bytes.size() - 1);
            return 1;
        }
        if (!runtime::replica())
            throw std::runtime_error("Only replicas restore inventory order");
        std::size_t size = 0;
        const auto bytes = lua.checkString(L, 2, &size);
        lan::Reader reader({reinterpret_cast<const std::uint8_t*>(bytes), size});
        engine::native_inventory_order::State desired;
        for (auto& id : desired)
            id = std::bit_cast<std::int32_t>(reader.u32());
        reader.finish();
        engine::native_inventory_order::restore(binding.inventoryOrder, actor,
                                                at<Address>(image, binding.globals.game), desired);
        lua.pushBoolean(L, true);
        return 1;
    } catch (const std::exception& error) {
        runtime::abort(error.what());
        lua.pushBoolean(L, false);
        return 1;
    }
}
int activeData(lua_State* L) {
    try {
        const auto actor = playerArgument(L, PlayerAccess::snapshot);
        if (!actor)
            throw std::runtime_error("Active item data requires a listed player");
        if (lua.getTop(L) == 1) {
            lan::Writer writer(lan::Message::world);
            for (const auto& item :
                 engine::native_active_items::capture(binding.activeItems, actor)) {
                writer.u32(static_cast<std::uint32_t>(item.id));
                writer.u32(static_cast<std::uint32_t>(item.data));
            }
            writer.u8(presentation::moving_box::capture(actor));
            lua.pushLString(L, reinterpret_cast<const char*>(writer.bytes.data() + 1),
                            writer.bytes.size() - 1);
            return 1;
        }
        if (!runtime::replica())
            throw std::runtime_error("Only replicas restore active item data");
        std::size_t size = 0;
        const auto bytes = lua.checkString(L, 2, &size);
        lan::Reader reader({reinterpret_cast<const std::uint8_t*>(bytes), size});
        engine::native_active_items::State state;
        for (auto& item : state) {
            item.id = std::bit_cast<std::int32_t>(reader.u32());
            item.data = std::bit_cast<std::int32_t>(reader.u32());
        }
        const auto boxFull = reader.u8();
        if (boxFull > 1)
            throw std::runtime_error("Invalid Moving Box display state");
        reader.finish();
        engine::native_active_items::restore(binding.activeItems, actor,
                                             at<Address>(image, binding.globals.game), state);
        presentation::moving_box::apply(actor, boxFull != 0);
        lua.pushBoolean(L, true);
        return 1;
    } catch (const std::exception& error) {
        runtime::abort(error.what());
        lua.pushBoolean(L, false);
        return 1;
    }
}
Address itemConfig(int id) {
    using Config = Address(__cdecl*)();
    using Item = Address(__attribute__((thiscall))*)(void*, int);
    const auto config = engine<Config>(binding.entry.managerGetItemConfig)();
    return config ? engine<Item>(binding.entry.itemConfigGetCollectible)(
                        reinterpret_cast<void*>(config), id)
                  : 0;
}
int activeCharge(lua_State* L) {
    const auto actor = playerArgument(L, PlayerAccess::view);
    const int slot = static_cast<int>(lua.checkInteger(L, 2));
    if (!actor || slot < 0 || slot >= 4)
        return 0;
    using Query = int(__attribute__((thiscall))*)(void*, int);
    auto player = reinterpret_cast<void*>(actor);
    lua.pushInteger(L, binding.chargeType(image, player, slot));
    lua.pushInteger(L, engine<Query>(binding.entry.playerActiveMaxCharge)(player, slot));
    return 2;
}
int addActiveCharge(lua_State* L) {
    const auto actor = playerArgument(L);
    const int slot = static_cast<int>(lua.checkInteger(L, 2));
    const int amount = static_cast<int>(lua.checkInteger(L, 3));
    if (!actor || slot < 0 || slot >= 4 || amount < 0 || amount > 1024)
        return 0;
    // Both versions use thiscall, RET 20. Native owns capacity, charge type, battery overflow
    // and the charge-complete presentation. No discharge or forced overcharge.
    using AddCharge = int(__attribute__((thiscall))*)(void*, int, int, bool, bool, bool);
    lua.pushInteger(L, engine<AddCharge>(binding.entry.playerAddActiveCharge)(
                           reinterpret_cast<void*>(actor), amount, slot, false, false, false));
    return 1;
}
int take(lua_State* L) {
    const auto actor = playerArgument(L);
    const int id = static_cast<int>(lua.checkInteger(L, 2));
    if (!actor || !id || !itemConfig(id))
        return 0;
    using Has = bool(__attribute__((thiscall))*)(void*, int, bool);
    if (!engine<Has>(binding.entry.playerHasCollectible)(reinterpret_cast<void*>(actor), id, true))
        return 0;
    // The native method owns inventory removal and active/Schoolbag bookkeeping.
    const auto pickup = engine<Drop>(binding.entry.playerDropCollectible)(
        reinterpret_cast<void*>(actor), id, nullptr, true);
    if (!pickup)
        return 0;
    lua.pushInteger(L, at<int>(pickup, layout.pickup.charge));
    lua.pushInteger(L, at<int>(pickup, layout.pickup.varData));
    lua.pushInteger(L, layout.pickup.pool ? at<int>(pickup, *layout.pickup.pool)
                                          : native_items::unavailablePool);
    using Remove = void(__attribute__((thiscall))*)(void*);
    reinterpret_cast<Remove>(at<Address>(at<Address>(pickup, 0), layout.entity.removeMethod))(
        reinterpret_cast<void*>(pickup));
    return 3;
}
int give(lua_State* L) {
    const auto actor = playerArgument(L);
    const int id = static_cast<int>(lua.checkInteger(L, 2));
    const int charge = static_cast<int>(lua.checkInteger(L, 3));
    const bool first = lua.toBoolean(L, 4);
    const int data = static_cast<int>(lua.checkInteger(L, 5));
    const int pool = static_cast<int>(lua.checkInteger(L, 6));
    const auto config = itemConfig(id);
    if (!actor || !id || !config) {
        lua.pushBoolean(L, false);
        return 1;
    }
    if (at<int>(config, layout.itemConfig.type) == layout.itemConfig.active) {
        const int previous = at<int>(actor, layout.player.primaryActive);
        if (previous)
            engine<Drop>(binding.entry.playerDropCollectible)(reinterpret_cast<void*>(actor),
                                                              previous, nullptr, false);
    }
    originalAdd(reinterpret_cast<void*>(actor), id, charge, first, 0, data, pool);
    lua.pushBoolean(L, true);
    return 1;
}
int name(lua_State* L) {
    const auto config = itemConfig(static_cast<int>(lua.checkInteger(L, 1)));
    if (!config)
        return 0;
    const auto str = config + layout.itemConfig.name;
    const auto size = at<unsigned>(str, layout.string.size);
    if (size > 1024)
        return 0;
    const auto data = at<unsigned>(str, layout.string.capacity) > layout.string.inlineCapacity
                          ? at<Address>(str, 0)
                          : str;
    const char* text = reinterpret_cast<const char*>(data);
    if (size && text[0] == '#') {
        using Lookup =
            const char*(__attribute__((thiscall))*)(void*, const char*, int, const char*, bool*);
        const auto manager = at<Address>(image, binding.globals.manager);
        const auto table = manager + layout.manager.stringTable;
        bool missing = false;
        const auto translated = engine<Lookup>(binding.entry.stringTableLookup)(
            reinterpret_cast<void*>(table), "Items", at<int>(table, 0), text + 1, &missing);
        if (!missing && translated && strnlen(translated, 1025) <= 1024)
            text = translated;
    }
    lua.pushString(L, text);
    return 1;
}
} // namespace
bool install(Address base) {
    if (!base || installed)
        return false;
    image = base;
    std::array<void*, 4> targets{};
    unsigned created = 0;
    auto hook = [&](unsigned entry, auto replacement, void** original) {
        const auto target = reinterpret_cast<void*>(image + entry);
        if (MH_CreateHook(target, reinterpret_cast<void*>(replacement), original) != MH_OK)
            return false;
        targets[created++] = target;
        return true;
    };
    bool ok = (layout.pickup.pool
                   ? hook(binding.entry.playerAddCollectible, add, &originalAddEntry)
                   : hook(binding.entry.playerAddCollectible, addLegacy, &originalAddEntry)) &&
              (layout.pickup.pool
                   ? hook(binding.entry.playerQueueItem, queue, &originalQueueEntry)
                   : hook(binding.entry.playerQueueItem, queueLegacy, &originalQueueEntry)) &&
              hook(binding.entry.playerReviveCollectible, reviveCollectible,
                   reinterpret_cast<void**>(&originalReviveCollectible)) &&
              hook(binding.entry.playerReviveTrinket, reviveTrinket,
                   reinterpret_cast<void**>(&originalReviveTrinket));
    if (ok && binding.installCompatibility)
        ok = binding.installCompatibility(base);
    if (ok) {
        originalAdd = forwardAdd;
        originalQueue = forwardQueue;
        for (unsigned i = 0; i < created; ++i)
            if (MH_QueueEnableHook(targets[i]) != MH_OK) {
                ok = false;
                break;
            }
        if (ok)
            ok = MH_ApplyQueued() == MH_OK;
    }
    if (!ok) {
        while (created)
            MH_RemoveHook(targets[--created]);
        originalAdd = nullptr;
        originalQueue = nullptr;
        originalAddEntry = originalQueueEntry = nullptr;
        originalReviveCollectible = nullptr;
        originalReviveTrinket = nullptr;
        image = 0;
    }
    installed = ok;
    return ok;
}
bool bind(lua_State* L, HMODULE module) {
    using S = isaac::lua::Symbol;
    if (!lua.load(module, {S::toUserdata, S::rawLength, S::checkInteger, S::toBoolean,
                           S::pushInteger, S::pushBoolean, S::pushString, S::pushClosure,
                           S::setField, S::getTop, S::checkString, S::pushLString}))
        return false;
    for (const auto& [key, fn] : std::array<std::pair<const char*, isaac::lua::Function>, 8>{
             {{"items_take_collectible", take},
              {"items_give_collectible", give},
              {"items_collectible_name", name},
              {"items_active_charge", activeCharge},
              {"items_add_active_charge", addActiveCharge},
              {"items_active_data", activeData},
              {"actor_inventory_order", inventoryOrder},
              {"actor_smelted_trinkets", smeltedTrinkets}}}) {
        lua.pushClosure(L, fn, 0);
        lua.setField(L, -2, key);
    }
    return true;
}
void startingRewards(const std::function<void()>& start, bool shared) {
    rewards = {};
    if (shared)
        rewards.begin();
    try {
        start();
    } catch (...) {
        rewards = {};
        throw;
    }
    rewards.finish();
}
void grantStartingRewards(void* player, unsigned slot) {
    for (const int item : rewards.take(slot))
        originalAdd(player, item, -1, true, 0, 0, 0);
}
bool initializeBlueRoom(void* game, int source, int destination, int direction) {
    using Initialize = bool(__attribute__((thiscall))*)(void*, int, int, int);
    return reinterpret_cast<Initialize>(image + binding.entry.levelTryInitializeBlueRoom)(
        game, source, destination, direction);
}
void leaveRoom(void* player) {
    const auto address = reinterpret_cast<Address>(player);
    const auto beam = at<Address>(address, layout.player.megaBlastLaser);
    if (!beam)
        return;
    // Remove the departure room's laser through its engine owner, then detach
    // the registered EntityPtr. Player::Update creates the next room's laser
    // using the unchanged native remaining duration; item use is not replayed.
    using Remove = void(__attribute__((thiscall))*)(void*);
    reinterpret_cast<Remove>(at<Address>(at<Address>(beam, 0), layout.entity.removeMethod))(
        reinterpret_cast<void*>(beam));
    using Assign = void(__attribute__((fastcall))*)(void*, void*);
    reinterpret_cast<Assign>(image + binding.entry.entityPtrAssign)(
        reinterpret_cast<void*>(address + layout.player.megaBlastLaser), nullptr);
}
} // namespace isaac::engine::items
