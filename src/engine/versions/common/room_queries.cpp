#include "engine/versions/common/room_queries.h"
#include "engine/versions/common/room_query_bindings.h"
#include "engine/versions/common/hooks.h"
#include "runtime/session.h"

namespace isaac::engine::native_room_queries {
namespace {
std::uintptr_t image = 0;
Scope scope = nullptr;
bool installed = false;
using Hooks = native_hooks::Group<6>;

// Result and stack arguments must match the selected PlayerManager method.
// The same lookup may expose a player pointer in one version and AL in the other.
template <Source source, class Result, class... Extra> struct Query {
    using Native = Result(__attribute__((thiscall)) *)(void*, int, Extra...);
    inline static Native original = nullptr;
    static Result __attribute__((fastcall, noinline)) invoke(void* manager, void*, int kind,
                                                             Extra... extra) {
        const auto caller = reinterpret_cast<std::uintptr_t>(__builtin_return_address(0)) - image;
        Result result{};
        try {
            // Pass one reference through std::function even for multi-argument lookups.
            auto lookup = [&] { result = original(manager, kind, extra...); };
            scope(source, kind, caller, [&] { lookup(); });
        } catch (...) {
            runtime::abort("Native roster query failed");
            return {};
        }
        return result;
    }
    static bool add(Hooks& hooks, unsigned offset) {
        return hooks.add(image + offset, invoke, original);
    }
};
using FindType = Query<Source::playerType, void*>;
using HasType = Query<Source::playerType, bool>;
using FindBirthright = Query<Source::birthright, void*>;
using HasBirthright = Query<Source::birthright, bool>;
using FindTrinket = Query<Source::trinket, void*, void*, bool>;
using HasTrinket = Query<Source::trinket, bool>;
using TrinketMultiplier = Query<Source::trinket, int>;
} // namespace
bool install(std::uintptr_t base, Scope callback) {
    if (!base || !callback)
        return false;
    if (installed)
        return image == base && scope == callback;
    Hooks hooks;
    image = base;
    scope = callback;
    if ((bindings.findType && !FindType::add(hooks, bindings.findType)) ||
        !HasType::add(hooks, bindings.hasType) ||
        !FindBirthright::add(hooks, bindings.birthright) ||
        (bindings.hasBirthright && !HasBirthright::add(hooks, bindings.hasBirthright)) ||
        !(bindings.trinketReturnsPointer ? FindTrinket::add(hooks, bindings.trinket)
                                         : HasTrinket::add(hooks, bindings.trinket)) ||
        !TrinketMultiplier::add(hooks, bindings.trinketMultiplier) || !hooks.enable()) {
        image = 0;
        scope = nullptr;
        return false;
    }
    installed = true;
    return true;
}
bool hasType(void* manager, int kind) {
    if (!installed || !manager)
        return false;
    return bindings.findType ? FindType::original(manager, kind) != nullptr
                             : HasType::original(manager, kind);
}
} // namespace isaac::engine::native_room_queries
