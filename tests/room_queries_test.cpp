#include "test_support.h"
#include "native_call.h"
#include "engine/versions/common/room_queries.h"
#include <MinHook.h>
#include <array>
#include <cstring>
#include <windows.h>
#ifdef ISAAC_LAN_TEST_REPENTANCE
#include "engine/versions/repentance/entrypoints.h"
namespace entry = isaac::engine::repentance::entry;
constexpr unsigned queryEntry = entry::playerManagerHasPlayerType;
constexpr unsigned trinketEntry = entry::playerManagerFindTrinket;
constexpr bool returnsPointer = false;
#else
#include "engine/versions/repentance_plus/entrypoints.h"
namespace entry = isaac::engine::repentance_plus::entry;
constexpr unsigned queryEntry = entry::playerManagerFindPlayerType;
constexpr unsigned trinketEntry = entry::playerManagerHasTrinket;
constexpr bool returnsPointer = true;
#endif

namespace {
namespace queries = isaac::engine::native_room_queries;
constexpr unsigned birthrightEntry = entry::playerManagerFindBirthright;
constexpr unsigned multiplierEntry = entry::playerManagerTrinketMultiplier;
using Address = std::uintptr_t;
constexpr unsigned callerEntry = 0x100, queryReturn = callerEntry + 9;
unsigned char* image = nullptr;
int localKind = 7, teamKind = 31;
struct Manager {
    int* active = &localKind;
} manager;
unsigned calls = 0, errors = 0;
bool share = false, nested = false, throwQuery = false;
Address lastCaller = 0;
queries::Source lastSource{};

// Boolean results deliberately retain nonzero high EAX bits. A pointer-shaped
// trampoline would mistake an absent native result for a present player.
__attribute__((naked)) void nativeBoolean() {
    __asm__ __volatile__("movl (%ecx), %edx\n\t"
                         "movl 4(%esp), %eax\n\t"
                         "cmpl (%edx), %eax\n\t"
                         "movl $0x56341200, %eax\n\t"
                         "sete %al\n\tret $4");
}
__attribute__((naked)) void nativePointer() {
    __asm__ __volatile__("movl (%ecx), %eax\n\t"
                         "movl 4(%esp), %edx\n\t"
                         "cmpl (%eax), %edx\n\t"
                         "je 1f\n\txorl %eax, %eax\n1:\tret $4");
}
unsigned invoke(int kind) {
    const auto result =
        native_fixture::call(image + callerEntry, &manager, {static_cast<unsigned>(kind)});
    require(result.balanced && result.preserved, "Character query changed its native ABI");
    return returnsPointer ? result.eax : result.eax & 0xff;
}
void* __attribute__((thiscall)) trinket(Manager* self, int id, int* slot, bool backup) {
    if (self != &manager || *self->active != id || !slot || !backup)
        return nullptr;
    *slot = 2;
    return self->active;
}
int __attribute__((thiscall)) multiplier(Manager* self, int id) {
    return self == &manager && *self->active == id ? 3 : 0;
}
void policy(queries::Source source, int kind, Address caller, const std::function<void()>& query) {
    ++calls;
    lastSource = source;
    lastCaller = caller;
    struct Restore {
        int* previous = manager.active;
        ~Restore() {
            manager.active = previous;
        }
    } restore;
    if (share && kind == teamKind)
        manager.active = &teamKind;
    if (nested) {
        nested = false;
        require(invoke(localKind) == 0 && manager.active == &teamKind,
                "Nested query lost its outer borrowed roster");
    }
    query();
    if (throwQuery)
        throw std::runtime_error("Character query scope failure");
}
void otherPolicy(queries::Source, int, Address, const std::function<void()>& query) {
    query();
}
void patch(unsigned rva, auto function) {
    image[rva] = 0xe9;
    const auto relative = static_cast<std::int32_t>(reinterpret_cast<Address>(function) -
                                                    reinterpret_cast<Address>(image + rva + 5));
    std::memcpy(image + rva + 1, &relative, sizeof relative);
    std::memset(image + rva + 5, 0x90, 11);
}
void installation() {
    require(!queries::install(0, policy) && !queries::hasType(&manager, localKind),
            "Uninstalled query accepted a native call");
    constexpr unsigned imageSize = 0x600000;
    image = static_cast<unsigned char*>(
        VirtualAlloc(nullptr, imageSize, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE));
    require(image && MH_Initialize() == MH_OK, "Initialize query fixture");
    patch(queryEntry, returnsPointer ? nativePointer : nativeBoolean);
    patch(birthrightEntry, nativePointer);
#ifndef ISAAC_LAN_TEST_REPENTANCE
    patch(entry::playerManagerHasPlayerType, nativeBoolean);
    patch(entry::playerManagerHasBirthright, nativeBoolean);
#endif
    if constexpr (returnsPointer)
        patch(trinketEntry, nativeBoolean);
    else
        patch(trinketEntry, trinket);
    patch(multiplierEntry, multiplier);
    // Forward the incoming thiscall argument from a known image caller.
    const std::array<unsigned char, 12> caller{0xff, 0x74, 0x24, 0x04, 0xe8, 0,
                                               0,    0,    0,    0xc2, 0x04, 0};
    std::memcpy(image + callerEntry, caller.data(), caller.size());
    const auto relative = static_cast<std::int32_t>(queryEntry - queryReturn);
    std::memcpy(image + callerEntry + 5, &relative, sizeof relative);
    FlushInstructionCache(GetCurrentProcess(), image, imageSize);
    const auto base = reinterpret_cast<Address>(image);
    require(!queries::install(base, nullptr), "Missing query policy accepted");
    require(MH_CreateHook(image + queryEntry, reinterpret_cast<void*>(nativePointer), nullptr) ==
                MH_OK,
            "Prepare foreign query hook");
    require(!queries::install(base, policy) && !queries::hasType(&manager, localKind),
            "Conflicting install retained a callable query");
    require(MH_CreateHook(image + queryEntry, reinterpret_cast<void*>(nativePointer), nullptr) ==
                MH_ERROR_ALREADY_CREATED,
            "Failed install removed a foreign hook");
    require(MH_RemoveHook(image + queryEntry) == MH_OK &&
                MH_CreateHook(image + birthrightEntry, reinterpret_cast<void*>(nativeBoolean),
                              nullptr) == MH_OK &&
                !queries::install(base, policy) &&
                MH_RemoveHook(image + queryEntry) == MH_ERROR_NOT_CREATED,
            "Birthright conflict left the character hook installed");
    require(MH_RemoveHook(image + birthrightEntry) == MH_OK && queries::install(base, policy),
            "Query install did not recover after a conflict");
    require(queries::install(base, policy) && !queries::install(base, otherPolicy) &&
                !queries::install(base + 1, policy),
            "Query retry changed an installed configuration");
}
void behavior() {
    const auto localResult = returnsPointer ? reinterpret_cast<Address>(&localKind) : 1;
    const auto teamResult = returnsPointer ? reinterpret_cast<Address>(&teamKind) : 1;
    require(invoke(localKind) == localResult && invoke(teamKind) == 0 && calls == 2 &&
                lastCaller == queryReturn && lastSource == queries::Source::playerType,
            "Native result, scope forwarding or caller identity changed");
    require(queries::hasType(&manager, localKind) && !queries::hasType(&manager, teamKind) &&
                !queries::hasType(nullptr, teamKind) && calls == 2,
            "Direct query did not preserve the current scope or reentered the policy");
    share = true;
    const auto owner =
        native_fixture::call(image + birthrightEntry, &manager, {static_cast<unsigned>(teamKind)});
    require(owner.balanced && owner.preserved &&
                owner.eax == reinterpret_cast<Address>(&teamKind) && manager.active == &localKind &&
                lastSource == queries::Source::birthright,
            "Birthright lookup lost the actual holder or retained the borrowed team");
    const auto id = static_cast<unsigned>(teamKind);
#ifndef ISAAC_LAN_TEST_REPENTANCE
    const auto hasType =
        native_fixture::call(image + entry::playerManagerHasPlayerType, &manager, {id});
    require(hasType.balanced && hasType.preserved && (hasType.eax & 0xff) == 1 &&
                lastSource == queries::Source::playerType && manager.active == &localKind,
            "Character pool check lost its native Boolean result or team scope");
    const auto hasOwner =
        native_fixture::call(image + entry::playerManagerHasBirthright, &manager, {id});
    require(hasOwner.balanced && hasOwner.preserved && (hasOwner.eax & 0xff) == 1 &&
                lastSource == queries::Source::birthright && manager.active == &localKind,
            "Birthright pool check lost its native Boolean result or team scope");
#endif
    int slot = -1;
    const auto held = returnsPointer
                          ? native_fixture::call(image + trinketEntry, &manager, {id})
                          : native_fixture::call(image + trinketEntry, &manager,
                                                 {id, reinterpret_cast<Address>(&slot), 1});
    require(held.balanced && held.preserved && lastSource == queries::Source::trinket &&
                (returnsPointer ? (held.eax & 0xff) == 1
                                : held.eax == reinterpret_cast<Address>(&teamKind) && slot == 2) &&
                manager.active == &localKind,
            "Trinket lookup changed the output slot, result or roster");
    const auto count = native_fixture::call(image + multiplierEntry, &manager, {id});
    require(count.balanced && count.preserved && count.eax == 3 &&
                lastSource == queries::Source::trinket && manager.active == &localKind,
            "Native trinket multiplier was lost or treated as a Boolean");
    require(invoke(teamKind) == teamResult && manager.active == &localKind,
            "Team query did not restore its borrowed roster");
    nested = true;
    require(invoke(teamKind) == teamResult && manager.active == &localKind,
            "Nested native queries changed the outer result");
    throwQuery = true;
    require(invoke(teamKind) == 0 && errors == 1 && manager.active == &localKind,
            "Query exception crossed the native ABI or retained borrowed state");
    throwQuery = false;
    share = false;
    require(invoke(teamKind) == 0 && invoke(localKind) == localResult,
            "Restored room query retained team state");
}
} // namespace
namespace isaac::runtime {
void abort(const std::string&) {
    ++errors;
}
} // namespace isaac::runtime
int main() {
    installation();
    behavior();
    require(MH_Uninitialize() == MH_OK && VirtualFree(image, 0, MEM_RELEASE),
            "Release query fixture");
}
