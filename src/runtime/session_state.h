#pragma once
#include "runtime/session_archive.h"
#include "runtime/pending_archive.h"
#include "runtime/progression.h"
#include <optional>
#include <chrono>
#include <utility>
namespace isaac::runtime {
struct RestartState {
    bool requested = false, exiting = false, heldVoted = false;
    std::optional<std::chrono::steady_clock::time_point> heldAt;
    void close(bool preserveConnection) {
        requested = false;
        if (!preserveConnection)
            *this = {};
    }
};
struct LaunchState {
    bool requested = false, resume = false, promptsPending = false;
};
// View caches end at close; personal-save protection outlives MC_PRE_GAME_EXIT.
struct SessionView {
    bool gated = false, pendingHalf = false;
    bool playingEnding = false, playingCinematic = false, cinematicReady = false;
    unsigned simulatedPeers = 0;
    unsigned recipients(unsigned actors, unsigned ready) const {
        return simulatedPeers & actors & ready;
    }
    std::uint32_t floorEpoch = 0;
    std::uint32_t simulationSeed = 0;
    bool firstFloor = false;
    std::optional<std::pair<std::uint8_t, std::uint8_t>> autosaveFloor;
    std::optional<lan::WorldState> authoritative, replicaPending;
    std::optional<unsigned> pendingChallengeFinish;
    std::string lockstepInventory;
    void stop() {
        gated = pendingHalf = playingEnding = playingCinematic = cinematicReady = false;
        simulatedPeers = 0;
        pendingChallengeFinish.reset();
        lockstepInventory.clear();
        firstFloor = false;
        autosaveFloor.reset();
    }
    void clearSnapshots() {
        simulatedPeers = 0;
        authoritative.reset();
        replicaPending.reset();
        floorEpoch = simulationSeed = 0;
    }
};
struct SavedRun {
    PendingArchive pendingArchive;
    std::string saveError;
    bool networkRun = false, soloContinueAvailable = false;
    bool exitingHost = false, exitingTransient = false;
    std::vector<std::uint8_t> soloState;
    std::optional<std::uint32_t> soloDiskChecksum;
    std::optional<lan::Archive> exitingArchive, resumingArchive;
    std::optional<lan::Progress> localProgress, commonProgress;
    lan::ProgressAwards earnedProgress;
    lan::PersonalCompletion personalCompletion;
};
} // namespace isaac::runtime
