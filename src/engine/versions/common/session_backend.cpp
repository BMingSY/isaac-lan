#include "engine/session_backend.h"
#include "engine/floor_generation.h"
#include "engine/generated_challenge.h"
#include "engine/rooms.h"
#include "engine/versions/common/room_hooks.h"
#include "core/chat.h"
#include "engine/versions/common/session_bindings.h"
#include "engine/versions/common/completion_marks.h"
#include "engine/versions/common/player_seats.h"
#include "runtime/session.h"
#include <cstring>

namespace isaac::engine::session {
namespace {
const auto& binding = native_session::bindings;
namespace nativeString {
inline constexpr unsigned size = 0x10, capacity = 0x14;
inline constexpr unsigned inlineBytes = 0x10, inlineCapacity = 0xf;
} // namespace nativeString
std::uintptr_t image;
bool installed;
Callbacks callbacks;
template <class T> T& at(std::uintptr_t base, unsigned offset = 0) {
    return *reinterpret_cast<T*>(base + offset);
}
std::uintptr_t manager() {
    return at<std::uintptr_t>(image, binding.manager);
}
std::uintptr_t game() {
    return at<std::uintptr_t>(image, binding.game);
}
using Plain = void(__cdecl*)();
using Method = void(__attribute__((thiscall)) *)(void*);
Plain originalDelete, originalRerun, originalControls;
Method originalSlotDelete;
Method originalSerialize, originalExecuteStart, originalUpdate, originalConsoleUpdate, originalMenu;
struct Seeds {
    static constexpr unsigned wordCount = 23;
    std::array<std::uint32_t, wordCount> words;
};
static_assert(sizeof(Seeds) == 0x5c);
using Start = void(__attribute__((thiscall)) *)(void*, int, int, Seeds, unsigned);
Start originalStart;
using Console = void(__attribute__((thiscall)) *)(void*, const void*, bool, void*);
Console originalConsole;
using ConsolePrint = void(__attribute__((thiscall)) *)(void*, const void*, unsigned, unsigned);
ConsolePrint originalConsolePrint;
using Unlock = bool(__attribute__((thiscall)) *)(void*, unsigned);
Unlock originalUnlock;
const auto& characterAwards() {
    using Table =
        std::array<native_completion::CharacterAwards, native_completion::counters.size()>;
    return *reinterpret_cast<const Table*>(image + binding.completionDefinitions);
}
bool isolatingProgress() {
    return callbacks.isolatingProgress && callbacks.isolatingProgress();
}
bool __attribute__((fastcall)) unlockHook(void* object, void*, unsigned id) {
    if (!isolatingProgress() ||
        reinterpret_cast<std::uintptr_t>(object) != manager() + binding.managerLayout.progress ||
        id >= binding.progress.achievementCount || !completionAchievements()[id])
        return originalUnlock(object, id);
    // Gameplay may query the shared unlock immediately. Its native notification
    // and platform achievement belong to the personal commit after the run.
    auto address = reinterpret_cast<std::uintptr_t>(object);
    auto& unlocked = at<bool>(address, binding.progress.achievements + id);
    if (at<bool>(address, binding.progressReadOnly) || unlocked)
        return false;
    unlocked = true;
    return true;
}
void recordCompletion(unsigned event, unsigned character, unsigned rosterIndex) {
    namespace completion = native_completion;
    if (!isolatingProgress() || !image || !manager() || !game() || !callbacks.completionAward ||
        event >= completion::eventCount || character >= completion::counters.size() ||
        at<bool>(manager() + binding.managerLayout.progress, binding.progressReadOnly))
        return;
    // Use the same scoped native roster as the recorder. Its index is not a LAN
    // seat: rooms, twins, replacement bodies and the extra seats can reorder it.
    const auto roster = game() + binding.playerRoster;
    const auto begin = at<std::uintptr_t>(roster), end = at<std::uintptr_t>(roster, sizeof(begin));
    if (!begin || end < begin || rosterIndex >= (end - begin) / sizeof(std::uintptr_t))
        return;
    const auto actor = at<std::uintptr_t>(begin, rosterIndex * sizeof(std::uintptr_t));
    if (!actor)
        return;
    const int owner = player_seats::owner(actor, at<int>(actor, binding.playerController));
    const auto difficulty = at<unsigned>(game(), binding.difficulty);
    if (owner < 1 || owner > static_cast<int>(lan::maxPlayers) || difficulty > 3)
        return;
    const auto& award = characterAwards()[character][event];
    const bool hard = completionBits(difficulty) == completion::hardBits;
    callbacks.completionAward(owner - 1, award.counter,
                              event != completion::heartEvent || hard ? award.achievement : 0);
    if (hard && character == completion::lazarus && completion::earnsBethany(event))
        callbacks.completionAward(owner - 1, 0, completion::bethanyUnlock);
}
std::string* capturedOutput = nullptr;
std::string_view nativeText(const void* value) {
    const auto address = reinterpret_cast<std::uintptr_t>(value);
    const auto size = at<unsigned>(address, nativeString::size);
    const auto capacity = at<unsigned>(address, nativeString::capacity);
    const auto data = capacity <= nativeString::inlineCapacity ? static_cast<const char*>(value)
                                                               : at<const char*>(address);
    return {data, size};
}
void __attribute__((fastcall)) consolePrintHook(void* object, void*, const void* text,
                                                unsigned color, unsigned fade) {
    if (capturedOutput && capturedOutput->size() < chat::maxOutputBytes) {
        auto value = nativeText(text);
        capturedOutput->append(
            chat::boundedOutput(value, chat::maxOutputBytes - capturedOutput->size()));
    }
    originalConsolePrint(object, text, color, fade);
}

void __cdecl deleteHook() {
    if (callbacks.protectsSoloSave())
        suppressDelete();
    else
        originalDelete();
}
void __attribute__((fastcall)) deleteSlotHook(void* state, void*) {
    const auto owner = manager();
    if (owner &&
        reinterpret_cast<std::uintptr_t>(state) == owner + binding.managerLayout.saveState &&
        callbacks.protectsSoloSave()) {
        // Keep the native in-memory cleanup without removing the solo file.
        reinterpret_cast<Method>(image + binding.entry.clear)(state);
        return;
    }
    originalSlotDelete(state);
}
void __cdecl rerunHook() {
    callbacks.saveRerun(originalRerun);
}
void redirectRestart() {
    const auto gameOverRestart = binding.gameOverRestart, heldRestart = binding.heldRestart;
    if (!gameReady())
        return;
    const auto action = at<int>(game(), binding.gameLayout.fadeAction);
    if ((action == gameOverRestart || action == heldRestart) &&
        callbacks.restartRequest(action == heldRestart)) {
        // Consume the intent before Game::Update advances its fade into Exit.
        at<int>(game(), binding.gameLayout.fadeAction) = 0;
        at<float>(game(), binding.gameLayout.fadeAlpha) = 0;
        at<unsigned char>(game(), binding.gameLayout.restartHeldFrames) = 0;
    }
}
void __cdecl controlsHook() {
    callbacks.controls(originalControls);
    redirectRestart();
}
void __attribute__((fastcall)) serializeHook(void* object, void*) {
    auto original = [=] { originalSerialize(object); };
    if (reinterpret_cast<std::uintptr_t>(object) == manager() + binding.managerLayout.progress)
        callbacks.serializeProgress(original);
    else
        original();
}
void __attribute__((fastcall)) executeStartHook(void* object, void*) {
    callbacks.executeStart([=] { originalExecuteStart(object); });
}
void __attribute__((fastcall)) updateHook(void* object, void*) {
    callbacks.update([=] { originalUpdate(object); });
}
void __attribute__((fastcall)) consoleUpdateHook(void* object, void*) {
    callbacks.consoleUpdate([=] { originalConsoleUpdate(object); });
}
void __attribute__((fastcall)) menuHook(void* object, void*) {
    callbacks.executeMenu([=] { originalMenu(object); });
}
void __attribute__((fastcall)) startHook(void* object, void*, int type, int challenge, Seeds seeds,
                                         unsigned difficulty) {
    // Native code consumes the by-value Seeds once; this forwarding POD has no destructor.
    callbacks.start([=] { originalStart(object, type, challenge, seeds, difficulty); });
}
void __attribute__((fastcall)) consoleHook(void* object, void*, const void* text, bool silent,
                                           void* player) {
    const auto address = reinterpret_cast<std::uintptr_t>(text);
    const auto size = at<unsigned>(address, nativeString::size),
               capacity = at<unsigned>(address, nativeString::capacity);
    const auto data = capacity <= nativeString::inlineCapacity ? static_cast<const char*>(text)
                                                               : at<const char*>(address);
    callbacks.consoleCommand({data, size}, [=] { originalConsole(object, text, silent, player); });
}
bool installHooks(std::uintptr_t base, const Callbacks& handlers) {
    native_session::SessionHooks hooks;
    return installFloorGeneration(base, handlers.largeFloor) &&
           installGeneratedChallenge(base, handlers.deleteThis, handlers.rewardChallenge) &&
           hooks.add(base + binding.entry.deleteSave, deleteHook, originalDelete) &&
           (!binding.entry.deleteSlotFile ||
            hooks.add(base + binding.entry.deleteSlotFile, deleteSlotHook, originalSlotDelete)) &&
           hooks.add(base + binding.entry.saveRerun, rerunHook, originalRerun) &&
           hooks.add(base + binding.entry.executeMenu, menuHook, originalMenu) &&
           hooks.add(base + binding.entry.serializeProgress, serializeHook, originalSerialize) &&
           hooks.add(base + binding.progressTryUnlock, unlockHook, originalUnlock) &&
           native_session::addVersionHooks(base, hooks, handlers.ownsSteamLobby) &&
           hooks.add(base + binding.entry.start, startHook, originalStart) &&
           hooks.add(base + binding.entry.executeStart, executeStartHook, originalExecuteStart) &&
           hooks.add(base + binding.entry.update, updateHook, originalUpdate) &&
           hooks.add(base + binding.entry.consoleUpdate, consoleUpdateHook,
                     originalConsoleUpdate) &&
           hooks.add(base + binding.entry.consoleCommand, consoleHook, originalConsole) &&
           hooks.add(base + binding.entry.consolePrint, consolePrintHook, originalConsolePrint) &&
           hooks.add(base + binding.entry.controls, controlsHook, originalControls) &&
           hooks.enable();
}
} // namespace
bool install(std::uintptr_t base, const Callbacks& handlers) {
    if (!base || installed)
        return false;
    image = base;
    callbacks = handlers;
    if (!installHooks(base, handlers)) {
        callbacks = {};
        image = 0;
        return false;
    }
    installed = true;
    return true;
}
void withSimulationRandom(std::uint32_t seed, const Call& step) {
    // Native MT19937 storage is separate from the floor, item and NPC RNGs.
    // Never retain a borrowed state or replace the game's Random() implementation.
    struct Restore {
        std::array<std::uint32_t, 624> words;
        std::uint32_t cursor = at<std::uint32_t>(image, binding.randomCursor);
        Restore() {
            std::memcpy(words.data(), reinterpret_cast<const void*>(image + binding.randomWords),
                        sizeof(words));
        }
        ~Restore() {
            std::memcpy(reinterpret_cast<void*>(image + binding.randomWords), words.data(),
                        sizeof(words));
            at<std::uint32_t>(image, binding.randomCursor) = cursor;
        }
    } restore;
    using Seed = void(__attribute__((fastcall))*)(std::uint32_t);
    reinterpret_cast<Seed>(image + binding.seedRandom)(seed);
    step();
}
bool managerReady() {
    return image && manager();
}
bool clearFileSelectSteamInvite(std::uint64_t lobby) {
    return lobby && installed && binding.clearFileSelectSteamInvite &&
           binding.clearFileSelectSteamInvite(image, lobby);
}
bool gameReady() {
    return image && game();
}
std::optional<std::uint32_t> soloDiskChecksum() {
    const auto field = binding.managerLayout.soloDiskChecksum;
    if (!field)
        return std::nullopt;
    return at<std::uint32_t>(manager(), *field);
}
void restoreSoloDiskChecksum(std::optional<std::uint32_t> value) {
    const auto field = binding.managerLayout.soloDiskChecksum;
    if (field && value)
        at<std::uint32_t>(manager(), *field) = *value;
}
bool continueAvailable() {
    return at<bool>(manager(), binding.managerLayout.continueAvailable);
}
void continueAvailable(bool value) {
    at<bool>(manager(), binding.managerLayout.continueAvailable) = value;
}
unsigned saveSlot() {
    return at<unsigned>(manager(), binding.managerLayout.saveSlot);
}
void captureSave() {
    binding.entry.capture(image);
}
void suppressDelete() {
    at<bool>(manager(), binding.managerLayout.deleteSaveRequested) = false;
}
void clearSave() {
    reinterpret_cast<Method>(image + binding.entry.clear)(
        reinterpret_cast<void*>(manager() + binding.managerLayout.saveState));
}
lan::Progress readProgress() {
    return native_progress::read(manager() + binding.managerLayout.progress, binding.progress);
}
void writeProgress(const lan::Progress& value) {
    native_progress::write(manager() + binding.managerLayout.progress, binding.progress, value);
}
std::span<const bool> progressBitCounters() {
    return native_completion::bitCounters;
}
unsigned completionBits(unsigned difficulty) {
    return difficulty == 1 || difficulty == 3 ? native_completion::hardBits
                                              : native_completion::normalBits;
}
std::span<const bool> completionAchievements() {
    static const auto scoped = [] {
        using namespace native_completion;
        std::array<bool, lan::Progress{}.achievements.size()> result{};
        for (const auto& character : characterAwards())
            for (unsigned event = 0; event < character.size(); ++event) {
                const unsigned id = character[event].achievement;
                // Opening the closet is independent of character completion.
                if (event != taintedCloset && id && id < result.size())
                    result[id] = true;
            }
        for (auto id : {bethanyUnlock, megaBlast, somethingWicked, somethingWickedPlus, megaMush,
                        deathCertificate})
            result[id] = true;
        return result;
    }();
    return scoped;
}
void commitProgress(const lan::Progress& previous, const lan::Progress& value) {
    struct Writable {
        bool& flag;
        bool previous;
        explicit Writable(bool& flag) : flag(flag), previous(flag) {
            flag = false;
        }
        ~Writable() {
            flag = previous;
        }
    } writable(at<bool>(manager() + binding.managerLayout.progress, binding.progressReadOnly));
    auto personal = value;
    personal.achievements = previous.achievements;
    writeProgress(personal);
    auto progress = reinterpret_cast<void*>(manager() + binding.managerLayout.progress);
    using Unlock = bool(__attribute__((thiscall))*)(void*, unsigned);
    for (unsigned id = 1; id < value.achievements.size(); ++id)
        if (value.achievements[id] && !previous.achievements[id])
            reinterpret_cast<Unlock>(image + binding.progressTryUnlock)(progress, id);
    using Increase = void(__attribute__((thiscall))*)(void*, unsigned, int);
    reinterpret_cast<Increase>(image + binding.progressIncreaseCounter)(progress, 0, 0);
}
void persistProgress() {
    binding.persistProgress(image, manager() + binding.managerLayout.progress);
}
ProgressReadOnlyScope::ProgressReadOnlyScope()
    : previous(at<bool>(manager() + binding.managerLayout.progress, binding.progressReadOnly)) {
    at<bool>(manager() + binding.managerLayout.progress, binding.progressReadOnly) = true;
}
ProgressReadOnlyScope::~ProgressReadOnlyScope() {
    at<bool>(manager() + binding.managerLayout.progress, binding.progressReadOnly) = previous;
}
int pause() {
    return gameReady() ? at<int>(game(), binding.gameLayout.pauseMenu) : 0;
}
int scene() {
    return managerReady() ? at<int>(manager(), binding.managerLayout.scene) : -1;
}
bool cinematicFinished() {
    return !at<bool>(manager(), binding.managerLayout.cinematicActive) &&
           scene() == binding.gameScene;
}
bool exitRequested() {
    return at<bool>(manager(), binding.managerLayout.menuRequested) &&
           at<int>(manager(), binding.managerLayout.requestedMenu) == binding.exitMenu;
}
void cancelExit() {
    at<bool>(manager(), binding.managerLayout.menuRequested) = false;
}
void resetPause() {
    reinterpret_cast<Method>(image + binding.entry.resetPause)(
        reinterpret_cast<void*>(game() + binding.gameLayout.pauseMenu));
}
void pollConsole() {
    if (gameReady() && originalConsoleUpdate)
        originalConsoleUpdate(reinterpret_cast<void*>(game() + binding.gameLayout.console));
}
void hideConsole() {
    if (gameReady())
        at<int>(game() + binding.gameLayout.console, binding.consoleState) = 0;
}
std::string executeConsole(std::string_view command) {
    // MSVC owns this string's storage. Allocate and release through the same
    // native helpers used by the existing menu editor, never the MinGW heap.
    struct NativeString {
        std::array<unsigned char, nativeString::size + 2 * sizeof(unsigned)> bytes{};
        ~NativeString() {
            reinterpret_cast<Method>(image + binding.entry.stringDestroy)(this);
        }
    } text;
    at<unsigned>(reinterpret_cast<std::uintptr_t>(&text), nativeString::capacity) =
        nativeString::inlineCapacity;
    using Assign = void*(__attribute__((thiscall))*)(void*, const char*, std::size_t);
    reinterpret_cast<Assign>(image + binding.entry.stringAssign)(&text, command.data(),
                                                                 command.size());
    std::string output;
    struct Capture {
        std::string* previous = capturedOutput;
        explicit Capture(std::string& output) {
            capturedOutput = &output;
        }
        ~Capture() {
            capturedOutput = previous;
        }
    } capture(output);
    originalConsole(reinterpret_cast<void*>(game() + binding.gameLayout.console), &text, false,
                    reinterpret_cast<void*>(rooms::presentationPlayer()));
    return output;
}
void controls() {
    originalControls();
    redirectRestart();
}
std::uint32_t parseSeed(std::string_view text) {
    constexpr unsigned seedGroupLength = 4;
    struct SmallString {
        char text[nativeString::inlineBytes]{};
        unsigned size = seedGroupLength * 2 + 1, capacity = nativeString::inlineCapacity;
    } value;
    if (text.size() != seedGroupLength * 2)
        return 0;
    std::memcpy(value.text, text.data(), seedGroupLength);
    value.text[seedGroupLength] = ' ';
    std::memcpy(value.text + seedGroupLength + 1, text.data() + seedGroupLength, seedGroupLength);
    using Parse = std::uint32_t(__cdecl*)(const SmallString*);
    return reinterpret_cast<Parse>(image + binding.entry.parseSeed)(&value);
}
bool supportsSeedEffect(compat::ids::SeedEffect effect) {
    using enum compat::ids::SeedEffect;
    return effect == normal ||
           (binding.entry.addSeedEffect && (effect == crime || effect == christmas));
}
bool start(std::uint32_t seed, int character, unsigned difficulty, compat::ids::SeedEffect effect) {
    if (!supportsSeedEffect(effect))
        return false;
    Seeds seeds{};
    using Set = void(__attribute__((thiscall))*)(void*, std::uint32_t);
    reinterpret_cast<Method>(image + binding.entry.constructSeeds)(&seeds);
    reinterpret_cast<Set>(image + binding.entry.setSeed)(&seeds, seed);
    if (effect != compat::ids::SeedEffect::normal) {
        using AddSeedEffect = void(__attribute__((thiscall))*)(void*, int);
        reinterpret_cast<AddSeedEffect>(image + binding.entry.addSeedEffect)(
            &seeds, static_cast<int>(effect));
    }
    reinterpret_cast<Start>(image + binding.entry.startNew)(reinterpret_cast<void*>(manager()),
                                                            character, 0, seeds, difficulty);
    return true;
}
void requestContinue() {
    at<bool>(manager(), binding.managerLayout.continueRequested) = true;
}
lan::Stage stage() {
    lan::Stage value;
    value.level = at<int>(game(), binding.gameLayout.stage);
    value.type = at<int>(game(), binding.gameLayout.stageType);
    std::memcpy(value.seeds.data(), reinterpret_cast<void*>(game() + binding.gameLayout.floorSeeds),
                sizeof(value.seeds));
    std::memcpy(value.stateFlags.data(),
                reinterpret_cast<void*>(game() + binding.gameLayout.stateFlags),
                sizeof(value.stateFlags));
    return value;
}
void applyStage(const lan::Stage& value) {
    std::memcpy(reinterpret_cast<void*>(game() + binding.gameLayout.floorSeeds), value.seeds.data(),
                sizeof(value.seeds));
    std::memcpy(reinterpret_cast<void*>(game() + binding.gameLayout.stateFlags),
                value.stateFlags.data(), sizeof(value.stateFlags));
}
} // namespace isaac::engine::session

namespace isaac::engine::native_session {
void dispatchSave(const session::Call& original) {
    session::callbacks.save(original);
}
void observeCompletion(unsigned event, unsigned character, unsigned rosterIndex) noexcept {
    try {
        session::recordCompletion(event, character, rosterIndex);
    } catch (const std::exception& error) {
        runtime::abort(error.what());
    } catch (...) {
        runtime::abort("Native completion observer failed");
    }
}
} // namespace isaac::engine::native_session
