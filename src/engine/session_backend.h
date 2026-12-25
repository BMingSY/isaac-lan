#pragma once
#include "compat/game_ids.h"
#include "net/protocol.h"
#include <functional>
#include <optional>
#include <string_view>

namespace isaac::engine::session {
// Original calls are synchronous and may not be retained by a callback.
using Call = std::function<void()>;
struct Callbacks {
    void (*save)(const Call&);
    bool (*protectsSoloSave)();
    void (*saveRerun)(const Call&);
    void (*serializeProgress)(const Call&);
    void (*executeStart)(const Call&);
    void (*start)(const Call&);
    void (*update)(const Call&);
    void (*consoleUpdate)(const Call&);
    void (*consoleCommand)(std::string_view, const Call&);
    void (*controls)(const Call&);
    void (*executeMenu)(const Call&);
    bool (*restartRequest)(bool held);
    void (*completionAward)(unsigned slot, unsigned counter, unsigned achievement);
    bool (*isolatingProgress)();
    bool (*largeFloor)();
    bool (*deleteThis)();
    unsigned (*rewardChallenge)();
    bool (*ownsSteamLobby)(std::uint64_t);
};
bool install(std::uintptr_t image, const Callbacks& callbacks);
bool clearFileSelectSteamInvite(std::uint64_t lobby);
// Main-thread only. Restore the native global stream even if the step throws.
void withSimulationRandom(std::uint32_t seed, const Call& step);
bool managerReady();
bool gameReady();
bool continueAvailable();
void continueAvailable(bool value);
std::optional<std::uint32_t> soloDiskChecksum();
void restoreSoloDiskChecksum(std::optional<std::uint32_t> value);
unsigned saveSlot();
void captureSave();
void suppressDelete();
void clearSave();
lan::Progress readProgress();
void writeProgress(const lan::Progress& value);
void persistProgress();
std::span<const bool> progressBitCounters();
std::span<const bool> completionAchievements();
unsigned completionBits(unsigned difficulty);
// Commit earned personal flags through the native unlock path, then evaluate
// cumulative unlock conditions against this profile's counters.
void commitProgress(const lan::Progress& previous, const lan::Progress& value);
// Native reconstruction and display callbacks must not earn local progress.
// Direct authority snapshots still writeProgress; destruction restores the flag.
class ProgressReadOnlyScope {
  public:
    ProgressReadOnlyScope();
    ~ProgressReadOnlyScope();
    ProgressReadOnlyScope(const ProgressReadOnlyScope&) = delete;
    ProgressReadOnlyScope& operator=(const ProgressReadOnlyScope&) = delete;

  private:
    bool previous;
};
int pause();
int scene();
bool cinematicFinished();
bool exitRequested();
void cancelExit();
void resetPause();
void pollConsole();
void hideConsole();
std::string executeConsole(std::string_view command);
void controls();
std::uint32_t parseSeed(std::string_view text);
bool supportsSeedEffect(compat::ids::SeedEffect effect);
bool start(std::uint32_t seed, int character, unsigned difficulty, compat::ids::SeedEffect effect);
void requestContinue();
lan::Stage stage();
void applyStage(const lan::Stage& value);
} // namespace isaac::engine::session
