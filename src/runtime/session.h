#pragma once
#include "core/sync_mode.h"
#include "core/lua_version.h"
#include <windows.h>
#include <functional>
#include <cstdint>
#include <string>
#include <span>
#include <array>

struct lua_State;
namespace isaac::lan {
struct RoomRequest;
}
namespace isaac::runtime {
void configureNetwork(unsigned hz, SyncMode mode);
bool lockstep();
void lockstepRoomEntry(const std::function<void()>& enter);
void lockstepEntityUpdate(std::uint32_t seed, const std::function<void()>& update);
void roomEntered(int door);
void roomLeaving();
void requestWindowClose();
bool install(std::uintptr_t image, void (*logger)(const std::string&), void (*halfUpdate)(),
             void (*restorePositions)());
bool bind(lua_State* state, HMODULE luaModule, isaac::lua::Version version);
bool halfAllowed();
void halfStep(const std::function<void()>& update);
int localViewSlot();
// Human seats in the simulation frame, excluding bots and temporary stand-ins.
unsigned simulatedPeers();
bool replica();
bool challengeActive();
bool christmasChallenge();
bool showPlayerOutlines();
bool allowChallengeEvent(const char* event);
void mapView(bool begin, int slot = -1, bool record = false);
void playerRoomCleared(int owner, int dimension, int index);
bool takeCollectiblePickup(int owner, unsigned actorSeed, int item, int charge, bool touched,
                           int varData, int pool);
std::array<int, 2> challengeDestination();
bool allowRoomEntry(unsigned slot, int fromDimension, int fromRoom, int dimension, int room,
                    bool teleport);
int craftingBagViewTarget();
unsigned difficulty();
bool startingPartyHasCharacter(int kind);
bool ending();
void present();
void refreshAutomation(std::uint32_t renderFrame);
void pollLocalConsole();
void beginStage(bool same, int animation, unsigned restart = 0, unsigned cinematic = 0,
                std::span<const std::string> departureAnimations = {});
void ordinaryFloorDeparture();
void prepareEnding();
bool beginEnding(unsigned ending, bool completed = false);
void beginRewind(std::span<const std::uint8_t> bytes);
bool requestRoom(const lan::RoomRequest&);
std::uint32_t tick();
std::uint32_t worldEpoch();
void abort(const std::string& error);
void beforeExit(bool save);
void afterExit(bool save);
} // namespace isaac::runtime
