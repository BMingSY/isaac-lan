#include "engine/versions/repentance_plus/entrypoints.h"
#include "engine/versions/repentance_plus/layout.h"
#include "engine/versions/repentance_plus/save_capture.h"
#include "engine/versions/repentance_plus/menu_state.h"
#include "engine/versions/common/session_bindings.h"
#include "engine/versions/common/branch_frame.h"
#include <cstring>

namespace isaac::engine::native_session {
namespace {
namespace backend = repentance_plus;
namespace layout = backend::layout;
void enableCrimeMode(std::uintptr_t image, void* seeds) {
    constexpr int crimeModeEffect = 80; // V1CE BSMT in the native seed menu.
    using AddSeedEffect = void(__attribute__((thiscall))*)(void*, int);
    reinterpret_cast<AddSeedEffect>(image + backend::entry::addSeedEffect)(seeds, crimeModeEffect);
}
using Save = void(__stdcall*)(std::uint32_t);
Save originalSave;
void __stdcall saveHook(std::uint32_t reserved) {
    dispatchSave([=] { originalSave(reserved); });
}
void* originalRecordCompletion;
// The caller owns this reference and releases it after dispatch, even when the
// game could not resolve the Steam lobby to one of its own lobby objects.
struct LobbyReference {
    const void* vtable;
    const void* lobby;
    const void* owner;
};
static_assert(offsetof(LobbyReference, lobby) == 4 && sizeof(LobbyReference) == 12);
const void* steamLobbyVtable;
OwnsSteamLobby ownsSteamLobby;
std::uint64_t steamLobbyId(const LobbyReference* reference) {
    if (!reference || !reference->lobby ||
        *static_cast<const void* const*>(reference->lobby) != steamLobbyVtable)
        return 0;
    std::uint64_t id;
    std::memcpy(&id, static_cast<const std::byte*>(reference->lobby) + layout::steamLobby::id,
                sizeof(id));
    return id;
}
using LobbyInvite = void(__cdecl*)(const LobbyReference*, void*);
LobbyInvite originalLobbyInvite;
void __cdecl lobbyInvite(const LobbyReference* reference, void* context) {
    const auto id = steamLobbyId(reference);
    if (!id || !ownsSteamLobby || !ownsSteamLobby(id))
        originalLobbyInvite(reference, context);
}
bool clearFileSelectSteamInvite(std::uintptr_t image, std::uint64_t id) {
    auto menus = *reinterpret_cast<std::byte**>(image + backend::globals::menuManager);
    if (!menus)
        return false;
    auto fileSelect = menus + layout::menuManager::fileSelect;
    auto pending =
        reinterpret_cast<const LobbyReference*>(fileSelect + layout::fileSelect::pendingLobby);
    if (steamLobbyId(pending) != id)
        return false;
    // Let the widget release its owning reference before the player selects a save.
    using SetLobby = void(__attribute__((thiscall))*)(void*, LobbyReference);
    reinterpret_cast<SetLobby>(image + backend::entry::fileSelectSetLobby)(fileSelect, {});
    return true;
}
using MemberChange = void(__stdcall*)(const LobbyReference*, const std::uint64_t*, unsigned);
MemberChange originalMemberChange;
void __stdcall memberChange(const LobbyReference* reference, const std::uint64_t* member,
                            unsigned change) {
    if (reference && reference->lobby)
        originalMemberChange(reference, member, change);
}
void persistProgress(std::uintptr_t image, std::uintptr_t progress) {
    using Method = void(__attribute__((thiscall))*)(void*);
    auto* object = reinterpret_cast<void*>(progress);
    reinterpret_cast<Method>(image + repentance_plus::entry::progressSaveCloud)(object);
    reinterpret_cast<Method>(image + repentance_plus::entry::progressSaveFile)(object);
}
} // namespace
extern "C" {
__attribute__((used, force_align_arg_pointer)) void __cdecl isaac_lan_plus_completion_prepare(
    std::uintptr_t* registers) noexcept {
    using namespace native_branch;
    registers[continuation] = reinterpret_cast<std::uintptr_t>(originalRecordCompletion);
    auto* frame = reinterpret_cast<const unsigned*>(registers[ebp]);
    observeCompletion(frame[layout::completionFrame::event], registers[edi], registers[ebx]);
}
__attribute__((naked)) void isaac_lan_plus_completion() {
    __asm__ __volatile__(ISAAC_LAN_NATIVE_BRANCH_SAVE
                         "pushl %eax\n\tcall _isaac_lan_plus_completion_prepare\n\taddl $4, "
                         "%esp\n\t" ISAAC_LAN_NATIVE_BRANCH_RESTORE);
}
}
bool addVersionHooks(std::uintptr_t image, SessionHooks& hooks, OwnsSteamLobby owns) {
    steamLobbyVtable = reinterpret_cast<const void*>(image + backend::globals::steamLobbyVtable);
    ownsSteamLobby = owns;
    return hooks.add(image + backend::entry::managerSave, saveHook, originalSave) &&
           hooks.add(image + backend::entry::recordCompletionBoundary, isaac_lan_plus_completion,
                     originalRecordCompletion) &&
           hooks.add(image + backend::entry::officialLobbyMemberChange, memberChange,
                     originalMemberChange) &&
           hooks.add(image + backend::entry::officialLobbyInvite, lobbyInvite, originalLobbyInvite);
}
constinit const Bindings bindings{
    .manager = backend::globals::manager,
    .game = backend::globals::game,
    .randomWords = backend::globals::randomWords,
    .randomCursor = backend::globals::randomCursor,
    .seedRandom = backend::entry::seedRandom,
    .entry =
        {
            .deleteSave = backend::entry::managerDeleteSave,
            .saveRerun = backend::entry::managerSaveRerun,
            .executeMenu = backend::entry::managerExecuteMenu,
            .serializeProgress = backend::entry::progressSerialize,
            .start = backend::entry::gameStart,
            .executeStart = backend::entry::managerExecuteStart,
            .update = backend::entry::gameUpdate,
            .consoleUpdate = backend::entry::consoleUpdate,
            .consoleCommand = backend::entry::consoleRunCommand,
            .consolePrint = backend::entry::consolePrint,
            .controls = backend::entry::gameControls,
            .capture = backend::captureGameState,
            .clear = backend::entry::runtimeNetClear,
            .resetPause = backend::entry::runtimeNetExecuteStart,
            .stringAssign = backend::entry::frontendAssign,
            .stringDestroy = backend::entry::frontendMenuUpdate,
            .parseSeed = backend::entry::runtimeNetParseSeed,
            .constructSeeds = backend::entry::runtimeNetSeedConstructor,
            .setSeed = backend::entry::runtimeNetSetSeed,
            .startNew = backend::entry::runtimeNetStartGame,
        },
    .managerLayout =
        {
            .scene = layout::manager::scene,
            .saveSlot = layout::manager::saveSlot,
            .progress = layout::manager::progress,
            .saveState = layout::manager::saveState,
            .continueAvailable = layout::manager::continueAvailable,
            .continueRequested = layout::manager::continueRequested,
            .deleteSaveRequested = layout::manager::deleteSaveRequested,
            .cinematicActive = layout::manager::cinematicActive,
            .menuRequested = layout::manager::menuRequested,
            .requestedMenu = layout::manager::requestedMenu,
        },
    .gameLayout =
        {
            .pauseMenu = layout::game::pauseMenu,
            .console = layout::game::console,
            .stage = layout::game::stage,
            .stageType = layout::game::stageType,
            .floorSeeds = layout::game::floorSeeds,
            .stateFlags = layout::game::stateFlags,
            .fadeAction = layout::game::fadeAction,
            .fadeAlpha = layout::game::fadeAlpha,
            .restartHeldFrames = layout::game::restartHeldFrames,
        },
    .progress = layout::progress::fields,
    .progressReadOnly = layout::progress::readOnly,
    .consoleState = layout::console::state,
    .gameScene = backend::scene::game,
    .exitMenu = backend::menuRequest::exitGame,
    .gameOverRestart = backend::fadeAction::gameOverRestart,
    .heldRestart = backend::fadeAction::heldRestart,
    .persistProgress = persistProgress,
    .completionDefinitions = backend::globals::completionDefinitions,
    .playerRoster = layout::game::players,
    .playerController = layout::player::controller,
    .difficulty = layout::game::difficulty,
    .progressTryUnlock = backend::entry::progressTryUnlock,
    .progressIncreaseCounter = backend::entry::progressIncreaseCounter,
    .enableCrimeMode = enableCrimeMode,
    .clearFileSelectSteamInvite = clearFileSelectSteamInvite,
};
} // namespace isaac::engine::native_session
