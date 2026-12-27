#pragma once
#include "runtime/session_archive.h"
#include "runtime/pending_archive.h"
#include "runtime/progression.h"
#include <optional>
#include <chrono>
#include <iterator>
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
// Only a transport loss can extend an automatic LAN return, including
// during the load before the replica commits its first view.
// Never spend this budget on an incompatible lobby or a failed game restore.
struct LanRejoin {
    using Clock = std::chrono::steady_clock;
    static constexpr std::chrono::milliseconds firstDelay{250};
    static constexpr std::chrono::seconds backoff[]{std::chrono::seconds{1},
                                                    std::chrono::seconds{3}};
    unsigned retries = std::size(backoff);
    std::optional<Clock::time_point> due;
    void begin(Clock::time_point now, bool automatic) {
        retries = automatic ? 0 : std::size(backoff);
        due = automatic ? now + firstDelay : now;
    }
    void retry(Clock::time_point now, bool lost) {
        if (lost && !due && retries < std::size(backoff))
            due = now + backoff[retries++];
    }
    void onExit(Clock::time_point now, bool start, bool interrupted) {
        if (start)
            begin(now, true);
        else if (interrupted)
            retry(now, true);
        else
            *this = {};
    }
};
struct LaunchState {
    bool requested = false, resume = false, promptsPending = false;
};
// View caches end at close; personal-save protection outlives MC_PRE_GAME_EXIT.
struct SessionView {
    bool gated = false, pendingHalf = false, repairing = false;
    bool committedSinceRender = false;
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
    // Same-machine diagnostics only. Never transmitted or used for simulation.
    struct ViewTiming {
        std::uint32_t tick;
        std::chrono::steady_clock::time_point begin, end;
    };
    std::optional<ViewTiming> timing;
    std::optional<unsigned> pendingChallengeFinish;
    std::string lockstepInventory;
    void stop() {
        gated = pendingHalf = repairing = playingEnding = playingCinematic = cinematicReady = false;
        committedSinceRender = false;
        simulatedPeers = 0;
        pendingChallengeFinish.reset();
        lockstepInventory.clear();
        firstFloor = false;
        autosaveFloor.reset();
    }
    void clearSnapshots() {
        simulatedPeers = 0;
        repairing = false;
        committedSinceRender = false;
        timing.reset();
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
