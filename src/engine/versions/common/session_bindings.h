#pragma once
#include "engine/session_backend.h"
#include "engine/versions/common/hooks.h"
#include "engine/versions/common/progress.h"
#include <optional>

namespace isaac::engine::native_session {
// Private native bindings. Public session callbacks retain no game addresses.
// Start entries consume a 0x5c-byte Seeds value and pop 0x68 stack bytes. Repentance
// ignores ECX at these entries; Repentance+ receives the object in ECX.
struct Entries {
    std::uint32_t deleteSave, saveRerun, executeMenu, serializeProgress;
    std::uint32_t start, executeStart, update, consoleUpdate, consoleCommand, consolePrint,
        controls;
    void (*capture)(std::uintptr_t image);
    std::uint32_t clear, resetPause, stringAssign, stringDestroy;
    std::uint32_t parseSeed, constructSeeds, setSeed, startNew;
    // Original Repentance also erases this slot directly during a no-save exit.
    std::uint32_t deleteSlotFile = 0;
};
struct Manager {
    unsigned scene, saveSlot, progress, saveState, continueAvailable, continueRequested;
    unsigned deleteSaveRequested, cinematicActive, menuRequested, requestedMenu;
    std::optional<unsigned> soloDiskChecksum = std::nullopt;
};
struct Game {
    unsigned pauseMenu, console, stage, stageType, floorSeeds, stateFlags;
    unsigned fadeAction, fadeAlpha, restartHeldFrames;
};
// Register edition-specific native entries in the same transaction as the shared session hooks.
using SessionHooks = native_hooks::Group<16>;
using OwnsSteamLobby = bool (*)(std::uint64_t);
bool addVersionHooks(std::uintptr_t image, SessionHooks& hooks, OwnsSteamLobby ownsSteamLobby);
void dispatchSave(const session::Call& original);
void observeCompletion(unsigned event, unsigned character, unsigned rosterIndex) noexcept;
struct Bindings {
    std::uint32_t manager, game;
    std::uint32_t randomWords, randomCursor, seedRandom;
    Entries entry;
    Manager managerLayout;
    Game gameLayout;
    native_progress::Layout progress;
    unsigned progressReadOnly, consoleState;
    int gameScene, exitMenu, gameOverRestart, heldRestart;
    // Persistence uses each version's native file/cloud selection and ownership.
    void (*persistProgress)(std::uintptr_t image, std::uintptr_t progress);
    unsigned completionDefinitions = 0, playerRoster = 0, playerController = 0, difficulty = 0;
    unsigned progressTryUnlock = 0, progressIncreaseCounter = 0;
    void (*enableCrimeMode)(std::uintptr_t image, void* seeds) = nullptr;
    bool (*clearFileSelectSteamInvite)(std::uintptr_t image, std::uint64_t lobby) = nullptr;
};
extern const Bindings bindings;
} // namespace isaac::engine::native_session
