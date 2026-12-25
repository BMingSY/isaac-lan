#include "test_support.h"
#include "engine/versions/common/held_present.h"
#include "engine/versions/common/rooms_bindings.h"
#include "engine/versions/common/checkpoint_familiars.h"
#include <windows.h>
#include <array>
#include <cstring>
#ifdef ISAAC_LAN_TEST_REPENTANCE
#include "engine/versions/repentance/entrypoints.h"
namespace backend = isaac::engine::repentance;
#else
#include "engine/versions/repentance_plus/entrypoints.h"
namespace backend = isaac::engine::repentance_plus;
#endif

namespace {
using Address = std::uintptr_t;
unsigned visits = 0, movie = 0;
void* observedFamiliar = nullptr;
void* expectedRoom = nullptr;
unsigned priceCalls = 0;
void __attribute__((thiscall)) enterA(void* familiar) {
    observedFamiliar = familiar;
    visits += 1;
}
void __attribute__((thiscall)) enterB(void* familiar) {
    observedFamiliar = familiar;
    visits += 10;
}
#ifdef ISAAC_LAN_TEST_REPENTANCE
int __attribute__((thiscall)) price(void* room, int variant, int subtype, int shopItem) {
    require(room == expectedRoom && variant == 100 && subtype == 51 && shopItem == 3,
            "Original price query lost its native arguments");
    ++priceCalls;
    return -2;
}
int __attribute__((thiscall)) discount(void* room, int shopItem, int base) {
    require(room == expectedRoom && shopItem == 3 && base == -2,
            "Original discount query lost its base price");
    ++priceCalls;
    return -1;
}
void __stdcall showMovie(unsigned id, bool cleanup) {
    require(!cleanup, "Dogma cinematic unexpectedly requested run cleanup");
    movie = id;
}
#else
int __attribute__((thiscall)) price(void* room, int variant, int subtype, int shopItem,
                                    void* buyer) {
    require(room == expectedRoom && variant == 100 && subtype == 51 && shopItem == 3 && !buyer,
            "Price query changed the borrowed-roster mode");
    ++priceCalls;
    return -2;
}
int __attribute__((thiscall)) discount(void* room, int shopItem, int base, void* buyer) {
    require(room == expectedRoom && shopItem == 3 && base == -2 && !buyer,
            "Discount query lost its base price or changed buyer mode");
    ++priceCalls;
    return -1;
}
void __stdcall showMovie(unsigned id, bool cleanup, unsigned mode) {
    require(!cleanup && mode == 1, "Dogma cinematic changed its native mode");
    movie = id;
}
#endif
void patch(unsigned char* image, unsigned rva, auto function) {
    image[rva] = 0xe9;
    const auto offset = static_cast<std::int32_t>(reinterpret_cast<Address>(function) -
                                                  reinterpret_cast<Address>(image + rva + 5));
    std::memcpy(image + rva + 1, &offset, sizeof offset);
}
void checkHeldPresent() {
    using namespace isaac::engine::native_rooms;
    const auto& layout = bindings.layout;
#ifdef ISAAC_LAN_TEST_REPENTANCE
    require(!layout.player.carryPhase && !heldPresent(1, layout),
            "Original Repentance must not access Christmas poses");
#else
    constexpr unsigned heldOffset = 0x1414, phaseOffset = 0x1f2c;
    alignas(Address) std::array<unsigned char, phaseOffset + sizeof(unsigned)> player{};
    alignas(Address) std::array<unsigned char, 64> gift{};
    const std::array players{reinterpret_cast<Address>(player.data())};
    auto& type = *reinterpret_cast<unsigned*>(gift.data() + layout.entity.type);
    auto& held = *reinterpret_cast<Address*>(player.data() + heldOffset);
    auto& phase = *reinterpret_cast<unsigned*>(player.data() + phaseOffset);
    type = isaac::compat::ids::entity::christmasPresent;
    require(!heldPresent(players[0], layout), "Loose present followed a player");
    held = reinterpret_cast<Address>(gift.data());
    require(heldPresent(players[0], layout) == held, "Held present lost its owner");
    try {
        withHeldPresents(players, layout, [&] {
            require(phase == 3, "Present did not use the native hand attachment");
            withHeldPresents(players, layout,
                             [&] { require(phase == 3, "Nested draw lost pose"); });
            require(phase == 3, "Nested draw reset outer pose");
            throw 1;
        });
    } catch (int) {
    }
    require(!phase, "Failed draw leaked a carry pose into simulation");
    phase = 4;
    withHeldPresents(players, layout, [&] { require(phase == 4, "Throw animation changed"); });
    phase = 0;
    type = isaac::compat::ids::entity::bomb;
    require(!heldPresent(players[0], layout), "Held bomb mistaken for a gift");
    withHeldPresents(players, layout, [&] { require(!phase, "Non-gift used a gift pose"); });
#endif
}
void checkpointFamiliars() {
    using namespace isaac::engine::native_rooms;
    const auto& layout = bindings.layout;
    constexpr unsigned renderArray = 0x1258;
    struct Array {
        bool borrowed;
        Address* data;
        unsigned capacity, count;
    };
    struct Room {
        std::array<unsigned char, renderArray> prefix{};
        Array list;
    };
    require(layout.room.entities + layout.entityList.renderArray == renderArray &&
                layout.entityList.data == offsetof(Array, data) &&
                layout.entityList.count == offsetof(Array, count),
            "Checkpoint must match the room array used by Player::Store");
    constexpr Address host = 11, guest = 12, parked = 13, stranger = 14;
    const std::array players{host, guest, parked};
    using Entity = std::array<unsigned char, 0x420>;
    Entity local{}, remote{}, other{}, pickup{}, removed{}, unowned{};
    auto init = [&](Entity& entity, Address owner, unsigned type, bool active) {
        const auto address = reinterpret_cast<Address>(entity.data());
        *reinterpret_cast<unsigned*>(address + layout.entity.type) = type;
        *reinterpret_cast<bool*>(address + layout.entity.active) = active;
        *reinterpret_cast<Address*>(address + layout.familiar.player) = owner;
        return address;
    };
    using namespace isaac::compat::ids;
    std::array present{init(local, host, entity::familiar, true)};
    const auto follower = init(remote, guest, entity::familiar, true);
    const auto dormant = init(other, parked, entity::familiar, true);
    std::array away{init(pickup, guest, entity::pickup, true), follower, follower,
                    init(removed, guest, entity::familiar, false),
                    init(unowned, stranger, entity::familiar, true)};
    std::array offline{dormant};
    Room a{{}, {false, present.data(), 1, 1}}, b{{}, {false, away.data(), 5, 5}},
        c{{}, {true, offline.data(), 1, 1}};
    const auto source = reinterpret_cast<Address>(&a);
    const auto destination = reinterpret_cast<Address>(&b);
    Address skip = destination;
    auto restored = [&] {
        require(!a.list.borrowed && a.list.data == present.data() && a.list.capacity == 1 &&
                    a.list.count == 1 && skip == destination && b.list.data == away.data() &&
                    b.list.count == away.size() && c.list.data == offline.data(),
                "Checkpoint leaked a borrowed array or suppressed a subsequent room save");
    };
    CheckpointFamiliars view(source, players);
    view.include(source);
    view.capture(skip, restored);
    away[1] = away[2] = present[0];
    view.include(destination);
    view.capture(skip, restored);
    away[1] = away[2] = follower;
    view.include(destination);
    view.include(reinterpret_cast<Address>(&c));
    auto capture = [&] {
        require(skip == source && a.list.borrowed && a.list.capacity == 3 && a.list.count == 3 &&
                    a.list.data[0] == present[0] && a.list.data[1] == follower &&
                    a.list.data[2] == dormant,
                "Checkpoint lost, duplicated or misattributed a familiar");
    };
    view.capture(skip, capture);
    restored();
    view.capture(skip, capture);
    restored();
    bool called = false;
    rejects(
        [&] {
            view.capture(skip, [&] {
                called = true;
                throw std::runtime_error("Interrupted native store");
            });
        },
        "Checkpoint hid the native store failure");
    require(called, "Missing checkpoint callback");
    restored();
    b.list.count = b.list.capacity + 1;
    rejects([&] { view.include(destination); }, "Invalid entity count reached checkpoint");
    b.list = {false, nullptr, 1, 1};
    rejects([&] { view.include(destination); }, "Missing room array reached checkpoint");
}
} // namespace
int main() {
    checkHeldPresent();
    checkpointFamiliars();
    const auto& bindings = isaac::engine::native_rooms::bindings;
    constexpr unsigned imageSize = 0x700000;
    auto* image = static_cast<unsigned char*>(
        VirtualAlloc(nullptr, imageSize, MEM_RESERVE | MEM_COMMIT, PAGE_EXECUTE_READWRITE));
    require(image, "Allocate room binding fixture");
    const auto base = reinterpret_cast<Address>(image);
    patch(image, backend::entry::managerShowCutscene, showMovie);
    patch(image, backend::entry::roomPickupPrice, price);
    patch(image, backend::entry::roomDiscountedPrice, discount);
#ifdef ISAAC_LAN_TEST_REPENTANCE
    patch(image, backend::entry::familiarNewRoom203, enterA);
    patch(image, backend::entry::familiarNewRoom221, enterB);
#else
    patch(image, backend::entry::engineRoomsRoomCall, enterA);
    (void)enterB;
#endif
    FlushInstructionCache(GetCurrentProcess(), image, imageSize);
    std::array<unsigned char, 64> familiar{};
    std::array<unsigned char, 64> room{};
    expectedRoom = room.data();
    auto& variant = *reinterpret_cast<unsigned*>(familiar.data() + bindings.layout.entity.variant);
    for (unsigned repeat = 0; repeat < 100; ++repeat) {
        variant = 203;
        bindings.familiarNewRoom(base, reinterpret_cast<Address>(familiar.data()));
        require(observedFamiliar == familiar.data(), "Room entry lost its familiar receiver");
        variant = 221;
        bindings.familiarNewRoom(base, reinterpret_cast<Address>(familiar.data()));
        variant = 202;
        bindings.familiarNewRoom(base, reinterpret_cast<Address>(familiar.data()));
        bindings.beginDogmaCinematic(base);
        require(bindings.pickupPrice(base, reinterpret_cast<Address>(room.data()), 100, 51, 3) ==
                    -1,
                "Room price adapter lost the native discounted price");
    }
#ifdef ISAAC_LAN_TEST_REPENTANCE
    require(visits == 1100, "Original inline room entry dispatched the wrong familiar");
#else
    require(visits == 300, "Native familiar room entry was not forwarded");
#endif
    require(movie == 25, "Dogma requested the wrong native cinematic");
    require(priceCalls == 200, "Room price skipped a native query");
    require(VirtualFree(image, 0, MEM_RELEASE), "Release room binding fixture");
}
