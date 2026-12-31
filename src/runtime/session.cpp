#include "engine/item_effects.h"
#include "engine/lua_api.h"
#include "runtime/session.h"
#include "runtime/session_state.h"
#include "runtime/session_store.h"
#include "runtime/local_player_id.h"
#include "runtime/input_schedule.h"
#include "core/automation_input.h"
#include "net/lockstep.h"
#include "compat/challenges/external.h"
#include "compat/challenges/aim_rotation.h"
#include "engine/characters.h"
#include "engine/item_presentation.h"
#include "engine/presentation.h"
#include "engine/frontend.h"
#include "net/session.h"
#include "net/steam_rooms.h"
#include "engine/rooms.h"
#include "engine/rewind.h"
#include "engine/input.h"
#include "core/console_command.h"
#include "core/menu_input.h"
#include "core/chat.h"
#include "engine/save.h"
#include "runtime/session_archive.h"
#include "runtime/pending_archive.h"
#include "runtime/progression.h"
#include "core/room_options.h"
#include "diagnostics/runtime_log.h"
#include "diagnostics/performance.h"
#include "core/input_latency.h"
#include "engine/session_backend.h"
#include <cstring>
#include <filesystem>
#include <chrono>
#include <optional>
#include <random>

namespace backend = isaac::engine::session;

namespace isaac::runtime {
namespace {
constexpr int registry = -1001000;
using LuaFunction = int(__cdecl*)(lua_State*);
isaac::lua::API lua{};
lan::steam::Rooms steamRooms;
std::string steamMods, steamRegistrations;
SyncMode hostMode = SyncMode::state;
std::unique_ptr<lan::Session> session;
compat::challenges::ExternalCatalog challengeCatalog;
std::uint64_t lobbyRoomOptions = 0;
std::vector<std::unique_ptr<lan::Session>> retiring;
std::uintptr_t executableImage = 0;
void (*logger)(const std::string&) = nullptr;
bool authorizedExit = false;
RestartState restartState;
constexpr auto restartHoldDuration = std::chrono::milliseconds(550);

LaunchState launch;
SessionView view;
core::InputLatency inputLatency;
SavedRun saves;
constexpr char saveFailureMessage[] = "联机存档保存失败";
std::string sessionFingerprint;
isaac::lua::Version luaVersion;
bool requestRestart(bool held) {
    if (!view.gated || !session || session->phase() != lan::Phase::running)
        return false;
    if (!restartState.exiting && !view.playingCinematic && (!held || !restartState.heldVoted)) {
        if (!restartState.requested && logger)
            logger(held ? "network_restart=HOLD_VOTE" : "network_restart=RESULT_VOTE");
        restartState.requested = true;
        if (held)
            restartState.heldVoted = true;
    }
    return true;
}
void pollRestart() {
    if (!session || session->phase() != lan::Phase::running)
        return;
    if (view.gated && session->takeRestart()) {
        restartState.exiting = authorizedExit = true;
        restartState.requested = false;
        view.pendingHalf = false;
        rooms::requestExit(false);
        if (logger)
            logger("network_restart=EXIT_OLD_RUN");
    }
    if (!view.gated || restartState.exiting)
        return;
    const bool held = !frontend::capturesInput() && !view.playingCinematic && input::restartHeld();
    if (!held) {
        restartState.heldAt.reset();
        restartState.heldVoted = false;
    } else if (!restartState.heldAt) {
        restartState.heldAt = std::chrono::steady_clock::now();
    } else if (std::chrono::steady_clock::now() - *restartState.heldAt >= restartHoldDuration)
        requestRestart(true);
}
bool retryArchive();
lan::RunRules rulesFor(const compat::challenges::Definition* definition) {
    return definition
               ? lan::RunRules{definition->contract ? static_cast<std::uint16_t>(externalRuleBase)
                                                    : definition->id,
                               definition->version,
                               definition->character,
                               definition->difficulty,
                               definition->transient,
                               definition->friendlyFire ? roomOptions::friendlyFire : 0,
                               definition->contract}
               : lan::RunRules{};
}
SyncMode sessionMode() {
    if (!session)
        return hostMode;
    return session->lockstep() ? SyncMode::lockstep : SyncMode::state;
}
bool availableOnBackend(const compat::challenges::Definition& definition) {
    return backend::supportsSeedEffect(definition.seedEffect);
}
bool supportedChallenge(const compat::challenges::Definition& definition) {
    return availableOnBackend(definition) && supports(definition.syncModes, sessionMode());
}
bool challengePartyReady(const lan::RunRules& rules, unsigned connected) {
    const auto* def = challengeCatalog.lookup(rules);
    return !def || def->acceptsParty(std::popcount(connected));
}
bool validRules(const lan::RunRules& rules) {
    const auto* definition = challengeCatalog.lookup(rules);
    auto expected = rulesFor(definition);
    const auto requiredOptions = expected.options;
    if (!definition || !definition->roomOptionsLocked)
        expected.options = rules.options;
    return roomOptions::valid(rules.options) &&
           (!rules.id || (definition && supportedChallenge(*definition))) && rules == expected &&
           (rules.options & requiredOptions) == requiredOptions;
}
bool remoteShooting() {
    const auto* definition = session ? challengeCatalog.lookup(session->settings().rules) : nullptr;
    return challengeActive() && definition && definition->nextPlayerShooting;
}
bool largeFloor() {
    const auto* definition = session ? challengeCatalog.lookup(session->settings().rules) : nullptr;
    return challengeActive() && definition && definition->largeFloor;
}
unsigned rewardChallenge() {
    const auto* definition =
        challengeActive() ? challengeCatalog.lookup(session->settings().rules) : nullptr;
    if (!definition || !definition->rewardChallenge || !backend::gameReady())
        return 0;
    return definition->nativeRewardChallenge(backend::stage().level);
}
bool deleteThis() {
    const auto* definition =
        challengeActive() ? challengeCatalog.lookup(session->settings().rules) : nullptr;
    return definition && definition->deleteThis;
}
bool beginNetworkRun() {
    if (saves.networkRun)
        return true;
    if (!retryArchive())
        return false;
    saves.soloContinueAvailable = backend::continueAvailable();
    const auto diskChecksum = backend::soloDiskChecksum();
    saves.soloState =
        saves.soloContinueAvailable ? save::encode(executableImage) : std::vector<std::uint8_t>{};
    if (saves.soloContinueAvailable && saves.soloState.empty()) {
        if (logger)
            logger("solo_backup=FAILED");
        return false;
    }
    saves.soloDiskChecksum = diskChecksum;
    saves.networkRun = true;
    rooms::setConnected(lan::allPlayersMask);
    return true;
}
void saveGame(const backend::Call& original) {
    if (!saves.networkRun) {
        original();
        return;
    }
    // Capture also runs native player departure cleanup. The caller restores
    // room effects afterward, including Wooden Cross's remaining shields.
    // Preserve that pair on autosave as well as exit, while keeping the capture
    // in memory: only our separate session archive may be written for this run.
    backend::captureSave();
}
bool protectsSoloSave() {
    return saves.networkRun;
}
void saveRerun(const backend::Call& original) {
    if (!saves.networkRun)
        original();
}
std::filesystem::path archivePath() {
    wchar_t executable[32768]{};
    GetModuleFileNameW(nullptr, executable, std::size(executable));
    const auto slot = backend::saveSlot();
    return std::filesystem::path(executable).parent_path() / L"isaac-lan" /
           (L"session-" + std::to_wstring(slot) + L".bin");
}
void writeArchive(const std::filesystem::path& path, const std::vector<std::uint8_t>& value) {
    const auto bytes = SessionStore(path).writeBytes(value);
    if (logger)
        logger("session_save=COMPLETE bytes=" + std::to_string(bytes));
}
bool retryArchive() {
    if (!saves.pendingArchive.pending())
        return true;
    const bool ok = saves.pendingArchive.retry(writeArchive);
    saves.saveError = ok ? "" : saveFailureMessage;
    if (!ok && logger)
        logger("session_save=FAILED " + saves.pendingArchive.error());
    return ok;
}
int retrySavedArchive(lua_State* L) {
    lua.pushBoolean(L, retryArchive());
    return 1;
}
std::optional<lan::Archive> readArchive() {
    try {
        return SessionStore(archivePath()).read();
    } catch (const std::exception& error) {
        if (logger)
            logger("session_read=FAILED " + std::string(error.what()));
        return {};
    }
}
lan::Progress readProgress() {
    auto progress = backend::readProgress();
    progress.earned = saves.earnedProgress;
    return progress;
}
lan::LobbyAccess personalAccess() {
    // Embedded modules load during Lua initialization, before the native save
    // manager exists. Access is unavailable until that initialization finishes.
    if (!backend::managerReady())
        return {};
    // During a shared run native progress contains the host's values. Access
    // always comes from this player's save, captured before that substitution.
    const auto progress = saves.localProgress ? *saves.localProgress : readProgress();
    lan::LobbyAccess access;
    for (const auto& entry : characters::catalogue(executableImage, progress).entries) {
        if (entry.selectable)
            access.characters.push_back(entry.type);
        if (entry.unlocked)
            access.unlockedCharacters.push_back(entry.type);
    }
    std::sort(access.characters.begin(), access.characters.end());
    std::sort(access.unlockedCharacters.begin(), access.unlockedCharacters.end());
    challengeCatalog.each([&](const auto& definition) {
        // The guest declares capabilities before learning the host's mode.
        if (availableOnBackend(definition) &&
            compat::challenges::available(definition, progress.achievements))
            access.rules.push_back({rulesFor(&definition).id, definition.version,
                                    definition.contract, definition.syncModes});
    });
    std::sort(access.rules.begin(), access.rules.end());
    return access;
}
void writeProgress(const lan::Progress& value) {
    backend::writeProgress(value);
    saves.earnedProgress = value.earned;
}
void beginProgress() {
    const auto& settings = session->settings();
    if (!settings.progress || saves.localProgress)
        return;
    saves.localProgress = readProgress();
    saves.commonProgress = settings.progress;
    saves.personalCompletion = {1u << session->slot(), backend::completionBits(settings.difficulty),
                                backend::progressBitCounters(), backend::completionAchievements()};
    writeProgress(*saves.commonProgress);
}
void completionAward(unsigned slot, unsigned counter, unsigned achievement) {
    if (!saves.localProgress || !view.gated || !session || !session->isHost() ||
        slot >= session->players() || !(session->connectedMask() & (1u << slot)))
        return;
    const auto owner = static_cast<std::uint8_t>(1u << slot);
    if (counter && counter < saves.earnedProgress.counters.size() &&
        backend::progressBitCounters()[counter])
        saves.earnedProgress.counters[counter] |= owner;
    if (achievement && achievement < saves.earnedProgress.achievements.size())
        saves.earnedProgress.achievements[achievement] |= owner;
}
void restoreProgress() {
    if (!saves.localProgress || !saves.commonProgress)
        return;
    const auto current = readProgress();
    // Keep each user's previous progress. Only changes earned during this
    // shared run are merged back; the host's old achievements are not granted.
    const auto local = *saves.localProgress;
    const auto merged =
        lan::mergeProgress(local, *saves.commonProgress, current, saves.personalCompletion);
    saves.earnedProgress = {};
    saves.personalCompletion = {};
    saves.localProgress.reset();
    saves.commonProgress.reset();
    // Native unlocks may save progress synchronously. They now own personal
    // values and must not pass through the shared-run merger a second time.
    backend::commitProgress(local, merged);
}
void serializeProgress(const backend::Call& original) {
    if (!saves.localProgress || !saves.commonProgress) {
        original();
        return;
    }
    const auto current = readProgress();
    // Serialization temporarily borrows personal values without replacing the
    // run's award ledger or triggering native unlock notifications.
    backend::writeProgress(lan::mergeProgress(*saves.localProgress, *saves.commonProgress, current,
                                              saves.personalCompletion));
    original();
    backend::writeProgress(current);
    if (logger)
        logger("progress_save=ISOLATED");
}
lua_State* state = nullptr;
int captureRef = -2, applyRef = -2, captureStateRef = -2, restoreStateRef = -2, presentRef = -2,
    stageRef = -2, motionRef = -2;
lan::InputFrame localInput;
std::optional<lan::InputRoom> lastInputRoom;
std::uint32_t nextInputTick = 0;
using InputClock = std::chrono::steady_clock;
InputSchedule inputSchedule;
unsigned inputHz = 60;
LanRejoin lanRejoin;
// Survives the native exit tail and failed attempts, until a live view is applied
// or the player explicitly leaves. Never restart a failed restore in a loop.
bool guestRecovery = false;
frontend::LobbyMenu lobbyMenu() {
    return (session && session->route()) || steamRooms.active() || steamRooms.canRejoin()
               ? frontend::LobbyMenu::steam
               : frontend::LobbyMenu::lan;
}
bool sessionCommand(lan::Command command) {
    if (!session || !session->command(command))
        return false;
    if (command == lan::Command::leave && view.gated && !guestRecovery)
        steamRooms.disconnectGuest();
    return true;
}
std::uint32_t nextTick = 0, currentTick = 0;
bool applyingFrameAction = false;
std::array<InputConsumption, lan::maxPlayers> consumedInputs{};
struct StateCost {
    unsigned samples = 0;
    double total = 0, maximum = 0;
    void sample(InputClock::time_point start, const char* operation) {
        if (!logging::enabled(logging::Level::debug) && !diagnostics::enabled())
            return;
        const double ms =
            std::chrono::duration<double, std::milli>(InputClock::now() - start).count();
        diagnostics::sample(operation, ms);
        ++samples;
        total += ms;
        maximum = std::max(maximum, ms);
        if (samples == 300) {
            if (logger && logging::enabled(logging::Level::debug))
                logger(std::string("state_cost operation=") + operation + " mean_ms=" +
                       std::to_string(total / samples) + " max_ms=" + std::to_string(maximum));
            samples = 0;
            total = maximum = 0;
        }
    }
} captureCost, applyCost;
void (*runHalf)() = nullptr;
void (*restorePositions)() = nullptr;
void consoleCommand(std::string_view command, const backend::Call& original) {
    if (const auto args = input::consoleArguments(command, "rewind");
        args && view.gated && session && session->phase() == lan::Phase::running) {
        // Native console rewind restores its process-wide room buffer. LAN
        // suppresses that buffer in favor of controller checkpoints, so the
        // native command would end the session and restart with an empty seed.
        const bool queued = session->isHost() && !lockstep() && rooms::stateReady() &&
                            args->find_first_not_of(" \t\r\n") == std::string_view::npos &&
                            rewind::request(0);
        if (logger)
            logger(queued ? "console_rewind=QUEUED" : "console_rewind=IGNORED unavailable");
        return;
    }
    original();
}
void consoleUpdate(const backend::Call& original) {
    // LAN services this local interface once per render, independently of the
    // host's 30 Hz simulation and the guest's snapshot presentation.
    if (!view.gated || !session || session->phase() != lan::Phase::running)
        original();
}
void controls(const backend::Call& original) {
    if (!view.gated || view.playingEnding || view.playingCinematic) {
        original();
        return;
    }
    if (!session || session->phase() != lan::Phase::running || backend::pause() == 0)
        return;
    // Losing focus can open a native menu on a guest without pausing the
    // authority. Clear that local overlay even before another snapshot arrives.
    if (!session->isHost() && view.authoritative && !view.authoritative->paused) {
        rooms::withView([&] { pause_menu::synchronize(executableImage, false); }, true);
        return;
    }
    input::PauseScope inputScope(session->slot());
    rooms::withView([&] { pause_menu::controls(executableImage); }, true);
    const auto request = inputScope.intent();
    if (request == pause_menu::Intent::resume && session->slot() == input::menuOwner())
        session->command(lan::Command::resume);
    else if (request == pause_menu::Intent::exit)
        sessionCommand(session->isHost() ? lan::Command::saveExit : lan::Command::leave);
}
void fail(const std::string& error);
lan::Archive captureCheckpoint();
void executeStart(const backend::Call& original) {
    const bool resume = launch.resume && session && session->phase() == lan::Phase::running;
    if (resume) {
        rooms::beforeStart();
        input::beginLaunch();
        // Hotplug IDs can change after returning to the menu. Native Continue
        // drops players whose saved controller is absent, before Lua can bind
        // them. Restore LAN device IDs before that roster is reconstructed.
        input::prepareControllers();
        beginProgress();
    }
    // Continue reconstructs active enemies before the first network input.
    // Keep its native random draws independent of menu time on each peer.
    if (resume && session->lockstep())
        backend::withSimulationRandom(backend::parseSeed(session->settings().seed), original);
    else
        original();
    // Manager invokes ExecuteStart every frame, even without a queued launch.
    // Reset only after an actual new/continued run, preserving later prompts.
    if ((launch.promptsPending || resume) && session && session->phase() == lan::Phase::running)
        input::resetMenuPrompts();
    launch.promptsPending = false;
    if (resume) {
        // Continue restores players before our controller assignment callback.
        // Clear the native reconnect/pause screen once every controller is
        // bound, just as the new-run path initializes PauseScreen.
        backend::resetPause();
        launch.resume = false;
    }
}
void startGame(const backend::Call& original) {
    rooms::beforeStart();
    const bool networkStart = session && session->phase() == lan::Phase::running;
    if (networkStart)
        input::beginLaunch();
    else
        input::reset();
    if (networkStart && !beginNetworkRun()) {
        session->abort("Cannot preserve the existing solo save");
        return;
    }
    if (networkStart)
        beginProgress();
    // The starting room can already contain active enemies. Their first
    // cooldowns must not inherit random draws from the local menu.
    const auto initialize = [&] { engine::items::startingRewards(original, networkStart); };
    if (networkStart && session->lockstep())
        backend::withSimulationRandom(backend::parseSeed(session->settings().seed), initialize);
    else
        initialize();
    if (networkStart)
        launch.promptsPending = true;
}

void fail(const std::string& error) {
    if (session)
        session->abort(error);
    else if (logger)
        logger("network_failure=" + error);
}
bool call(int reference, int arguments, int results, int stackBefore) {
    if (lua.pcall(state, arguments, results, 0, 0, nullptr) == 0)
        return true;
    const char* error = lua.toString(state, -1, nullptr);
    if (reference == restoreStateRef && view.repairing) {
        if (logger)
            logger(std::string("replica_recovery=FAILED ") +
                   (error ? error : "non-string Lua error"));
        fail("Room synchronization failed");
    } else
        fail(std::string("Game bridge callback failed: ") +
             (error ? error : "non-string Lua error"));
    lua.setTop(state, stackBefore);
    return false;
}
void integrationCallback(const char* name, std::optional<int> argument = std::nullopt,
                         std::string_view action = {}) {
    if (!state || !view.gated || !session)
        return;
    const int top = lua.getTop(state);
    if (lua.getGlobal(state, name) == 6) {
        if (argument)
            lua.pushInteger(state, *argument);
        if (!action.empty())
            lua.pushLString(state, action.data(), action.size());
        if (lua.pcall(state, argument.has_value() + !action.empty(), 0, 0, 0, nullptr) && logger) {
            const auto reason = lua.toString(state, -1, nullptr);
            logger(std::string("integration_error=") + name + " " +
                   (reason ? reason : "Lua error"));
        }
    }
    lua.setTop(state, top);
}
bool publishMotion(unsigned slot, std::uint8_t recipients) {
    const int top = lua.getTop(state);
    const auto began = InputClock::now();
    lua.rawGetI(state, registry, motionRef);
    lua.pushInteger(state, slot);
    lua.pushInteger(state, currentTick);
    if (!call(motionRef, 2, 1, top))
        return false;
    std::size_t size = 0;
    if (const auto bytes = lua.toString(state, -1, &size);
        bytes && size && size <= lan::maxWorldMotion) {
        lan::WorldMotion sample;
        sample.tick = currentTick;
        sample.inputSequence = consumedInputs[slot].sequence();
        sample.inputCadence = consumedInputs[slot].cadence();
        sample.connected = recipients;
        sample.bytes.assign(bytes, bytes + size);
        session->publishMotion(slot, std::move(sample));
    }
    lua.setTop(state, top);
    if (diagnostics::enabled())
        diagnostics::sample(
            "capture.motion",
            std::chrono::duration<double, std::milli>(InputClock::now() - began).count());
    return true;
}
void publishState() {
    if (!session || !session->isHost() || session->phase() != lan::Phase::running)
        return;
    // Readiness can arrive between a game update and its half update. Publish
    // only the roster already applied to this game state; a new guest gets its
    // first view after setConnected has restored the actor and room.
    // A stand-in keeps its actor connected. A newly ready peer may only
    // inherit a view after a frame from its own input stream has run.
    if (diagnostics::enabled())
        view.timing = SessionView::ViewTiming{currentTick, InputClock::now(), {}};
    const auto recipients = view.recipients(rooms::connected(), session->connectedMask());
    unsigned sampled = 0;
    for (unsigned slot = 1; slot < session->players(); ++slot) {
        if (!(recipients & (1u << slot)) || !session->captureRequested(slot))
            continue;
        sampled |= 1u << slot;
        const int top = lua.getTop(state);
        const auto began = InputClock::now();
        lua.rawGetI(state, registry, captureStateRef);
        lua.pushInteger(state, slot);
        lua.pushInteger(state, currentTick);
        const auto budget = session->captureBudget(slot);
        lua.pushInteger(state, budget.detailBytes);
        lua.pushBoolean(state, budget.compactVisuals);
        if (!call(captureStateRef, 4, 3, top))
            return;
        captureCost.sample(began, "capture");
        std::size_t size = 0;
        const auto bytes = lua.toString(state, -3, &size);
        std::size_t stableSize = 0;
        const auto stable = lua.toString(state, -2, &stableSize);
        std::size_t detailSize = 0;
        const auto detail = lua.toString(state, -1, &detailSize);
        if (!bytes || !size || size + stableSize + sizeof(std::uint32_t) > lan::maxWorldSize) {
            lua.setTop(state, top);
            fail("Invalid authoritative world state");
            return;
        }
        lan::WorldState packet;
        packet.tick = currentTick;
        packet.connected = recipients;
        packet.paused = backend::pause() != 0;
        packet.pauseOwner = input::menuOwner();
        packet.inputSequence = consumedInputs[slot].sequence();
        packet.inputCadence = consumedInputs[slot].cadence();
        packet.bytes.assign(bytes, bytes + size);
        if (stableSize)
            packet.stable.assign(stable, stable + stableSize);
        if (detail && detailSize <= lan::maxWorldDetail)
            packet.detail.assign(detail, detail + detailSize);
        session->publish(slot, std::move(packet));
        if (view.timing)
            view.timing->end = InputClock::now();
        lua.setTop(state, top);
    }
    // Capture regular views first. A throttled recipient in the same room
    // can reuse their immutable motion rows without draining its event queues.
    if (motionRef >= 0 && backend::pause() == 0)
        for (unsigned slot = 1; slot < session->players(); ++slot)
            if ((recipients & ~sampled & (1u << slot)) && session->motionRequested(slot) &&
                !publishMotion(slot, recipients))
                return;
    session->poll();
}
bool captureNextInput(bool simulationStep = false) {
    pollRestart();
    if (!view.gated || !session || restartState.exiting || view.playingEnding ||
        view.playingCinematic || session->phase() != lan::Phase::running)
        return false;
    // Host input belongs to each native simulation step. Guest input follows
    // the native input frames (normally 60 Hz), without a second wall-clock
    // timer that can miss a frame or delay a press/release by another 33 ms.
    const auto frame = input::physicalFrame();
    if (!session->inputDue() ||
        !inputSchedule.capture(session->isHost() || lockstep(), simulationStep, frame))
        return true;
    const int top = lua.getTop(state);
    nextInputTick = session->inputTick();
    lua.rawGetI(state, registry, captureRef);
    lua.pushInteger(state, nextInputTick);
    if (!call(captureRef, 1, 1, top))
        return false;
    std::size_t size = 0;
    const auto data = lua.toString(state, -1, &size);
    if (!data || size != lan::inputWireSize) {
        lua.setTop(state, top);
        fail("Invalid local controls");
        return false;
    }
    try {
        lan::Reader reader{std::span(reinterpret_cast<const std::uint8_t*>(data), size)};
        localInput = reader.input();
        reader.finish();
    } catch (const std::exception&) {
        lua.setTop(state, top);
        fail("Invalid local controls");
        return false;
    }
    lua.setTop(state, top);
    if (backend::pause() != 0)
        localInput = input::pausedInput(localInput);
    std::optional<lan::InputRoom> inputRoom;
    const auto locations = rooms::captureLocations();
    if (rooms::stateReady() && session->slot() < locations.size()) {
        const auto& position = locations[session->slot()];
        inputRoom = lan::InputRoom{view.floorEpoch, static_cast<std::int16_t>(position.index),
                                   static_cast<std::uint8_t>(position.dimension)};
        inputRoom->introSerial = presentation::playedIntro();
        inputRoom->introActive = presentation::introActive();
    }
    input::captureRoomInput(localInput, inputRoom, lastInputRoom, view.floorEpoch);
    if (!session->submit(nextInputTick, localInput, inputRoom)) {
        fail("Local input sequence rejected");
        return false;
    }
    if (!session->isHost())
        inputLatency.capture(nextInputTick);
    ++nextInputTick;
    return true;
}
bool applyReplicaView(bool betweenUpdates) {
    backend::ProgressReadOnlyScope progress;
    pollRestart();
    if (!session || session->phase() != lan::Phase::running || restartState.exiting)
        return false;
    // Reliable transitions, initial loading, and modal changes retain the full
    // update path. A half frame only restores a ready, stable world view.
    if (betweenUpdates && (!view.authoritative || view.playingEnding || view.playingCinematic ||
                           !rooms::stateReady() || session->phase() != lan::Phase::running ||
                           session->worldEpoch() != view.floorEpoch))
        return false;
    if (auto packet = session->takeState())
        view.replicaPending = std::move(packet);
    if (view.replicaPending) {
        auto& packet = view.replicaPending;
        if (betweenUpdates && (packet->paused != view.authoritative->paused ||
                               packet->connected != view.authoritative->connected))
            return false;
        const int top = lua.getTop(state);
        lua.rawGetI(state, registry, restoreStateRef);
        const auto began = InputClock::now();
        lua.pushLString(state, reinterpret_cast<const char*>(packet->bytes.data()),
                        packet->bytes.size());
        lua.pushInteger(state, packet->tick);
        lua.pushInteger(state, packet->inputSequence);
        lua.pushBoolean(state, betweenUpdates);
        lua.pushLString(state, reinterpret_cast<const char*>(packet->stable.data()),
                        packet->stable.size());
        // Keep simulation on its safe update boundaries. The renderer can
        // account for time already spent waiting on this machine, without
        // comparing clocks from different hosts.
        const auto wait = packet->queuedAt == InputClock::time_point{}
                              ? InputClock::duration::zero()
                              : began - packet->queuedAt;
        lua.pushInteger(state, std::chrono::duration_cast<std::chrono::microseconds>(wait).count());
        lua.pushBoolean(state, packet->inputCadence.paired);
        lua.pushInteger(state, packet->inputCadence.heldTicks);
        if (!call(restoreStateRef, 8, 2, top))
            return false;
        applyCost.sample(began, "apply");
        // A valid new-floor snapshot can arrive while the native transition is
        // still running. Keep the newest view and retry after initialization.
        const bool applied = lua.type(state, -2) != 1 || lua.toBoolean(state, -2) != 0;
        const bool invalidated = lua.type(state, -1) == 1 && lua.toBoolean(state, -1);
        lua.setTop(state, top);
        if (!applied) {
            if (invalidated) {
                // A decoded view is self-contained. Keep transport history
                // but never acknowledge or replay a partially installed view.
                view.authoritative.reset();
                view.replicaPending.reset();
                view.repairing = true;
            }
            return false;
        }
        view.repairing = false;
        if (diagnostics::enabled() && packet->queuedAt != InputClock::time_point{})
            diagnostics::sample("world.apply_wait",
                                std::chrono::duration<double, std::milli>(wait).count());
        // Zero also means no input has arrived yet; wait for an unambiguous ack.
        if (const auto sequence = packet->inputSequence; sequence)
            if (auto elapsed = inputLatency.confirm(sequence)) {
                session->recordSyncLatency(*elapsed);
                if (diagnostics::enabled())
                    diagnostics::sample("input.ack", *elapsed);
            }
        currentTick = packet->tick;
        nextTick = currentTick + 1;
        input::setMenuOwner(packet->pauseOwner);
        pause_menu::selectPlayer(executableImage, session->slot());
        if (packet->paused != (pause_menu::state(executableImage).page != 0))
            rooms::withView([&] { pause_menu::synchronize(executableImage, packet->paused); },
                            true);
        if (diagnostics::enabled())
            view.timing = SessionView::ViewTiming{currentTick, began, InputClock::now()};
        view.authoritative = std::move(packet);
        view.replicaPending.reset();
        session->applied(currentTick);
        view.committedSinceRender = true;
        guestRecovery = false;
        return true;
    }
    return false;
}
void updateReplica(const backend::Call& original) {
    backend::ProgressReadOnlyScope progress;
    // A faster host can finish another floor while this replica is still
    // initializing the previous one. Leave the reliable event in the session
    // until the native roster is ready; keep updating the loading floor below.
    if (auto transition = rooms::stateReady() ? session->takeStage() : std::nullopt) {
        view.replicaPending.reset();
        view.authoritative.reset();
        view.repairing = false;
        // A returning client may still have its actor parked according to the
        // checkpoint roster. The readiness event admits this local controller
        // before a deferred native floor event can name its player object.
        rooms::setConnected(session->partyMask() | (1u << session->slot()));
        view.floorEpoch = transition->epoch;
        inputLatency = {};
        // Native Forget Me Now, five-pip rooms and R Key update Seeds before
        // starting the transition. A stage number alone regenerates the old
        // client topology, whose missing descriptor can crash the minimap.
        if (transition->rewind.empty())
            backend::applyStage(*transition);
        const int top = lua.getTop(state);
        lua.rawGetI(state, registry, stageRef);
        lua.pushInteger(state, transition->epoch);
        lua.pushInteger(state, transition->level);
        lua.pushInteger(state, transition->type);
        lua.pushInteger(state, transition->animation);
        lua.pushBoolean(state, transition->same);
        lua.pushLString(state, reinterpret_cast<const char*>(transition->rewind.data()),
                        transition->rewind.size());
        lua.pushInteger(state, transition->restart);
        lua.pushInteger(state, transition->cinematic);
        lua.pushInteger(state, transition->sourceRoom);
        lua.createTable(state, transition->departureAnimations.size(), 0);
        for (std::size_t i = 0; i < transition->departureAnimations.size(); ++i) {
            const auto& name = transition->departureAnimations[i];
            lua.pushLString(state, name.data(), name.size());
            lua.rawSetI(state, -2, i + 1);
        }
        view.playingCinematic = transition->cinematic != 0;
        view.cinematicReady = false;
        if (view.playingCinematic) {
            input::reset();
            view.pendingHalf = false;
        }
        if (!call(stageRef, 10, 0, top))
            return;
        rooms::finishFrame();
        if (logger)
            logger("floor_event=RECEIVED epoch=" + std::to_string(view.floorEpoch));
    }
    if (view.playingCinematic)
        return;
    const bool committedView = applyReplicaView(false);
    if (session->phase() != lan::Phase::running)
        return;
    if (view.repairing) {
        rooms::finishFrame();
        return;
    }
    lan::Frame presentation;
    presentation.players = session->players();
    presentation.connected = session->partyMask();
    input::apply(presentation, view.authoritative.has_value());
    {
        pause_menu::FocusPauseScope focusPause(executableImage);
        original();
    }
    rooms::finishFrame();
    if (committedView)
        integrationCallback("_IsaacLanViewCommitted");
    // Player interpolation also performs gameplay in this engine. Replicas
    // use the presentation callback instead of running that native simulation.
    view.pendingHalf = false;
}
void playSessionEnding(unsigned ending, bool completed) {
    if (completed)
        rooms::finishChallenge();
    else
        rooms::playEnding(ending);
}
void simulate(lan::Frame& frame, const backend::Call& original);
enum class RandomPhase : std::uint32_t { logic, half, room, count };
std::uint32_t stepSeed(std::uint32_t tick, RandomPhase phase) {
    // Rendering, polls and skipped draws cannot consume another phase's stream.
    return view.simulationSeed + tick * static_cast<std::uint32_t>(RandomPhase::count) +
           static_cast<std::uint32_t>(phase);
}
std::array<input::AutomationInput, lan::maxPlayers> standIns;
unsigned lastAssisted = 0;
void supplyInputs(lan::Frame& frame) {
    const auto absent = ((1u << frame.players) - 1) & ~frame.connected;
    if (!absent && !lastAssisted)
        return;
    const int top = lua.getTop(state);
    if (lua.getGlobal(state, "_IsaacLanTakeover") == 6) {
        lua.pushInteger(state, frame.tick);
        lua.pushInteger(state, frame.connected);
        lua.pushInteger(state, frame.players);
        lua.pushInteger(state, frame.assisted);
        if (!lua.pcall(state, 4, 3, 0, 0, nullptr)) {
            size_t length = 0;
            const auto buttons = lua.toString(state, -3, &length);
            if (absent && buttons && length + 1 == frame.players) {
                // Only permanent lobby bots may spend a bomb. A disconnected
                // human never acquires this permission from the Lua callback.
                const auto bombs = absent & frame.assisted & lua.toInteger(state, -1, nullptr);
                frame.assisted |= absent & lua.toInteger(state, -2, nullptr);
                const auto at = rooms::captureLocations();
                for (unsigned slot = 1; slot < frame.players; ++slot) {
                    if (!(frame.assisted & (1u << slot)))
                        continue;
                    auto& input = standIns[slot];
                    auto actions =
                        static_cast<std::uint16_t>(static_cast<unsigned char>(buttons[slot - 1]));
                    if (bombs & (1u << slot))
                        actions |= isaac::input::AutomationInput::bomb;
                    input.set(true, actions, frame.tick);
                    frame.inputs[slot] = input.compose({}, frame.tick, true);
                    if (slot < at.size())
                        frame.inputRooms[slot] = lan::InputRoom{
                            view.floorEpoch, static_cast<std::int16_t>(at[slot].index),
                            static_cast<std::uint8_t>(at[slot].dimension)};
                }
            }
        } else if (logger)
            logger("lanbot_error=takeover");
    }
    lua.setTop(state, top);
    const auto released = lastAssisted & ~frame.assisted;
    for (unsigned slot = 1; released && slot < standIns.size(); ++slot)
        if (released & (1u << slot))
            standIns[slot].clear();
    if (lastAssisted != frame.assisted && logger)
        logger("lanbot_assisted=" + std::to_string(frame.assisted));
    lastAssisted = frame.assisted;
}
void updateOne(const backend::Call& original) {
    pollRestart();
    if (restartState.exiting) {
        rooms::finishFrame();
        return;
    }
    if (!view.gated) {
        if (launch.requested && session &&
            (session->phase() == lan::Phase::failed || session->phase() == lan::Phase::closed)) {
            authorizedExit = true;
            rooms::requestExit(false);
            return;
        }
        original();
        rooms::finishFrame();
        return;
    }
    if (session && !session->isHost())
        if (const auto ending = session->takeEnding()) {
            view.playingEnding = true;
            input::reset();
            view.authoritative.reset();
            view.replicaPending.reset();
            playSessionEnding(ending->id, ending->completed);
            writeProgress(ending->progress);
            if (logger)
                logger("ending_event=RECEIVED id=" + std::to_string(ending->id) +
                       " completed=" + std::to_string(ending->completed));
            return;
        }
    if (view.pendingChallengeFinish && session && session->isHost()) {
        const auto ending = *view.pendingChallengeFinish;
        view.pendingChallengeFinish.reset();
        if (beginEnding(ending, true))
            playSessionEnding(ending, true);
        return;
    }
    if (view.playingEnding) {
        // Keep the native cinematic/exit state machine alive after finish.
        // Returning directly to the lobby would skip the guest's ending.
        original();
        rooms::finishFrame();
        return;
    }
    if (view.playingCinematic && session && session->phase() == lan::Phase::running) {
        session->poll();
        if (!view.cinematicReady) {
            const auto advance = [&] {
                original();
                rooms::finishFrame();
            };
            // A cinematic can take a different number of local updates. The
            // update that builds the destination room must start at the same
            // random state, independent of when each player skips the movie.
            if (lockstep())
                backend::withSimulationRandom(stepSeed(currentTick, RandomPhase::room), advance);
            else
                advance();
            if (backend::cinematicFinished() && rooms::stateReady()) {
                view.cinematicReady = session->cinematicReady();
                if (logger)
                    logger("cinematic_event=READY");
            }
        }
        if (!session->cinematicActive()) {
            view.playingCinematic = view.cinematicReady = false;
            if (logger)
                logger("cinematic_event=COMPLETE");
        }
        return;
    }
    // Finish each accepted frame's interpolation/player phase exactly once,
    // even if the local renderer skipped its usual half-frame callback.
    if (view.pendingHalf) {
        if (logger)
            logger("half_late=" + std::to_string(currentTick));
        runHalf();
        // The manager restored foreground positions before entering this hook.
        // A deferred half update interpolated them again; undo that new
        // interpolation before beginning the next physical update.
        restorePositions();
    }
    // A transport failure leaves the last completed simulation in memory.
    // Do this only at a full update boundary, after the old half step.
    if (session && lockstep() && !session->isHost() &&
        (session->phase() == lan::Phase::failed ||
         (guestRecovery && session->phase() == lan::Phase::closed)) &&
        session->resumeLockstep()) {
        if (session->route())
            steamRooms.reconnected(session->route());
        guestRecovery = false;
        inputLatency = {};
        lastInputRoom.reset();
        return;
    }
    if (session &&
        (session->phase() == lan::Phase::waiting || session->phase() == lan::Phase::closed)) {
        const bool checkpoint =
            session->phase() == lan::Phase::waiting && session->isHost() && lockstep();
        authorizedExit = true;
        rooms::requestExit(checkpoint);
        return;
    }
    if (session && session->phase() == lan::Phase::failed) {
        authorizedExit = true;
        rooms::requestExit(session->isHost());
        return;
    }
    if (!session || session->phase() != lan::Phase::running)
        return;
    session->poll();
    if (!captureNextInput(true))
        return;
    session->poll();
    pollRestart();
    if (restartState.exiting)
        return;
    if (replica()) {
        updateReplica(original);
        return;
    }
    auto frame =
        session->take(!lockstep() || !session->isHost() || rooms::stateReady(), supplyInputs);
    if (!frame)
        return;
    if (lockstep())
        backend::withSimulationRandom(stepSeed(frame->tick, RandomPhase::logic),
                                      [&] { simulate(*frame, original); });
    else
        simulate(*frame, original);
}
void simulate(lan::Frame& frame, const backend::Call& original) {
    // Later polls can receive the next controls before this frame is sent.
    // Acknowledgements describe the controls used by this simulation step.
    if (lockstep() && !session->isHost()) {
        if (auto elapsed = inputLatency.confirm(frame.tick))
            session->recordSyncLatency(*elapsed);
    }
    const auto sequences = session->inputSequences();
    view.simulatedPeers = frame.connected;
    const auto simulated = frame.connected | frame.assisted;
    const auto arrivals = simulated & ~rooms::connected();
    rooms::setConnected(simulated, frame.assisted & ~session->botMask());
    rooms::protectArrivals(arrivals);
    if (lockstep())
        currentTick = frame.tick;
    applyingFrameAction = !frame.action.empty();
    integrationCallback("_IsaacLanActionStep", std::nullopt, frame.action);
    applyingFrameAction = false;
    const auto requests = session->takeRoomRequests();
    for (unsigned slot = 1; slot < frame.players; ++slot)
        if (requests[slot]) {
            const bool accepted = rooms::receiveRoomRequest(slot, *requests[slot]);
            if (logger)
                logger("mod_room_command slot=" + std::to_string(slot) +
                       " accepted=" + std::to_string(accepted));
        }
    // A door transfer can finish while source-room input is still in flight.
    // Resume movement/item edges only from destination-room inputs. Held fire
    // stays continuous so loading cannot discharge a charged weapon.
    const auto locations = rooms::captureLocations();
    for (unsigned slot = lockstep() ? 0 : 1; slot < frame.players; ++slot) {
        const auto& context = frame.inputRooms[slot];
        const bool current = context && context->epoch == view.floorEpoch &&
                             slot < locations.size() && context->index == locations[slot].index &&
                             context->dimension == locations[slot].dimension;
        if (!lockstep())
            consumedInputs[slot].observe(frame.tick, sequences[slot],
                                         current && (frame.connected & (1u << slot)) &&
                                             !backend::pause());
        if (!current)
            frame.inputs[slot] = input::transitionInput(
                frame.inputs[slot], context && context->epoch == view.floorEpoch);
        else
            presentation::observeIntro(slot, context->introSerial, context->introActive);
    }
    bool resumePause = false;
    for (unsigned slot = 0; slot < frame.players; ++slot) {
        const auto command = frame.commands[slot];
        const bool paused = backend::pause() != 0;
        if (command == lan::Command::pause && !paused) {
            frame.inputs[slot].values[input::action::menuPause] = lan::maxInputValue;
            frame.inputs[slot].triggered |= 1u << input::action::menuPause;
        } else if (command == lan::Command::resume && paused && slot == input::menuOwner()) {
            resumePause = true;
        } else if (command == lan::Command::saveExit && slot == 0) {
            authorizedExit = true;
            rooms::requestExit(session->isHost() && !session->settings().rules.transient);
        }
    }
    if (!lockstep() && !(frame.connected & (1u << session->slot())))
        rooms::requestExit(false);
    if (lockstep() && backend::pause() && input::menuOwner() < frame.players &&
        !(frame.connected & (1u << input::menuOwner())))
        resumePause = true;
    if (remoteShooting())
        compat::challenges::rotateShooting(frame.inputs, frame.players,
                                           frame.connected | session->botMask());
    frame.connected = simulated;
    input::apply(frame);
    const int top = lua.getTop(state);
    lan::Writer packed(lan::Message::input);
    for (unsigned i = 0; i < frame.players; ++i)
        packed.input(frame.inputs[i]);
    lua.rawGetI(state, registry, applyRef);
    lua.pushInteger(state, frame.tick);
    lua.pushInteger(state, frame.players);
    lua.pushLString(state, reinterpret_cast<const char*>(packed.bytes.data() + 1),
                    packed.bytes.size() - 1);
    if (!call(applyRef, 3, 0, top)) {
        return;
    }
    currentTick = frame.tick;
    ++nextTick;
    const bool paused = backend::pause() != 0;
    bool openPause = false;
    if (!paused)
        for (unsigned slot = 0; slot < frame.players; ++slot)
            if ((frame.connected & (1u << slot)) &&
                (frame.inputs[slot].triggered & (1u << input::action::menuPause)))
                openPause = true;
    if (openPause || resumePause)
        rooms::withView(
            [&] {
                if (openPause)
                    pause_menu::show(executableImage);
                else
                    pause_menu::hide(executableImage);
            },
            true);
    else if (!paused)
        backend::controls();
    if (!view.gated) {
        return;
    }
    {
        presentation::IntroSimulationScope intro(true);
        original();
    }
    presentation::items::advance();
    rooms::finishFrame();
    integrationCallback("_IsaacLanChallengeStep");
    view.pendingHalf = view.gated && !view.playingCinematic;
}
void update(const backend::Call& original) {
    try {
        updateOne(original);
        // Reuse the native full and half steps. Never advance across a movie,
        // exit, readiness gate or a missing confirmed frame. Leave the final
        // half step to the renderer so positions are interpolated only once.
        const auto deadline = std::chrono::steady_clock::now() + lan::Lockstep::replayBudget;
        for (unsigned step = 1;
             (step < lan::Lockstep::maxStepsPerUpdate ||
              (step < lan::Lockstep::maxReplaySteps && session && session->replaying() &&
               std::chrono::steady_clock::now() < deadline)) &&
             view.gated && view.pendingHalf && !view.playingEnding && !restartState.exiting &&
             session && session->catchUpDue();
             ++step) {
            runHalf();
            restorePositions();
            if (!view.gated || view.pendingHalf || !session || !session->catchUpDue())
                break;
            updateOne(original);
        }
    } catch (const std::exception& error) {
        // Native adapters defer their errors until their game frames have
        // returned. End the session here rather than unwinding through the
        // caller's native update frame and terminating the game process.
        fail(std::string("Game update failed: ") + error.what());
    }
}
void newSession(const char* fingerprint, const std::string& registrations) {
    lobbyRoomOptions = 0;
    lanRejoin = {};
    auto manifest = frontend::modManifest();
    manifest.registrations = registrations;
    session = std::make_unique<lan::Session>(ISAAC_LAN_VERSION, logger, diagnostics::sample,
                                             logging::enabled(logging::Level::debug),
                                             std::move(manifest));
    sessionFingerprint = lan::runtimeFingerprint(fingerprint, luaVersion);
}
bool reconnectGuest();
bool disconnectedSteamGuestAtMenu() {
    return session && session->route() && !session->isHost() && !view.gated && !launch.requested &&
           (session->phase() == lan::Phase::failed || session->phase() == lan::Phase::closed);
}
bool lostSteamGuestAtMenu() {
    return disconnectedSteamGuestAtMenu() && !steamRooms.active() && !steamRooms.canRejoin();
}
SyncMode requestedMode(std::string_view value) {
    return value == "state" ? SyncMode::state : value == "lockstep" ? SyncMode::lockstep : hostMode;
}
int steamAction(lua_State* L) {
    const std::string_view action = lua.checkString(L, 1, nullptr);
    bool ok = false;
    if (action == "accept" && steamRooms.invited() && lostSteamGuestAtMenu()) {
        // Steam lost our lobby membership. A fresh accepted invite owns the next handshake.
        session.reset();
        guestRecovery = false;
        lanRejoin.due.reset();
    }
    if (action == "invite")
        ok = steamRooms.invite();
    else if (action == "visibility")
        ok = session && session->phase() == lan::Phase::lobby && steamRooms.visibility();
    else if (action == "dismiss") {
        steamRooms.dismiss();
        ok = true;
    } else if (action == "cancel") {
        if (!session)
            steamRooms.leave();
        ok = !session;
    } else if (action == "accept" && session && steamRooms.invitedToCurrent()) {
        if (disconnectedSteamGuestAtMenu()) {
            // An accepted invite can retry a previous recovery that ended at the menu.
            if (!lanRejoin.due)
                guestRecovery = false;
            ok = lanRejoin.due.has_value() || reconnectGuest();
            steamRooms.dismiss();
        }
    } else if (!session && retryArchive()) {
        if (action == "browse")
            ok = steamRooms.browse();
        else {
            steamMods = lua.checkString(L, 3, nullptr);
            steamRegistrations = lua.checkString(L, 4, nullptr);
            if (action == "rejoin") {
                ok = steamRooms.rejoin();
                guestRecovery = ok;
            } else if (action == "create")
                ok = steamRooms.create(hostMode);
            else if (action == "join")
                ok = steamRooms.join(lan::steam::parseId(lua.checkString(L, 2, nullptr)));
            else if (action == "accept") {
                const bool retained = steamRooms.invitedToCurrent();
                ok = steamRooms.accept();
                if (retained && ok)
                    guestRecovery = true;
            }
        }
    }
    lua.pushBoolean(L, ok);
    lua.pushString(L, steamRooms.failure().empty() ? "Steam 房间操作不可用"
                                                   : steamRooms.failure().c_str());
    return 2;
}
int steamList(lua_State* L) {
    const auto& list = steamRooms.rooms();
    lua.createTable(L, list.size(), 0);
    int index = 0;
    for (const auto& entry : list) {
        lua.createTable(L, 0, 5);
        lua.pushString(L, std::to_string(entry.id).c_str());
        lua.setField(L, -2, "id");
        lua.pushBoolean(L, entry.challenge);
        lua.setField(L, -2, "challenge");
        lua.pushBoolean(L, entry.lockstep);
        lua.setField(L, -2, "lockstep");
        lua.pushString(L, entry.name.c_str());
        lua.setField(L, -2, "name");
        lua.pushInteger(L, entry.players);
        lua.setField(L, -2, "players");
        lua.pushInteger(L, lan::maxPlayers);
        lua.setField(L, -2, "limit");
        if (entry.pingMs) {
            lua.pushInteger(L, *entry.pingMs);
            lua.setField(L, -2, "pingMs");
        }
        lua.rawSetI(L, -2, ++index);
    }
    return 1;
}
int host(lua_State* L) {
    const auto port = lua.checkInteger(L, 1);
    const char* fingerprint = lua.checkString(L, 2, nullptr);
    const char* mods = lua.checkString(L, 3, nullptr);
    if (session || port < 0 || port > 65535 || !retryArchive()) {
        lua.pushBoolean(L, false);
        return 1;
    }
    const auto mode = lua.getTop(L) >= 5 ? requestedMode(lua.checkString(L, 5, nullptr)) : hostMode;
    newSession(fingerprint, lua.checkString(L, 4, nullptr));
    try {
        const auto id = localPlayerId(archivePath().parent_path() / L"player-id.txt");
        lua.pushBoolean(L, session->host(static_cast<std::uint16_t>(port), sessionFingerprint, mods,
                                         personalAccess(), {}, id, mode));
    } catch (const std::exception& error) {
        fail(error.what());
        lua.pushBoolean(L, false);
    }
    return 1;
}
int join(lua_State* L) {
    const char* ip = lua.checkString(L, 1, nullptr);
    const auto port = lua.checkInteger(L, 2);
    const char* fingerprint = lua.checkString(L, 3, nullptr);
    const char* mods = lua.checkString(L, 4, nullptr);
    if (session || port <= 0 || port > 65535 || !retryArchive()) {
        lua.pushBoolean(L, false);
        return 1;
    }
    newSession(fingerprint, lua.checkString(L, 5, nullptr));
    try {
        const auto id = localPlayerId(archivePath().parent_path() / L"player-id.txt");
        lua.pushBoolean(L, session->join(ip, static_cast<std::uint16_t>(port), sessionFingerprint,
                                         id, mods, personalAccess()));
    } catch (const std::exception& error) {
        fail(error.what());
        lua.pushBoolean(L, false);
    }
    return 1;
}
int poll(lua_State* L) {
    for (auto it = retiring.begin(); it != retiring.end();) {
        (*it)->poll();
        const auto phase = (*it)->phase();
        if (phase == lan::Phase::closed || phase == lan::Phase::failed) {
            if (logger)
                logger(phase == lan::Phase::closed ? "network_end=COMPLETE"
                                                   : "network_end=FAILED " + (*it)->error());
            it = retiring.erase(it);
        } else
            ++it;
    }
    const char* fingerprint = lua.getTop(L) ? lua.checkString(L, 1, nullptr) : "";
    const bool hadSteam = steamRooms.active();
    steamRooms.poll({ISAAC_LAN_VERSION, lan::runtimeFingerprint(fingerprint, luaVersion)},
                    !session || session->phase() == lan::Phase::lobby,
                    session ? session->accountSeats() : std::span<const std::string>{}, logger,
                    session && session->rules().id != 0, session ? session->botCount() : 0);
    if (backend::clearFileSelectSteamInvite(steamRooms.invited()) && logger)
        logger("steam_lobby=file_select_invite_routed");
    bool steamCreated = false;
    if (steamRooms.active() && !session) {
        newSession(fingerprint, steamRegistrations);
        const auto& route = steamRooms.route();
        steamCreated = steamRooms.hosting();
        if (steamRooms.joiningRun())
            guestRecovery = true;
        const bool attached =
            steamCreated
                ? session->host(0, sessionFingerprint, steamMods, personalAccess(), route, {},
                                steamRooms.creationMode())
                : session->join({}, 0, sessionFingerprint, {}, steamMods, personalAccess(), route);
        if (!attached) {
            steamCreated = false;
            const char* message = "无法启动 Steam 联机";
            session->abort(message);
            if (guestRecovery) {
                steamRooms.disconnectGuest(message);
                session.reset();
                guestRecovery = false;
            } else
                steamRooms.leave();
        }
    } else if (hadSteam && !steamRooms.active() && session) {
        lanRejoin.due.reset();
        guestRecovery = false;
        session->abort(steamRooms.failure());
    } else if (!session && guestRecovery && !steamRooms.recovering()) {
        guestRecovery = false;
        input::leaveLan();
    }
    if (session) {
        // A surviving peer must finish the complete native exit transaction
        // before the host can transfer a save or launch another run.
        if (!view.gated && !launch.requested && !saves.networkRun &&
            !saves.pendingArchive.pending())
            session->lockstepAtMenu();
        session->poll();
        if (view.gated && !view.pendingHalf && !view.playingEnding && !restartState.exiting &&
            session->needsLockstepRestore() && rooms::stateReady() && !backend::pause() &&
            lua.getTop(L) >= 2 && lua.toBoolean(L, 2))
            session->restoreLockstep();
        // Accepting a duplicate invite must not restart a healthy or pending connection.
        if (steamRooms.invitedToCurrent() && !steamRooms.canRejoin() &&
            session->phase() != lan::Phase::failed && session->phase() != lan::Phase::closed)
            steamRooms.dismiss();
    }
    if (session && session->phase() == lan::Phase::lobby && backend::managerReady() &&
        session->choices()[session->slot()].candidates.empty()) {
        const auto character = session->choices()[session->slot()].character;
        session->publishChoicePreview(
            character, characters::completionPreview(
                           character, saves.localProgress ? *saves.localProgress : readProgress()));
    }
    pollRestart();
    if (session && diagnostics::enabled()) {
        const auto resource = session->resources();
        diagnostics::counter("connections", resource.connections);
        diagnostics::counter("queued_bytes", resource.queuedBytes);
        diagnostics::counter("receive_capacity_bytes", resource.receiveCapacity);
        diagnostics::counter("pending_world_capacity_bytes", resource.worldBytes);
        diagnostics::counter("cached_world_bytes", resource.cachedWorldBytes);
        diagnostics::counter("world_in_flight_bytes", resource.inFlightBytes);
        diagnostics::counter("world_in_flight_states", resource.inFlightStates);
        diagnostics::counter("world_delivery_window", resource.deliveryWindow);
        diagnostics::counter("world_oldest_unapplied_ms", resource.oldestWorldMs);
        diagnostics::counter("input_coalesced", resource.coalescedInputs);
        diagnostics::counter("world_snapshots_total", resource.worldSnapshots);
        diagnostics::counter("world_delta_snapshots_total", resource.deltaSnapshots);
        diagnostics::counter("world_raw_bytes_total", resource.rawWorldBytes);
        diagnostics::counter("world_wire_bytes_total", resource.wireWorldBytes);
        diagnostics::counter("world_full_wire_bytes_total", resource.fullWorldBytes);
        diagnostics::counter("world_compared_wire_bytes_total", resource.comparedWorldBytes);
        diagnostics::counter("retiring_sessions", retiring.size());
    }
    if (guestRecovery && session && !view.gated && !launch.requested && !session->route() &&
        !session->lockstep() && session->canReconnect())
        lanRejoin.retry(InputClock::now(), session->transportLost());
    if (lanRejoin.due && InputClock::now() >= *lanRejoin.due) {
        lanRejoin.due.reset();
        if (session && !view.gated) {
            if (session->reconnect()) {
                if (session->route())
                    steamRooms.reconnected(session->route());
                if (logger)
                    logger("network_return=RECONNECTING");
            } else
                session->abort("当前无法重连游戏");
        }
    }
    // A welcome alone also enters the lobby phase. Keep recovery pending until
    // the host sends a lobby roster or starts restoring the running game.
    if (guestRecovery && session && session->phase() == lan::Phase::lobby &&
        session->slot() < session->players())
        guestRecovery = false;
    // Service input at render frequency too. Waiting until the next 30 Hz game
    // update to send it needlessly adds a whole frame to a LAN round trip.
    if (view.gated && !restartState.exiting && state == L) {
        input::pollPhysicalInput();
        if (captureNextInput())
            session->poll();
    }
    lua.createTable(L, 0, 8);
    auto integer = [&](const char* key, long long value) {
        lua.pushInteger(L, value);
        lua.setField(L, -2, key);
    };
    // A disconnected guest can still be waiting for the exit guard to release
    // the old session. Do not offer another retry while one is scheduled.
    const bool reconnecting = lanRejoin.due && guestRecovery && session && !view.gated;
    const auto phase = reconnecting ? lan::Phase::connecting
                       : session    ? session->phase()
                                    : lan::Phase::idle;
    integer("phase", static_cast<int>(phase));
    integer("protocolVersion", lan::protocolVersion);
    integer("slot", session ? session->slot() : 0);
    integer("hosting", session && session->isHost());
    lua.pushBoolean(L, session && session->lockstep());
    lua.setField(L, -2, "lockstep");
    lua.pushBoolean(L, guestRecovery);
    lua.setField(L, -2, "recovering");
    lua.pushBoolean(L, session && session->replaying());
    lua.setField(L, -2, "replaying");
    if (session && session->replaying()) {
        const auto [done, target] = session->replayProgress();
        integer("replayTick", done);
        integer("replayTarget", target);
        lua.pushBoolean(L, rooms::changingFloor());
        lua.setField(L, -2, "replayChangingFloor");
    }
    // A Stage event alone does not mean that the other players have
    // finished watching. A live view from the destination proves that the
    // host has resumed simulation. Leave it queued for normal restoration.
    if (session && session->settings().firstTick && replica() && !session->verifiedTick() &&
        rooms::changingFloor() &&
        (session->hasPendingState(view.floorEpoch) ||
         (view.replicaPending && view.replicaPending->epoch == view.floorEpoch)))
        integer("rejoinReadyEpoch", view.floorEpoch);
    const auto mods = session ? session->modStatus() : lan::ModStatus{};
    integer("modDifferentSlots", mods.different);
    integer("modUncheckedSlots", mods.unchecked);
    integer("players", session ? session->players() : 0);
    integer("connected", session ? session->connectedMask() : 0);
    integer("botCount", session ? session->botCount() : 0);
    integer("firstTick", session ? session->settings().firstTick : 0);
    integer("draining", retiring.size());
    integer("restarting", restartState.exiting);
    lua.pushString(L, session ? session->runId().c_str() : "");
    lua.setField(L, -2, "runId");
    integer("pendingSave", saves.pendingArchive.pending());
    lua.pushString(L, saves.saveError.c_str());
    lua.setField(L, -2, "saveError");
    integer("port", session ? session->port() : 0);
    // Expose the session protocol to the local connection menu.
    lua.pushBoolean(L, steamRooms.available());
    lua.setField(L, -2, "steamAvailable");
    lua.pushBoolean(L, steamRooms.busy());
    lua.setField(L, -2, "steamBusy");
    lua.pushBoolean(L, steamCreated);
    lua.setField(L, -2, "steamCreated");
    lua.pushBoolean(L, steamRooms.isPublic());
    lua.setField(L, -2, "steamPublic");
    if (steamRooms.invited() && !lanRejoin.due && !steamRooms.recovering()) {
        lua.pushBoolean(L, steamRooms.invitedToCurrent() || lostSteamGuestAtMenu());
        lua.setField(L, -2, "steamInviteRejoin");
        lua.pushBoolean(L, backend::managerReady() && backend::gameReady() &&
                               backend::cinematicFinished());
        lua.setField(L, -2, "steamInviteInGame");
        lua.pushString(L, std::to_string(steamRooms.invited()).c_str());
        lua.setField(L, -2, "steamInvite");
    }
    if (!steamRooms.failure().empty()) {
        lua.pushString(L, steamRooms.failure().c_str());
        lua.setField(L, -2, "steamError");
    }
    lua.pushBoolean(L, !session && steamRooms.canRejoin());
    lua.setField(L, -2, "steamCanRejoin");
    lua.pushString(L, lobbyMenu() == frontend::LobbyMenu::steam ? "steam" : "udp");
    lua.setField(L, -2, "transport");
    integer("tick", nextTick);
    integer("verified", session && session->verifiedTick() ? *session->verifiedTick() : -1ll);
    if (diagnostics::enabled() && view.timing && session &&
        session->verifiedTick() == view.timing->tick) {
        auto micros = [](InputClock::time_point mark) {
            return std::chrono::duration_cast<std::chrono::microseconds>(mark.time_since_epoch())
                .count();
        };
        integer("viewBeginUs", micros(view.timing->begin));
        integer("viewEndUs", micros(view.timing->end));
        if (!session->isHost() && view.authoritative &&
            view.authoritative->tick == view.timing->tick)
            integer("viewDecodedUs", micros(view.authoritative->queuedAt));
    }
    integer("scene", backend::scene());
    lua.pushString(L, session && !reconnecting ? session->error().c_str() : "");
    lua.setField(L, -2, "error");
    if (phase == lan::Phase::failed && session->modFailure()) {
        const auto& failure = *session->modFailure();
        using Kind = ModDifference::Kind;
        lua.createTable(L, 0, 4);
        lua.pushString(L, failure.kind == Kind::files          ? "files"
                          : failure.kind == Kind::order        ? "order"
                          : failure.kind == Kind::registration ? "registration"
                                                               : "unchecked");
        lua.setField(L, -2, "reason");
        const auto names = [&](const char* key, const std::vector<std::string>& values) {
            lua.createTable(L, values.size(), 0);
            int index = 0;
            for (const auto& value : values) {
                lua.pushString(L, value.c_str());
                lua.rawSetI(L, -2, ++index);
            }
            lua.setField(L, -2, key);
        };
        names("missing", failure.missing);
        names("extra", failure.extra);
        names("changed", failure.changed);
        lua.setField(L, -2, "modError");
    }
    if (session && session->phase() == lan::Phase::failed && session->compatibilityFailure()) {
        const auto& failure = *session->compatibilityFailure();
        lua.createTable(L, 0, 3);
        lua.pushString(L, lan::compatibilityName(failure.issue));
        lua.setField(L, -2, "reason");
        lua.pushString(L, failure.localVersion.c_str());
        lua.setField(L, -2, "localVersion");
        lua.pushString(L, failure.remoteVersion.c_str());
        lua.setField(L, -2, "remoteVersion");
        lua.setField(L, -2, "compatibilityError");
    }
    lua.pushString(L, session ? session->settings().seed.c_str() : "");
    lua.setField(L, -2, "seed");
    integer("difficulty", session ? session->settings().difficulty : 0);
    integer("challenge", session ? challengeCatalog.localId(session->rules(), sessionMode()) : 0);
    integer("challengeVersion", session ? session->rules().version : 0);
    integer("remoteShooting", remoteShooting() ? 1 : 0);
    integer("roomOptions", session ? session->rules().options : 0);
    integer("pause", backend::pause());
    integer("pauseOwner", input::menuOwner());
    for (unsigned i = 0; i < lan::maxPlayers; ++i)
        integer(("character" + std::to_string(i)).c_str(),
                session ? session->settings().characters[i] : 0);
    for (unsigned i = 0; i < lan::maxPlayers; ++i) {
        integer(("choice" + std::to_string(i)).c_str(),
                session ? session->choices()[i].character : 0);
        integer(("ready" + std::to_string(i)).c_str(),
                session && session->choices()[i].ready ? 1 : 0);
        lua.pushBoolean(L, session && !session->choices()[i].candidates.empty());
        lua.setField(L, -2, ("random" + std::to_string(i)).c_str());
        if (const auto marks =
                characters::completionLayers(session ? session->choices()[i].preview : 0)) {
            lua.createTable(L, marks->size(), 0);
            for (unsigned layer = 0; layer < marks->size(); ++layer) {
                lua.pushInteger(L, (*marks)[layer]);
                lua.rawSetI(L, -2, layer + 1);
            }
            lua.setField(L, -2, ("marks" + std::to_string(i)).c_str());
        }
        integer(("ping" + std::to_string(i)).c_str(), session ? session->latency()[i] : -1);
        integer(("network" + std::to_string(i)).c_str(), session ? session->networkLatency(i) : -1);
        integer(("sync" + std::to_string(i)).c_str(), session ? session->syncLatency(i) : -1);
        lua.pushBoolean(L, session && i < session->players() &&
                               session->access()[i].allowsRules(session->rules(), sessionMode()));
        lua.setField(L, -2, ("eligible" + std::to_string(i)).c_str());
    }
    return 1;
}
int phaseValues(lua_State* L) {
    lua.createTable(L, 0, lan::phaseValues.size());
    for (const auto& [name, value] : lan::phaseValues) {
        lua.pushInteger(L, static_cast<int>(value));
        lua.setField(L, -2, name);
    }
    return 1;
}
int commandValues(lua_State* L) {
    lua.createTable(L, 0, lan::commandValues.size());
    for (const auto& [name, value] : lan::commandValues) {
        lua.pushInteger(L, static_cast<int>(value));
        lua.setField(L, -2, name);
    }
    return 1;
}
int integrationInfo(lua_State* L) {
    lua.createTable(L, 0, 9);
    const bool active = !view.playingEnding && session && session->phase() == lan::Phase::running;
    auto integer = [&](const char* key, long long value) {
        lua.pushInteger(L, value);
        lua.setField(L, -2, key);
    };
    integer("active", active);
    // A lobby, ending or pending disconnect still belongs to LAN. Integrations
    // must not execute their single-player fallback while native players remain.
    integer("networked", session && session->phase() != lan::Phase::idle);
    integer("ready", active && view.gated && rooms::viewReady() &&
                         (session->isHost() || lockstep() || view.authoritative));
    integer("authority", active && session->isHost());
    integer("lockstep", lockstep());
    // Adapters must select their mode in the lobby, before the simulation gate opens.
    if (session && session->phase() != lan::Phase::idle &&
        (session->phase() != lan::Phase::connecting || session->lockstep())) {
        lua.pushString(L, session->lockstep() ? "lockstep" : "state");
        lua.setField(L, -2, "syncMode");
    }
    integer("menuPaused", active && view.gated && backend::pause() != 0);
    integer("slot", session ? session->slot() : 0);
    integer("players", session ? session->players() : 0);
    integer("connected", session ? session->partyMask() : 0);
    integer("bots", session ? session->botMask() : 0);
    integer("worldEpoch", view.floorEpoch);
    integer("challenge",
            active ? challengeCatalog.localId(session->settings().rules, sessionMode()) : 0);
    integer("challengeVersion", active ? session->settings().rules.version : 0);
    integer("roomOptions", active ? session->settings().rules.options : 0);
    integer("restrictedBags", craftingBagViewTarget() != -1);
    integer("tick", currentTick);
    integer("nowMs", GetTickCount64());
    lua.pushString(L, session ? session->runId().c_str() : "");
    lua.setField(L, -2, "runId");
    return 1;
}
int sideChannelSend(lua_State* L, bool communication) {
    const auto slot = lua.checkInteger(L, 1);
    std::size_t size = 0;
    const auto bytes = lua.checkString(L, 2, &size);
    bool sent = false;
    try {
        if (session && party::validSlot(slot))
            sent = communication ? session->sendCommunication(slot, {bytes, size})
                                 : session->sendIntegration(slot, {bytes, size});
    } catch (const std::exception& error) {
        if (logger)
            logger(std::string("side_channel_send_error=") + error.what());
    }
    lua.pushBoolean(L, sent);
    return 1;
}
int sideChannelReceive(lua_State* L, bool communication) {
    if (session)
        if (auto message =
                communication ? session->takeCommunication() : session->takeIntegration()) {
            lua.pushInteger(L, message->sender);
            lua.pushLString(L, message->bytes.data(), message->bytes.size());
            return 2;
        }
    return 0;
}
int integrationSend(lua_State* L) {
    return sideChannelSend(L, false);
}
int integrationReceive(lua_State* L) {
    return sideChannelReceive(L, false);
}
int communicationSend(lua_State* L) {
    return sideChannelSend(L, true);
}
int lifecycleSend(lua_State* L) {
    const auto destination = lua.checkInteger(L, 1);
    std::size_t size = 0;
    const auto bytes = lua.checkString(L, 2, &size);
    lua.pushBoolean(L, session && destination >= 0 && destination < lan::maxPlayers &&
                           size <= lan::maxIntegrationSize &&
                           session->sendLifecycle(destination, std::string(bytes, size)));
    return 1;
}
int lifecycleReceive(lua_State* L) {
    if (session)
        if (auto message = session->takeLifecycle()) {
            lua.pushInteger(L, message->sender);
            lua.pushLString(L, message->bytes.data(), message->bytes.size());
            return 2;
        }
    return 0;
}
int takeRestartRequest(lua_State* L) {
    lua.pushBoolean(L, restartState.requested);
    restartState.requested = false;
    return 1;
}
int restartSession(lua_State* L) {
    const std::string seed = lua.checkString(L, 1, nullptr);
    bool ok = false;
    if (view.gated && !restartState.exiting && session && backend::parseSeed(seed)) {
        auto settings = session->settings();
        settings.seed = seed;
        settings.snapshot.clear();
        settings.progress = readProgress();
        ok =
            challengePartyReady(settings.rules, session->partyMask()) && session->restart(settings);
        if (ok)
            pollRestart();
    }
    lua.pushBoolean(L, ok);
    return 1;
}
int communicationReceive(lua_State* L) {
    return sideChannelReceive(L, true);
}
int validLockstepConsole(lua_State* L) {
    std::size_t size = 0;
    const auto data = lua.checkString(L, 1, &size);
    lua.pushBoolean(L, size <= chat::maxCommandBytes &&
                           input::lockstepConsole({data, size}).has_value());
    return 1;
}
int scheduleAction(lua_State* L) {
    std::size_t size = 0;
    const auto data = lua.checkString(L, 1, &size);
    lua.pushBoolean(L, lockstep() && session->scheduleAction({data, size}));
    return 1;
}
int executeChatCommand(lua_State* L) {
    const auto slot = lua.checkInteger(L, 1);
    std::size_t length = 0;
    const auto data = lua.checkString(L, 2, &length);
    std::string_view command(data, length);
    if (!session || (lockstep() ? !applyingFrameAction : !session->isHost()) ||
        session->phase() != lan::Phase::running || !view.gated || !rooms::stateReady() ||
        slot < 0 || slot >= lan::maxPlayers || !(session->connectedMask() & (1u << slot)) ||
        length > chat::maxCommandBytes || !chat::boundaries(command))
        return 0;
    std::optional<std::string> canonical;
    if (lockstep()) {
        canonical = input::lockstepConsole(command);
        if (!canonical)
            return 0;
        command = *canonical;
    }
    std::string result;
    if (const auto args = input::consoleArguments(command, "rewind")) {
        const bool ok =
            args->find_first_not_of(" \t\r\n") == std::string_view::npos && rewind::request(slot);
        result = ok ? "已请求房间回退" : "当前无法回退";
    } else if (lockstep() && input::consoleArguments(command, "stage")) {
        // The native console replaces the floor synchronously, bypassing
        // the ordinary departure hook. Never hold a borrowed roster or room
        // across it. Re-adopt the new room at the normal finishFrame boundary.
        const auto locations = rooms::captureLocations();
        if (!rooms::withCheckpointRoster([&] { rewind::remember(slot, -1, locations); }))
            return 0;
        beginStage(false, 0);
        rooms::beforeStart();
        result = backend::executeConsole(command);
        rooms::resumeAfterTransition({});
    } else if (!rooms::withPlayer(slot, [&] { result = backend::executeConsole(command); }))
        return 0;
    lua.pushLString(L, result.data(), result.size());
    return 1;
}
int registerChallenge(lua_State* L) {
    const auto version = lua.checkInteger(L, 1);
    std::size_t size = 0;
    const char* name = lua.checkString(L, 2, &size);
    const auto character = lua.checkInteger(L, 3), difficulty = lua.checkInteger(L, 4),
               players = lua.checkInteger(L, 5);
    std::size_t length = 0;
    const char* identity = lua.checkString(L, 6, &length);
    const bool state = lua.toBoolean(L, 8);
    const bool frames = lua.toBoolean(L, 9);
    unsigned slot = 0;
    if (!session && (state || frames) && version > 0 && version <= 65535 && character >= 0 &&
        character <= 65535 && difficulty >= 0 && difficulty <= 3 && players >= 0 &&
        players <= lan::maxPlayers && size <= 96 && length <= 160) {
        const auto contract =
            lan::snapshotHash({reinterpret_cast<const std::uint8_t*>(identity), length});
        const auto modes = state && frames ? SyncModes::both
                           : frames        ? SyncModes::lockstepOnly
                                           : SyncModes::stateOnly;
        slot = challengeCatalog.add(version, {name, size}, character, difficulty, players, contract,
                                    lua.toBoolean(L, 7), modes);
    }
    if (!slot)
        return 0;
    lua.pushInteger(L, slot);
    return 1;
}
int removeChallenge(lua_State* L) {
    const auto id = lua.checkInteger(L, 1);
    if (id >= externalRuleBase && id <= 65535 && challengeCatalog.lookup(id)) {
        if (session && (session->phase() == lan::Phase::lobby ||
                        challengeCatalog.localId(session->rules(), sessionMode()) == id))
            fail("Lobby challenge registration removed");
        challengeCatalog.erase(id);
    }
    return 0;
}
int challengeList(lua_State* L) {
    const auto access = session ? session->localAccess() : personalAccess();
    lua.createTable(L, 0, compat::challenges::definitions.size());
    challengeCatalog.each([&](const auto& def) {
        if (!supportedChallenge(def))
            return;
        lua.createTable(L, 0, 10);
        auto integer = [&](const char* key, long long value) {
            lua.pushInteger(L, value);
            lua.setField(L, -2, key);
        };
        integer("id", def.id);
        integer("version", def.version);
        integer("character", def.character);
        integer("difficulty", def.difficulty);
        integer("nextBag", def.nextBag);
        integer("minimumPlayers", def.minimumPlayers);
        integer("requiredPlayers", def.requiredPlayers);
        lua.pushBoolean(L, def.roomOptionsLocked);
        lua.setField(L, -2, "roomOptionsLocked");
        const auto rules = rulesFor(&def);
        const bool available = access.allowsRules(rules, sessionMode());
        lua.pushBoolean(L, available);
        lua.setField(L, -2, "available");
        lua.pushBoolean(L, session ? session->rulesAvailable(rules) : available);
        lua.setField(L, -2, "team_available");
        lua.pushString(L, def.name.data());
        lua.setField(L, -2, "name");
        lua.pushString(L, def.route.data());
        lua.setField(L, -2, "route");
        lua.setField(L, -2, std::to_string(def.id).c_str());
    });
    return 1;
}
int characterList(lua_State* L) {
    characters::Catalogue catalogue;
    if (backend::managerReady())
        catalogue = characters::catalogue(
            executableImage, saves.localProgress ? *saves.localProgress : readProgress());
    lua.createTable(L, catalogue.entries.size(), 0);
    unsigned index = 0;
    for (const auto& entry : catalogue.entries) {
        if (session ? !session->localAccess().allowsCharacter(entry.type) : !entry.selectable)
            continue;
        lua.pushInteger(L, entry.type);
        lua.rawSetI(L, -2, ++index);
    }
    lua.createTable(L, 0, catalogue.entries.size());
    for (const auto& entry : catalogue.entries) {
        lua.createTable(L, 0, 6);
        for (const auto& [key, value] :
             {std::pair{"name", &entry.name}, std::pair{"animation", &entry.animation},
              std::pair{"portraitPath", &entry.portraitPath},
              std::pair{"portraitAnm2Path", &entry.portraitAnm2Path}}) {
            lua.pushLString(L, value->data(), value->size());
            lua.setField(L, -2, key);
        }
        lua.pushBoolean(L, entry.tainted);
        lua.setField(L, -2, "tainted");
        if (entry.counterpart) {
            lua.pushInteger(L, *entry.counterpart);
            lua.setField(L, -2, "counterpart");
        }
        lua.setField(L, -2, std::to_string(entry.type).c_str());
    }
    return 2;
}
int selectChallenge(lua_State* L) {
    const auto id = lua.checkInteger(L, 1);
    const auto* definition = id >= 0 && id <= 65535 ? challengeCatalog.lookup(id) : nullptr;
    auto rules = rulesFor(definition);
    bool accepted = false;
    if (session && (id == 0 || (definition && supportedChallenge(*definition)))) {
        const auto* previous = challengeCatalog.lookup(session->rules());
        const auto preferences =
            previous && previous->roomOptionsLocked ? lobbyRoomOptions : session->rules().options;
        if (!definition || !definition->roomOptionsLocked)
            rules.options |= preferences;
        accepted = session->configureRules(rules);
        if (accepted)
            lobbyRoomOptions = preferences;
    }
    lua.pushBoolean(L, accepted);
    return 1;
}
int roomOptionDefinitions(lua_State* L) {
    lua.createTable(L, roomOptions::definitions.size(), 0);
    unsigned index = 0;
    for (const auto& definition : roomOptions::definitions) {
        lua.createTable(L, 0, 6);
        lua.pushInteger(L, definition.flag);
        lua.setField(L, -2, "flag");
        lua.pushString(L, definition.key.data());
        lua.setField(L, -2, "key");
        lua.pushString(L, definition.name.data());
        lua.setField(L, -2, "name");
        lua.pushString(L, definition.shortName.data());
        lua.setField(L, -2, "shortName");
        if (definition.flag == roomOptions::autoTeleport) {
            lua.pushInteger(L, roomOptions::firstRoomFlag);
            lua.setField(L, -2, "firstRoomFlag");
            lua.createTable(L, roomOptions::teleportGroups.size(), 0);
            unsigned groupIndex = 0;
            for (const auto& group : roomOptions::teleportGroups) {
                lua.createTable(L, 0, 3);
                lua.pushInteger(L, group.flag);
                lua.setField(L, -2, "flag");
                lua.pushString(L, group.key.data());
                lua.setField(L, -2, "key");
                lua.pushString(L, group.name.data());
                lua.setField(L, -2, "name");
                lua.rawSetI(L, -2, ++groupIndex);
            }
            lua.setField(L, -2, "groups");
        }
        lua.rawSetI(L, -2, ++index);
    }
    return 1;
}
int configureRoomOptions(lua_State* L) {
    const auto value = lua.checkInteger(L, 1);
    const auto options = roomOptions::normalize(static_cast<std::uint64_t>(value));
    const auto* definition = session ? challengeCatalog.lookup(session->rules()) : nullptr;
    bool accepted = false;
    if (session && (!definition || !definition->roomOptionsLocked) && value >= 0 &&
        roomOptions::valid(options)) {
        auto rules = session->rules();
        rules.options = options;
        rules.options |= rulesFor(definition).options;
        accepted = session->configureRules(rules);
    }
    lua.pushBoolean(L, accepted);
    return 1;
}
int finishChallenge(lua_State* L) {
    const auto* definition = session ? challengeCatalog.lookup(session->settings().rules) : nullptr;
    const bool matches =
        lua.getTop(L) == 0 || (definition && definition->id == lua.checkInteger(L, 1));
    // Both simulations consume the trophy collision. Only the host sends
    // the reliable ending after leaving the native callback.
    const bool allowed = matches && definition && view.gated && (session->isHost() || lockstep()) &&
                         !view.playingEnding && session->phase() == lan::Phase::running;
    if (allowed && session->isHost())
        view.pendingChallengeFinish = definition->ending;
    lua.pushBoolean(L, allowed);
    return 1;
}
int start(lua_State* L) {
    const char* seed = lua.checkString(L, 1, nullptr);
    const auto difficulty = lua.checkInteger(L, 2);
    const int supplied = lua.getTop(L) - 2;
    if (!session || !session->isHost() || session->phase() != lan::Phase::lobby || difficulty < 0 ||
        difficulty > 3 || supplied < static_cast<int>(session->players()) ||
        supplied > static_cast<int>(lan::maxPlayers)) {
        lua.pushBoolean(L, false);
        return 1;
    }
    lan::Start settings;
    settings.rules = session->rules();
    if (!validRules(settings.rules) || !challengePartyReady(settings.rules, session->partyMask())) {
        lua.pushBoolean(L, false);
        return 1;
    }
    settings.seed = seed;
    settings.difficulty = static_cast<std::uint8_t>(difficulty);
    settings.progress = readProgress();
    for (int i = 0; i < supplied; ++i) {
        const auto character = lua.checkInteger(L, i + 3);
        if (character < 0 || character > 65535) {
            lua.pushBoolean(L, false);
            return 1;
        }
        settings.characters[i] = static_cast<std::uint16_t>(character);
    }
    // Resolve only at the launch boundary. Lobby choices and previews remain
    // deferred on every peer, including after ready/unready and rule changes.
    std::random_device random;
    for (unsigned i = 0; i < session->players(); ++i) {
        const auto& choice = session->choices()[i];
        if (!choice.candidates.empty()) {
            if (!choice.ready) {
                lua.pushBoolean(L, false);
                return 1;
            }
            std::uniform_int_distribution<std::size_t> pick(0, choice.candidates.size() - 1);
            settings.characters[i] = choice.candidates[pick(random)];
        }
    }
    lua.pushBoolean(L, session->start(settings));
    return 1;
}
int configureBots(lua_State* L) {
    const auto count = lua.getTop(L);
    std::array<std::uint16_t, lan::maxPlayers> characters{};
    bool valid = session && count >= 0 && static_cast<unsigned>(count) < lan::maxPlayers;
    for (int i = 0; i < count && valid; ++i) {
        const auto id = lua.checkInteger(L, i + 1);
        valid = id >= 0 && id <= 65535;
        characters[i] = static_cast<std::uint16_t>(id);
    }
    lua.pushBoolean(L, valid && session->configureBots(std::span(characters).first(count)));
    return 1;
}
int choose(lua_State* L) {
    const auto character = lua.checkInteger(L, 1), ready = lua.checkInteger(L, 2);
    lua.pushBoolean(
        L, session && character >= 0 && character <= 65535 && (ready == 0 || ready == 1) &&
               session->choose({static_cast<std::uint16_t>(character), ready != 0,
                                characters::completionPreview(character, saves.localProgress
                                                                             ? *saves.localProgress
                                                                             : readProgress())}));
    return 1;
}
int chooseRandom(lua_State* L) {
    const auto group = lua.checkInteger(L, 1), ready = lua.checkInteger(L, 2);
    if (!session || (group != 0 && group != 1) || (ready != 0 && ready != 1)) {
        lua.pushBoolean(L, false);
        return 1;
    }
    lan::Choice choice;
    choice.ready = ready != 0;
    const auto catalogue = characters::catalogue(
        executableImage, saves.localProgress ? *saves.localProgress : readProgress());
    for (const auto& entry : catalogue.entries)
        if (entry.tainted == (group != 0) && session->localAccess().allowsCharacter(entry.type))
            choice.candidates.push_back(entry.type);
    std::sort(choice.candidates.begin(), choice.candidates.end());
    if (choice.candidates.empty()) {
        lua.pushBoolean(L, false);
        return 1;
    }
    choice.character = choice.candidates.front();
    lua.pushBoolean(L, session->choose(std::move(choice)));
    return 1;
}
int progressValues(lua_State* L) {
    const auto achievement = lua.checkInteger(L, 1), counter = lua.checkInteger(L, 2);
    const auto value = readProgress();
    if (achievement < 0 || achievement >= static_cast<long long>(value.achievements.size()) ||
        counter < 0 || counter >= static_cast<long long>(value.counters.size())) {
        lua.pushBoolean(L, false);
        return 1;
    }
    lua.pushInteger(L, value.achievements[achievement]);
    lua.pushInteger(L, value.counters[counter]);
    return 2;
}
int startEngine(lua_State* L) {
    if (!session || !validRules(session->settings().rules)) {
        lua.pushBoolean(L, false);
        return 1;
    }
    if (!session || session->phase() != lan::Phase::running || launch.requested || view.gated) {
        lua.pushBoolean(L, false);
        return 1;
    }
    const auto& settings = session->settings();
    const auto seed = backend::parseSeed(settings.seed);
    if (!seed) {
        lua.pushBoolean(L, false);
        return 1;
    }
    if (!beginNetworkRun()) {
        fail("Cannot preserve the existing solo save");
        lua.pushBoolean(L, false);
        return 1;
    }
    if (session->isHost() && settings.snapshot.empty() && !settings.rules.transient) {
        try {
            SessionStore(archivePath()).backupPrevious();
        } catch (const std::exception& error) {
            fail(error.what());
            lua.pushBoolean(L, false);
            return 1;
        }
    }
    if (!settings.snapshot.empty()) {
        try {
            saves.resumingArchive = lan::Archive::decode(settings.snapshot);
            if (saves.resumingArchive->mode != sessionMode() ||
                saves.resumingArchive->fingerprint != sessionFingerprint ||
                saves.resumingArchive->locations.size() != session->players() ||
                saves.resumingArchive->settings.seed != settings.seed ||
                saves.resumingArchive->settings.rules != settings.rules ||
                !save::decode(executableImage, saves.resumingArchive->game))
                throw std::runtime_error("Cannot restore host saved session");
        } catch (const std::exception& error) {
            fail(error.what());
            lua.pushBoolean(L, false);
            return 1;
        }
    }
    launch.requested = true;
    const auto* definition = challengeCatalog.lookup(settings.rules);
    if (!backend::start(seed, settings.characters[0], settings.difficulty,
                        definition ? definition->seedEffect : compat::ids::SeedEffect::normal)) {
        fail("Unsupported challenge seed effect");
        lua.pushBoolean(L, false);
        return 1;
    }
    if (saves.resumingArchive || (lua.getTop(L) > 0 && lua.checkInteger(L, 1) != 0)) {
        // Same continue request byte used by the native Continue menu. The
        // manager restores its GameState through Game::RestoreState itself.
        backend::requestContinue();
        launch.resume = true;
    }
    if (logger)
        logger("network_engine_start=REQUESTED seed=" + std::to_string(seed));
    lua.pushBoolean(L, true);
    return 1;
}
int gate(lua_State* L) {
    if (view.gated || !session || session->phase() != lan::Phase::running || lua.type(L, 1) != 6 ||
        lua.type(L, 2) != 6 || lua.type(L, 3) != 6 || lua.type(L, 4) != 6 || lua.type(L, 5) != 6 ||
        lua.type(L, 6) != 6) {
        lua.pushBoolean(L, false);
        return 1;
    }
    state = L;
    lua.pushValue(L, 1);
    captureRef = lua.ref(L, registry);
    lua.pushValue(L, 2);
    applyRef = lua.ref(L, registry);
    lua.pushValue(L, 3);
    captureStateRef = lua.ref(L, registry);
    lua.pushValue(L, 4);
    restoreStateRef = lua.ref(L, registry);
    lua.pushValue(L, 5);
    presentRef = lua.ref(L, registry);
    lua.pushValue(L, 6);
    stageRef = lua.ref(L, registry);
    if (lua.type(L, 7) == 6) {
        lua.pushValue(L, 7);
        motionRef = lua.ref(L, registry);
    }
    nextInputTick = 0;
    nextTick = currentTick = session->settings().firstTick;
    view.authoritative.reset();
    view.replicaPending.reset();
    view.floorEpoch = session->worldEpoch();
    view.simulationSeed = session->lockstep() ? backend::parseSeed(session->settings().seed) : 0;
    view.firstFloor = !saves.resumingArchive;
    const auto stage = backend::stage();
    view.autosaveFloor = std::pair{stage.level, stage.type};
    localInput = {};
    lastInputRoom.reset();
    consumedInputs = {};
    lastAssisted = 0;
    standIns = {};
    inputLatency = {};
    captureCost = {};
    applyCost = {};
    inputSchedule = InputSchedule(inputHz);
    view.pendingHalf = false;
    view.gated = true;
    view.playingEnding = false;
    view.pendingChallengeFinish.reset();
    view.playingCinematic = view.cinematicReady = false;
    if (session->lockstep())
        guestRecovery = false;
    session->ready();
    if (logger) {
        logger(session->isHost() ? "state_authority=HOST"
               : lockstep()      ? "state_authority=LOCKSTEP"
                                 : "state_authority=REPLICA");
        logger(lockstep() ? "sync_mode=lockstep" : "sync_mode=state");
        std::string party = "network_party local_slot=" + std::to_string(session->slot()) +
                            " players=" + std::to_string(session->players());
        for (unsigned slot = 0; slot < session->players(); ++slot)
            party += " character" + std::to_string(slot) + "=" +
                     std::to_string(session->settings().characters[slot]);
        logger(party);
    }
    lua.pushBoolean(L, true);
    return 1;
}
int close(lua_State* L) {
    const bool gameExit = lua.getTop(L) > 0 && lua.checkInteger(L, 1) == 1;
    const bool guestExit =
        gameExit && session && !session->isHost() && (view.gated || launch.requested);
    const auto menu = lobbyMenu();
    const bool canRecover =
        !session || (session->canReconnect() && (!session->route() || steamRooms.active()));
    // After bounded repair of complete room views, only a manual
    // retry may load the same troublesome checkpoint again.
    const bool failedRepair = guestExit && view.repairing && !session->transportLost() &&
                              session->phase() == lan::Phase::failed;
    const bool retry = guestExit && canRecover && !failedRepair &&
                       ((session->phase() == lan::Phase::failed && !guestRecovery) ||
                        (session->phase() == lan::Phase::closed && guestRecovery));
    const bool steamRetry = retry && session->route() && steamRooms.beginRecovery();
    guestRecovery = gameExit && canRecover && (guestRecovery || retry || failedRepair);
    const bool returning = gameExit && view.playingEnding && !restartState.exiting && session &&
                           session->returnToLobby();
    const bool waiting = session && session->phase() == lan::Phase::waiting;
    const bool keep =
        gameExit && session &&
        (returning || restartState.exiting || waiting || (guestRecovery && !steamRetry));
    if (returning || (gameExit && !restartState.exiting &&
                      (guestExit || (waiting && session->lockstep()) ||
                       (session && menu == frontend::LobbyMenu::steam))))
        frontend::returnToLobby(menu);
    // A reconnect can lose the link after the handshake but before the
    // first committed view. Keep the remaining backoff, never start over.
    const bool interrupted = keep && guestExit && guestRecovery && !session->route() &&
                             !session->lockstep() && session->transportLost();
    lanRejoin.onExit(InputClock::now(), retry && !steamRetry, interrupted);
    // MC_PRE_GAME_EXIT runs before native Exit finishes saving/restoring its
    // co-op state. Keep the local baseline and serializer guard alive through
    // that tail; clearing them here lets shared progress be written afterward.
    if (!gameExit)
        restoreProgress();
    input::reset();
    if (session && !keep) {
        if (view.gated && session->phase() == lan::Phase::running) {
            session->finish();
            retiring.push_back(std::move(session));
        } else
            session->close();
    }
    view.stop();
    for (int reference :
         {captureRef, applyRef, captureStateRef, restoreStateRef, presentRef, stageRef, motionRef})
        if (reference >= 0)
            lua.unref(L, registry, reference);
    captureRef = applyRef = captureStateRef = restoreStateRef = presentRef = stageRef = -2;
    motionRef = -2;
    view.clearSnapshots();
    inputLatency = {};
    lastInputRoom.reset();
    if (!keep) {
        if (!guestExit || !canRecover || !steamRooms.canRejoin())
            steamRooms.leave();
        session.reset();
        // The restored Steam session launches from the menu without a new user action
        // to enable virtual controllers. Keep them through the automatic handoff.
        if (!steamRetry)
            input::leaveLan();
    }
    state = nullptr;
    launch = {};
    restartState.close(keep);
    return 0;
}
bool reconnectGuest() {
    if (!session || session->isHost() || !session->canReconnect() || lanRejoin.due ||
        (session->route() && !steamRooms.active()) ||
        (guestRecovery && session->phase() != lan::Phase::failed) ||
        (session->phase() != lan::Phase::running && session->phase() != lan::Phase::failed &&
         session->phase() != lan::Phase::closed))
        return false;
    guestRecovery = true;
    if (view.gated || launch.requested) {
        session->close();
        if (view.gated && lockstep() && !view.playingCinematic && session->verifiedTick())
            return true;
        authorizedExit = true;
        rooms::requestExit(false);
    } else {
        if (session->phase() == lan::Phase::running)
            session->close();
        lanRejoin.begin(InputClock::now(), false);
        frontend::returnToLobby(lobbyMenu());
    }
    return true;
}
int reconnect(lua_State* L) {
    lua.pushBoolean(L, reconnectGuest());
    return 1;
}
int leave(lua_State* L) {
    const bool allowed = session && !session->isHost() && (view.gated || launch.requested);
    if (allowed) {
        if (!sessionCommand(lan::Command::leave))
            session->close();
        guestRecovery = false;
        lanRejoin.due.reset();
        authorizedExit = true;
        rooms::requestExit(false);
    }
    lua.pushBoolean(L, allowed);
    return 1;
}
int bridgeFailure(lua_State* L) {
    fail(std::string("Game initialization failed: ") + lua.checkString(L, 1, nullptr));
    const bool needsExit = view.gated || launch.requested;
    if (!needsExit) {
        // A rejected archive/start never reaches MC_PRE_GAME_EXIT. Roll back
        // its local save guard now, retaining the failed guest's retry identity.
        afterExit(false);
        saves.resumingArchive.reset();
        guestRecovery = session && !session->isHost();
        frontend::returnToLobby(lobbyMenu());
    }
    lua.pushBoolean(L, needsExit);
    return 1;
}
int progressState(lua_State* L) {
    if (lua.getTop(L) == 0) {
        lan::Writer bytes(lan::Message::world);
        bytes.progress(readProgress());
        lua.pushLString(L, reinterpret_cast<const char*>(bytes.bytes.data() + 1),
                        bytes.bytes.size() - 1);
        return 1;
    }
    try {
        std::size_t size = 0;
        const auto data = lua.checkString(L, 1, &size);
        lan::Reader bytes({reinterpret_cast<const std::uint8_t*>(data), size});
        const auto progress = bytes.progress();
        bytes.finish();
        if (!replica() || !progress)
            throw std::runtime_error("Invalid progression replica");
        writeProgress(*progress);
        lua.pushBoolean(L, true);
    } catch (const std::exception& error) {
        fail(error.what());
        lua.pushBoolean(L, false);
    }
    return 1;
}
int resumeSession(lua_State* L) {
    const auto saved = readArchive();
    if (!saved || !save::supportsFormat(saved->game)) {
        lua.pushBoolean(L, false);
        lua.pushString(L, saved ? "game_format" : "archive");
        return 2;
    }
    if (!session || !session->isHost() || session->phase() != lan::Phase::lobby ||
        session->rules().id != 0 || saved->settings.rules.transient) {
        lua.pushBoolean(L, false);
        return 1;
    }
    auto settings = saved->settings;
    try {
        settings.snapshot = saved->encodeCheckpoint(sessionFingerprint);
    } catch (const std::exception& error) {
        if (logger)
            logger("session_resume=FAILED " + std::string(error.what()));
        lua.pushBoolean(L, false);
        lua.pushString(L, "archive");
        return 2;
    }
    using Result = lan::Session::StartResult;
    const auto result = session->tryStart(
        settings, saved->roster,
        lan::Session::SavedLobby{saved->mode, static_cast<unsigned>(saved->locations.size())});
    if (result == Result::started || result == Result::waitingForParty)
        steamRooms.setHostMode(sessionMode());
    lua.pushBoolean(L, result == Result::started);
    switch (result) {
    case Result::started:
        return 1;
    case Result::originalHost:
        lua.pushString(L, "host");
        break;
    case Result::originalParty:
        lua.pushString(L, "party");
        break;
    case Result::steamRequired:
        lua.pushString(L, "steam");
        break;
    case Result::directRequired:
        lua.pushString(L, "direct");
        break;
    case Result::modsRequired:
        lua.pushString(L, "mods");
        break;
    case Result::waitingForParty:
        lua.pushString(L, "waiting");
        break;
    case Result::characterUnavailable:
        lua.pushString(L, "character");
        break;
    case Result::unavailable:
        lua.pushString(L, "unavailable");
        break;
    }
    return 2;
}
int restoreRooms(lua_State* L) {
    if (!saves.resumingArchive) {
        lua.pushBoolean(L, true);
        return 1;
    }
    const bool ok = rooms::restoreLocations(saves.resumingArchive->locations);
    if (ok) {
        rooms::setConnected(session->partyMask());
        saves.resumingArchive.reset();
    }
    lua.pushBoolean(L, ok);
    return 1;
}
int savedInfo(lua_State* L) {
    const auto saved = readArchive();
    lua.pushInteger(L, saved ? saved->locations.size() : 0);
    lua.pushInteger(L, saved ? saved->settings.rules.options : 0);
    lua.pushInteger(L, saved && saved->roster ? saved->roster->bots : 0);
    if (!saved || saved->settings.rules.transient || !save::supportsFormat(saved->game))
        return 3;
    lua.pushString(L, saved->mode == SyncMode::lockstep ? "lockstep" : "state");
    return 4;
}
lan::Archive captureArchiveMetadata() {
    lan::Archive archive;
    archive.mode = sessionMode();
    archive.fingerprint = sessionFingerprint;
    archive.settings = session->settings().metadata();
    archive.settings.progress = readProgress();
    archive.locations = rooms::captureLocations();
    archive.roster = session->playerRoster();
    return archive;
}
lan::Archive captureCheckpoint() {
    auto archive = captureArchiveMetadata();
    if (archive.locations.size() != session->players())
        throw std::runtime_error("Cannot capture every player's floor location");
    for (unsigned slot = 1; slot < archive.locations.size(); ++slot)
        if (!(session->partyMask() & (1u << slot)))
            archive.locations[slot] = archive.locations[0];
    if (!rooms::withCheckpointRoster([&] { archive.game = save::capture(executableImage); }) ||
        archive.game.empty())
        throw std::runtime_error("Cannot capture current-floor checkpoint");
    return archive;
}
int epoch(lua_State* L) {
    lua.pushInteger(L, view.floorEpoch);
    return 1;
}
int sharedCommand(lua_State* L) {
    const auto command = lua.checkInteger(L, 1);
    lua.pushBoolean(L, command > static_cast<int>(lan::Command::none) &&
                           command <= static_cast<int>(lan::Command::leave) &&
                           sessionCommand(static_cast<lan::Command>(command)));
    return 1;
}
int pauseMenuState(lua_State* L) {
    pause_menu::State value;
    rooms::withView([&] { value = pause_menu::state(executableImage); }, true);
    lua.createTable(L, 0, 4);
    for (const auto& [key, field] :
         {std::pair{"page", value.page}, std::pair{"selection", value.selection},
          std::pair{"controller", value.controller}, std::pair{"optionId", value.optionId}}) {
        lua.pushInteger(L, field);
        lua.setField(L, -2, key);
    }
    return 1;
}
void executeMenu(const backend::Call& original) {
    if (view.gated && session && session->phase() == lan::Phase::running && !authorizedExit &&
        backend::exitRequested() && backend::pause() > 0 && input::menuOwner() != 0) {
        backend::cancelExit();
        if (session->slot() == input::menuOwner())
            sessionCommand(lan::Command::leave);
        return;
    }
    original();
}
} // namespace
void beforeExit(bool save) {
    // A failed simulation must neither replace nor discard the last good archive.
    saves.exitingHost = session && session->isHost() && view.gated &&
                        !(session->lockstep() && session->phase() == lan::Phase::failed);
    saves.exitingTransient = session && session->settings().rules.transient;
    saves.exitingArchive.reset();
    if (!saves.exitingHost || !save || saves.exitingTransient)
        return;
    saves.exitingArchive = captureArchiveMetadata();
}
void afterExit(bool save) {
    if (!saves.networkRun)
        return;
    // The original no-save exit clears the disk checksum after its file-delete
    // call. Restore the personal value before progress is written or menus reload.
    backend::restoreSoloDiskChecksum(saves.soloDiskChecksum);
    saves.soloDiskChecksum.reset();
    restoreProgress();
    const bool host = saves.exitingHost;
    const bool recovering =
        host && session && session->lockstep() && session->phase() == lan::Phase::waiting;
    saves.exitingHost = false;
    try {
        const auto path = archivePath();
        if (recovering && (!save || saves.exitingTransient))
            throw std::runtime_error("Cannot save during lockstep recovery");
        if (host && !save && !saves.exitingTransient)
            SessionStore(path).discard();
        if (host && save && !saves.exitingTransient) {
            if (!saves.exitingArchive || saves.exitingArchive->locations.empty())
                throw std::runtime_error("No room state to save");
            saves.exitingArchive->game = save::encode(executableImage);
            if (saves.exitingArchive->game.empty())
                throw std::runtime_error("Native game save failed");
            if (recovering) {
                auto restore = saves.exitingArchive->settings;
                restore.snapshot = saves.exitingArchive->encodeCheckpoint(sessionFingerprint);
                if (!session->saveLockstepCheckpoint(std::move(restore)))
                    throw std::runtime_error("Invalid lockstep recovery checkpoint");
            }
            saves.pendingArchive.retain(path, std::move(*saves.exitingArchive));
            retryArchive();
        }
    } catch (const std::exception& error) {
        if (logger)
            logger("session_save=FAILED " + std::string(error.what()));
        saves.saveError = saveFailureMessage;
        if (recovering)
            session->abort(saveFailureMessage);
    }
    saves.exitingArchive.reset();
    if (!saves.soloState.empty()) {
        if (!save::decode(executableImage, saves.soloState) && logger)
            logger("solo_restore=FAILED");
    } else {
        backend::clearSave();
    }
    // The intercepted native SaveGame cannot persist progression. Flush the
    // merged local values before the menu reloads them from disk; otherwise
    // pending next-run rewards can disappear even after a successful exit.
    backend::persistProgress();
    backend::continueAvailable(saves.soloContinueAvailable);
    saves.soloState.clear();
    saves.networkRun = false;
    authorizedExit = false;
    restartState.exiting = false;
    if (logger)
        logger("solo_save=RESTORED");
}
bool install(std::uintptr_t image, void (*log)(const std::string&), void (*halfUpdate)(),
             void (*restore)()) {
    executableImage = image;
    logger = log;
    runHalf = halfUpdate;
    restorePositions = restore;
    return backend::install(image, {saveGame, protectsSoloSave, saveRerun, serializeProgress,
                                    executeStart, startGame, update, consoleUpdate, consoleCommand,
                                    controls, executeMenu, requestRestart, completionAward,
                                    [] { return saves.localProgress.has_value(); }, largeFloor,
                                    deleteThis, rewardChallenge,
                                    [](std::uint64_t id) { return steamRooms.ownsLobby(id); }});
}
void configureNetwork(unsigned hz, SyncMode mode) {
    hostMode = mode;
    inputHz = hz;
    inputSchedule = InputSchedule(hz);
}
bool halfAllowed() {
    if (replica() && !view.playingEnding && !view.playingCinematic && rooms::stateReady() &&
        session->phase() == lan::Phase::running) {
        session->poll();
        if (captureNextInput()) {
            session->poll();
            if (applyReplicaView(true))
                integrationCallback("_IsaacLanViewCommitted");
            session->poll();
        }
    }
    // Retain native arrival interpolation while room replication is suspended.
    return !view.gated || view.playingEnding || view.playingCinematic || view.pendingHalf ||
           (replica() && !rooms::stateReady());
}
bool lockstep() {
    return view.gated && session && session->lockstep();
}
void lockstepRoomEntry(const std::function<void()>& enter) {
    backend::withSimulationRandom(stepSeed(currentTick, RandomPhase::room), enter);
}
void lockstepEntityUpdate(std::uint32_t seed, const std::function<void()>& update) {
    // A hit may emit a different number of particles on each peer.
    // Never allow those draws to change another actor's movement, even
    // when the hit and the next actor update occur in the same frame.
    backend::withSimulationRandom(stepSeed(currentTick, RandomPhase::logic) ^ seed, update);
}
bool replica() {
    return view.gated && session && !session->isHost() && !session->lockstep();
}
bool challengeActive() {
    return session && (session->phase() == lan::Phase::running || saves.networkRun) &&
           session->settings().rules.id != 0;
}
bool christmasChallenge() {
    const auto* definition =
        challengeActive() ? challengeCatalog.lookup(session->settings().rules) : nullptr;
    return definition && definition->seedEffect == compat::ids::SeedEffect::christmas;
}
bool showPlayerOutlines() {
    const auto* definition =
        challengeActive() ? challengeCatalog.lookup(session->settings().rules) : nullptr;
    return !definition || !definition->hidePlayerOutlines;
}
bool allowChallengeEvent(const char* event) {
    if (!challengeActive() || replica())
        return true;
    if (!state)
        return false;
    const int top = lua.getTop(state);
    if (lua.getGlobal(state, "_IsaacLanAllowChallengeEvent") != 6) {
        lua.setTop(state, top);
        return false;
    }
    lua.pushString(state, event);
    if (!call(0, 1, 1, top))
        return false;
    const bool allowed = lua.type(state, -1) == 1 && lua.toBoolean(state, -1);
    lua.setTop(state, top);
    return allowed;
}
void mapView(bool begin, int slot, bool record) {
    if (!state || (begin && (!challengeActive() || !view.gated)))
        return;
    const int top = lua.getTop(state);
    if (lua.getGlobal(state, "_IsaacLanMapView") != 6) {
        lua.setTop(state, top);
        return;
    }
    lua.pushBoolean(state, begin);
    lua.pushInteger(state, slot);
    lua.pushBoolean(state, record);
    call(0, 3, 0, top);
}
bool allowRoomEntry(unsigned slot, int fromDimension, int fromRoom, int dimension, int room,
                    bool teleport) {
    if (!challengeActive() || replica())
        return true;
    if (!state)
        return false;
    const int top = lua.getTop(state);
    if (lua.getGlobal(state, "_IsaacLanCanEnterRoom") != 6) {
        lua.setTop(state, top);
        return false;
    }
    for (auto value : {static_cast<int>(slot), fromDimension, fromRoom, dimension, room})
        lua.pushInteger(state, value);
    lua.pushBoolean(state, teleport);
    if (!call(0, 6, 1, top))
        return false;
    const bool allowed = lua.type(state, -1) == 1 && lua.toBoolean(state, -1);
    lua.setTop(state, top);
    return allowed;
}
bool takeCollectiblePickup(int owner, unsigned actorSeed, int item, int charge, bool touched,
                           int varData, int pool) {
    if (!state || !session || replica() || !view.gated || !rooms::viewReady())
        return false;
    const int top = lua.getTop(state);
    if (lua.getGlobal(state, "_IsaacLanCollectiblePickup") != 6) {
        lua.setTop(state, top);
        return false;
    }
    lua.pushInteger(state, owner);
    lua.pushInteger(state, actorSeed);
    lua.pushInteger(state, item);
    lua.pushInteger(state, charge);
    lua.pushBoolean(state, touched);
    lua.pushInteger(state, varData);
    lua.pushInteger(state, pool);
    if (!call(0, 7, 1, top))
        return false;
    const bool taken = lua.type(state, -1) == 1 && lua.toBoolean(state, -1);
    lua.setTop(state, top);
    return taken;
}
void playerRoomCleared(int owner, int dimension, int index) {
    if (!state || !session || replica() || !view.gated || !rooms::viewReady())
        return;
    const int top = lua.getTop(state);
    if (lua.getGlobal(state, "_IsaacLanPlayerRoomCleared") != 6) {
        lua.setTop(state, top);
        return;
    }
    lua.pushInteger(state, owner);
    lua.pushInteger(state, dimension);
    lua.pushInteger(state, index);
    call(0, 3, 0, top);
}
std::array<int, 2> challengeDestination() {
    const auto* definition =
        challengeActive() ? challengeCatalog.lookup(session->settings().rules) : nullptr;
    return definition ? std::array{definition->goalStage, definition->goalStageType}
                      : std::array{-1, -1};
}
int craftingBagViewTarget() {
    if (!challengeActive())
        return -1;
    const auto* definition = challengeCatalog.lookup(session->settings().rules);
    if (!definition || !definition->nextBag)
        return -1;
    if (!view.gated || !rooms::viewReady() || (!session->isHost() && !view.authoritative))
        return -2;
    return compat::challenges::nextSeat(session->slot(), session->players());
}
unsigned difficulty() {
    return session ? session->settings().difficulty : 0;
}
bool startingPartyHasCharacter(int kind) {
    if (!session || view.gated || session->phase() != lan::Phase::running)
        return false;
    for (unsigned slot = 0; slot < session->players(); ++slot)
        if ((session->partyMask() & (1u << slot)) && session->settings().characters[slot] == kind)
            return true;
    return false;
}
bool ending() {
    return view.playingEnding;
}
std::uint32_t worldEpoch() {
    return view.floorEpoch;
}
void present() {
    const bool committed = std::exchange(view.committedSinceRender, false);
    if (!replica() || view.repairing || !state || presentRef < 0 ||
        session->phase() != lan::Phase::running || !rooms::stateReady())
        return;
    // SwapBuffers is too late: the next Game::Update would overwrite the
    // predicted position before drawing it. Present after native updates and
    // immediately before Game::Render, for both ordinary and half frames.
    input::pollPhysicalInput();
    if (!captureNextInput())
        return;
    session->poll();
    pollRestart();
    if (restartState.exiting || session->phase() != lan::Phase::running)
        return;
    // A packet may have arrived during the native update. Use the existing
    // half-step preflight before drawing, only if the update had no view.
    // A deferred transfer must still wait for a full update.
    if (!committed && !view.replicaPending && applyReplicaView(true)) {
        view.committedSinceRender = false;
        integrationCallback("_IsaacLanViewCommitted");
    }
    if (view.repairing || restartState.exiting || session->phase() != lan::Phase::running)
        return;
    const int top = lua.getTop(state);
    lua.rawGetI(state, registry, presentRef);
    lan::Writer packed(lan::Message::input);
    auto preview = input::previewPhysicalInput();
    if (remoteShooting())
        compat::challenges::copyShooting(preview, lan::InputFrame{});
    const input::PresentationInputScope presentationInput(preview, localViewSlot() + 1);
    packed.input(preview);
    lua.pushLString(state, reinterpret_cast<const char*>(packed.bytes.data() + 1),
                    packed.bytes.size() - 1);
    // Attack event correlation uses the upcoming sequence. Walking remembers
    // which physical sample was actually submitted on this render frame.
    lua.pushInteger(state, nextInputTick);
    int arguments = 2;
    if (view.authoritative) {
        if (auto detail = session->takeDetail(*view.authoritative)) {
            lua.pushLString(state, reinterpret_cast<const char*>(detail->bytes.data()),
                            detail->bytes.size());
            ++arguments;
        }
        if (arguments == 2)
            lua.pushBoolean(state, false);
        bool matches = true;
        for (int action : {input::action::moveLeft, input::action::moveRight, input::action::moveUp,
                           input::action::moveDown, input::action::drop})
            matches &= preview.values[action] == localInput.values[action];
        lua.pushInteger(
            state, inputSchedule.previewSequence(nextInputTick, input::physicalFrame(), matches));
        arguments = 4;
        if (auto motion = session->takeMotion(*view.authoritative);
            motion && !view.replicaPending && backend::pause() == 0) {
            lua.pushLString(state, reinterpret_cast<const char*>(motion->bytes.data()),
                            motion->bytes.size());
            lua.pushInteger(state, motion->tick);
            lua.pushInteger(state, motion->inputSequence);
            lua.pushBoolean(state, motion->inputCadence.paired);
            lua.pushInteger(state, motion->inputCadence.heldTicks);
            arguments = 9;
        }
    }
    if (call(presentRef, arguments, 0, top)) {
        if (diagnostics::enabled() && nextInputTick)
            if (auto elapsed = inputLatency.present(nextInputTick - 1))
                diagnostics::sample("input.present", *elapsed);
        rooms::presentCamera();
    }
}
void refreshAutomation(std::uint32_t renderFrame) {
    if (!state || !view.gated || !session || session->phase() != lan::Phase::running) {
        input::clearAutomation();
        return;
    }
    const int top = lua.getTop(state);
    if (lua.getGlobal(state, "_IsaacLanBotFrame") == 6) {
        lua.pushInteger(state, renderFrame);
        if (lua.pcall(state, 1, 0, 0, 0, nullptr)) {
            input::clearAutomation();
            if (logger) {
                const auto reason = lua.toString(state, -1, nullptr);
                logger(std::string("lanbot_error=") + (reason ? reason : "Lua error"));
            }
        }
    } else
        input::clearAutomation();
    lua.setTop(state, top);
}
void pollLocalConsole() {
    if (!view.gated || !session || session->phase() != lan::Phase::running)
        return;
    backend::hideConsole();
}
void beginStage(bool same, int animation, unsigned restart, unsigned cinematic,
                std::span<const std::string> departureAnimations) {
    if (!view.gated || !session || replica() || session->phase() != lan::Phase::running)
        return;
    auto value = backend::stage();
    ++view.floorEpoch;
    value.epoch = view.floorEpoch;
    value.same = same;
    value.animation = animation;
    value.restart = restart;
    if (restart) {
        value.level = 1;
        value.type = 0;
    }
    value.cinematic = cinematic;
    value.sourceRoom = rooms::floorSourceRoom();
    value.departureAnimations.assign(departureAnimations.begin(), departureAnimations.end());
    if (!session->beginStage(value)) {
        fail("Native floor transaction rejected");
        return;
    }
    // A regenerated floor can have the same stage number and type. Its checkpoint
    // becomes eligible only after the native transition commits.
    if (!cinematic)
        view.autosaveFloor.reset();
    view.playingCinematic = cinematic != 0;
    view.cinematicReady = false;
    if (view.playingCinematic) {
        input::reset();
        view.pendingHalf = false;
    }
    if (logger)
        logger(std::string(lockstep() ? "floor_event=LOCAL epoch=" : "floor_event=SENT epoch=") +
               std::to_string(view.floorEpoch));
}
void ordinaryFloorDeparture() {
    integrationCallback("_IsaacLanOrdinaryFloorDeparture");
}
void prepareEnding() {
    view.playingEnding = true;
    input::reset();
    view.pendingHalf = false;
}
bool beginEnding(unsigned ending, bool completed) {
    if (!view.gated || !session || !session->isHost() || session->phase() != lan::Phase::running ||
        !session->beginEnding(ending, readProgress(), completed))
        return false;
    prepareEnding();
    if (logger)
        logger("ending_event=SENT id=" + std::to_string(ending) +
               " completed=" + std::to_string(completed));
    return true;
}
void beginRewind(std::span<const std::uint8_t> bytes) {
    if (!view.gated || !session || replica() || session->phase() != lan::Phase::running)
        return;
    auto value = backend::stage();
    value.epoch = ++view.floorEpoch;
    value.animation = 12;
    value.rewind.assign(bytes.begin(), bytes.end());
    session->beginStage(value);
    if (logger)
        logger(std::string(lockstep() ? "hourglass_event=LOCAL epoch="
                                      : "hourglass_event=SENT epoch=") +
               std::to_string(view.floorEpoch) + " bytes=" + std::to_string(bytes.size()));
}
bool requestRoom(const lan::RoomRequest& request) {
    // UI Mods request native transitions from a render callback, while their
    // local room is scoped for drawing. The host validates the source room;
    // snapshot readiness (which excludes scoped rooms) is unrelated here.
    return replica() && session->requestRoom(request);
}
std::uint32_t tick() {
    return currentTick;
}
int localViewSlot() {
    return view.gated && session ? static_cast<int>(session->slot()) : -1;
}
unsigned simulatedPeers() {
    // Restoring saved rooms can precede the first frame. Once simulation starts,
    // use the confirmed roster even while replaying or reconnecting.
    if (view.simulatedPeers)
        return view.simulatedPeers;
    return session ? session->connectedMask() : 0;
}
void requestWindowClose() {
    if (!view.gated || !session)
        return;
    if (view.playingEnding) {
        // Terminal presentation no longer consumes gameplay command frames.
        // Close at the native boundary, without saving a finished/dead run.
        authorizedExit = true;
        rooms::requestExit(false);
    } else if (session->phase() == lan::Phase::running)
        session->command(session->isHost() ? lan::Command::saveExit : lan::Command::leave);
    else {
        authorizedExit = true;
        rooms::requestExit(session->isHost());
    }
}
void abort(const std::string& error) {
    fail(error);
}
void roomEntered(int door) {
    if (!replica())
        integrationCallback("_IsaacLanRoomEntered", door);
}
void roomLeaving() {
    if (!replica())
        integrationCallback("_IsaacLanRoomLeaving");
}
namespace {
bool floorSaveDue() {
    const bool completed = rooms::takeFloorChange();
    const bool first = std::exchange(view.firstFloor, false);
    if ((!completed && !first) || session->settings().rules.transient)
        return false;
    const auto stage = backend::stage();
    const auto floor = std::pair{stage.level, stage.type};
    // A same-floor hourglass also rebuilds room contexts. It is not a floor entry.
    const bool due = first || view.autosaveFloor != floor;
    view.autosaveFloor = floor;
    return due;
}
void updateCheckpoints() {
    const bool floorSave = floorSaveDue(), rejoin = session->checkpointNeeded();
    if (!floorSave && !rejoin)
        return;
    bool publishingRejoin = rejoin;
    try {
        const auto began = InputClock::now();
        const auto checkpoint = captureCheckpoint();
        const auto captured = InputClock::now();
        if (rejoin) {
            auto settings = checkpoint.settings;
            settings.snapshot = checkpoint.encode();
            if (logger)
                logger("checkpoint_capture bytes=" + std::to_string(settings.snapshot.size()) +
                       " capture_ms=" +
                       std::to_string(
                           std::chrono::duration<double, std::milli>(captured - began).count()) +
                       " archive_ms=" +
                       std::to_string(
                           std::chrono::duration<double, std::milli>(InputClock::now() - captured)
                               .count()));
            if (!session->checkpoint(settings, nextTick))
                throw std::runtime_error("Cannot publish current-floor checkpoint");
            publishingRejoin = false;
        }
        if (floorSave) {
            const auto bytes =
                SessionStore(archivePath()).writeFloor(checkpoint.encodeForStorage());
            if (logger)
                logger("floor_save=COMPLETE stage=" + std::to_string(view.autosaveFloor->first) +
                       " bytes=" + std::to_string(bytes));
        }
    } catch (const std::exception& error) {
        if (publishingRejoin)
            throw;
        if (logger)
            logger("floor_save=FAILED " + std::string(error.what()));
    }
}
std::uint64_t lockstepDigest() {
    if (currentTick % lan::Lockstep::checkPeriod || !rooms::stateReady())
        return 0;
    const int top = lua.getTop(state);
    if (lua.getGlobal(state, "_IsaacLanLockstepDigest") != 6 ||
        lua.pcall(state, 0, 2, 0, 0, nullptr)) {
        const auto reason = lua.toString(state, -1, nullptr);
        std::string error = reason ? reason : "Missing lockstep digest";
        lua.setTop(state, top);
        throw std::runtime_error(error);
    }
    std::size_t size = 0;
    const auto details = lua.toString(state, -1, nullptr);
    std::string detail = details ? details : "";
    const auto data = lua.toString(state, -2, &size);
    const auto hash = lan::snapshotHash({reinterpret_cast<const std::uint8_t*>(data), size});
    lua.setTop(state, top);
    if (!size)
        throw std::runtime_error("Empty lockstep digest");
    if (logger) {
        // Each run log is independently readable. Unchanged inventories
        // refer to the last complete record, including room and actor keys.
        const bool changed = detail != view.lockstepInventory;
        if (changed)
            view.lockstepInventory = std::move(detail);
        logger("lockstep_check tick=" + std::to_string(currentTick) +
               " digest=" + std::to_string(hash) +
               (changed ? " inventory=full " + view.lockstepInventory : " inventory=same"));
    }
    return hash;
}
} // namespace
void halfStep(const std::function<void()>& update) {
    if (view.gated)
        input::finishUpdate();
    if (lockstep() && (view.pendingHalf || view.playingCinematic))
        backend::withSimulationRandom(stepSeed(currentTick, RandomPhase::half), update);
    else
        update();
    // Never publish or check a partially completed update.
    if (!view.gated || !view.pendingHalf || view.playingEnding)
        return;
    view.pendingHalf = false;
    if (lockstep()) {
        try {
            session->completed(currentTick, lockstepDigest());
            if (session->phase() == lan::Phase::running && rooms::stateReady()) {
                if (session->isHost())
                    updateCheckpoints();
                integrationCallback("_IsaacLanViewCommitted");
            }
            session->poll();
        } catch (const std::exception& error) {
            fail(error.what());
        }
        return;
    }
    if (session)
        session->completed(currentTick);
    if (session && session->isHost() && session->phase() == lan::Phase::running &&
        rooms::stateReady()) {
        try {
            updateCheckpoints();
            integrationCallback("_IsaacLanViewCommitted");
            publishState();
        } catch (const std::exception& error) {
            fail(error.what());
        }
    } else if (rooms::stateReady())
        publishState();
}
bool bind(lua_State* L, HMODULE module, isaac::lua::Version version) {
    if (!lua.load(module, {isaac::lua::Symbol::pushClosure, isaac::lua::Symbol::setField,
                           isaac::lua::Symbol::createTable, isaac::lua::Symbol::pushInteger,
                           isaac::lua::Symbol::pushBoolean, isaac::lua::Symbol::pushString,
                           isaac::lua::Symbol::pushLString, isaac::lua::Symbol::checkInteger,
                           isaac::lua::Symbol::checkString, isaac::lua::Symbol::toString,
                           isaac::lua::Symbol::getTop,      isaac::lua::Symbol::getGlobal,
                           isaac::lua::Symbol::setTop,      isaac::lua::Symbol::pushValue,
                           isaac::lua::Symbol::type,        isaac::lua::Symbol::ref,
                           isaac::lua::Symbol::unref,       isaac::lua::Symbol::rawGetI,
                           isaac::lua::Symbol::rawSetI,     isaac::lua::Symbol::pcall,
                           isaac::lua::Symbol::toBoolean,   isaac::lua::Symbol::toInteger}))
        return false;
    luaVersion = version;
    auto function = [&](const char* name, LuaFunction fn) {
        lua.pushClosure(L, fn, 0);
        lua.setField(L, -2, name);
    };
    challengeCatalog.clear();
    function("api_register_challenge", registerChallenge);
    function("api_remove_challenge", removeChallenge);
    function("api_info", integrationInfo);
    function("api_send", integrationSend);
    function("api_receive", integrationReceive);
    function("chat_send", communicationSend);
    function("chat_receive", communicationReceive);
    function("chat_execute", executeChatCommand);
    function("lockstep_console", validLockstepConsole);
    function("lockstep_schedule", scheduleAction);
    function("net_steam", steamAction);
    function("net_steam_list", steamList);
    function("net_host", host);
    function("net_join", join);
    function("net_poll", poll);
    lua.pushInteger(L, lan::maxPlayers);
    lua.setField(L, -2, "max_players");
    function("net_phases", phaseValues);
    function("net_commands", commandValues);
    function("net_challenges", challengeList);
    function("net_characters", characterList);
    function("net_room_options", roomOptionDefinitions);
    function("net_configure_options", configureRoomOptions);
    function("pause_menu_state", pauseMenuState);
    function("net_challenge", selectChallenge);
    function("net_finish_challenge", finishChallenge);
    function("net_start", start);
    function("net_bots", configureBots);
    function("net_choose", choose);
    function("net_choose_random", chooseRandom);
    function("net_engine_start", startEngine);
    function("net_gate", gate);
    function("net_close", close);
    function("net_reconnect", reconnect);
    function("net_leave", leave);
    function("net_fail", bridgeFailure);
    function("net_progress", progressState);
    function("progress_values", progressValues);
    function("net_resume", resumeSession);
    function("net_restore_rooms", restoreRooms);
    function("net_saved_info", savedInfo);
    function("net_retry_save", retrySavedArchive);
    function("net_lifecycle_send", lifecycleSend);
    function("net_lifecycle_receive", lifecycleReceive);
    function("net_restart", restartSession);
    function("net_restart_request", takeRestartRequest);
    function("net_command", sharedCommand);
    function("net_floor_epoch", epoch);
    return true;
}
} // namespace isaac::runtime
