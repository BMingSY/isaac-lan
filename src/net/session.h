#pragma once
#include "net/protocol.h"
#include "net/compatibility.h"
#include "net/player_roster.h"
#include "core/mod_manifest.h"
#include <memory>
#include <optional>

namespace isaac::lan {
class DatagramRoute;
struct TransportResources {
    std::size_t connections = 0, queuedBytes = 0, receiveCapacity = 0, worldBytes = 0;
    std::size_t cachedWorldBytes = 0, inFlightBytes = 0, inFlightStates = 0;
    std::size_t deliveryWindow = 0;
    std::uint64_t oldestWorldMs = 0, coalescedInputs = 0;
    std::uint64_t worldSnapshots = 0, deltaSnapshots = 0, rawWorldBytes = 0, wireWorldBytes = 0,
                  fullWorldBytes = 0, comparedWorldBytes = 0;
};
// Main-thread session coordinator. Socket/byte workers exchange owned values;
// no worker invokes Lua or touches game objects. ENet owns channel delivery on both transports.
class Session {
    struct Impl;
    std::unique_ptr<Impl> impl;
    std::vector<std::unique_ptr<Impl>> retiring;

  public:
    using Observer = void (*)(std::string_view, double);
    explicit Session(std::string version, void (*logger)(const std::string&) = nullptr,
                     Observer observer = nullptr, bool debugLogs = false,
                     ModManifest manifest = {});
    ~Session();
    Session(const Session&) = delete;
    Session& operator=(const Session&) = delete;
    bool host(std::uint16_t port, const std::string& fingerprint, const std::string& mods = {},
              const LobbyAccess& access = {}, std::shared_ptr<DatagramRoute> route = {},
              const std::string& identity = {}, SyncMode mode = SyncMode::state);
    bool join(const std::string& address, std::uint16_t port, const std::string& fingerprint,
              const std::string& identity = {}, const std::string& mods = {},
              const LobbyAccess& access = {}, std::shared_ptr<DatagramRoute> route = {});
    bool reconnect();
    bool resumeLockstep();
    bool replaying() const;
    std::pair<std::uint32_t, std::uint32_t> replayProgress() const;
    bool catchUpDue() const;
    std::uint32_t inputTick() const;
    bool needsLockstepRestore() const;
    void restoreLockstep();
    const std::shared_ptr<DatagramRoute>& route() const;
    std::span<const std::string> accountSeats() const;
    PlayerRoster playerRoster() const;
    void poll();
    void close();
    void finish();
    // Called after a completed run exits locally. Keep the room until every
    // connected participant has finished its native ending/exit boundary.
    bool returnToLobby();
    void abort(const std::string& reason);
    enum class StartResult {
        started,
        unavailable,
        originalHost,
        originalParty,
        steamRequired,
        directRequired,
        characterUnavailable,
        modsRequired,
        waitingForParty,
    };
    struct SavedLobby {
        SyncMode mode;
        unsigned players;
    };
    StartResult tryStart(const Start& settings, const std::optional<PlayerRoster>& savedRoster,
                         std::optional<SavedLobby> savedLobby = {});
    bool start(const Start& settings, const std::optional<PlayerRoster>& savedRoster = {}) {
        return tryStart(settings, savedRoster) == StartResult::started;
    }
    // Admit waiting guests from a native current-floor save. Loading never
    // stalls the live session; the first live view uses the host's latest room.
    bool checkpoint(const Start& settings, std::uint32_t firstTick);
    // Replace the run while retaining connection identities and seats.
    bool restart(const Start& settings);
    bool takeRestart();
    bool sendLifecycle(unsigned destination, const std::string& bytes);
    std::optional<IntegrationMessage> takeLifecycle();
    bool checkpointNeeded() const;
    bool choose(Choice choice);
    bool publishChoicePreview(std::uint16_t character, std::uint32_t preview);
    bool configureRules(const RunRules& rules);
    bool rulesAvailable(const RunRules& rules) const;
    const LobbyAccess& localAccess() const;
    const std::array<LobbyAccess, maxPlayers>& access() const;
    const RunRules& rules() const;
    bool command(Command command);
    const std::array<Choice, maxPlayers>& choices() const;
    bool submit(std::uint32_t tick, const InputFrame& input, std::optional<InputRoom> room = {});
    bool lockstep() const;
    bool canReconnect() const;
    bool transportLost() const;
    // The native exit transaction protects the local save until it completes.
    // Only then can a seat join the shared checkpoint restart.
    bool saveLockstepCheckpoint(Start settings);
    void lockstepAtMenu();
    bool inputDue() const;
    // State mode coalesces remote samples. Lockstep consumes one per seat in order.
    bool scheduleAction(std::string_view action);
    using SupplyInputs = void (*)(Frame&);
    std::optional<Frame> take(bool stable = true, SupplyInputs supply = nullptr);
    bool ready();
    bool publish(unsigned slot, WorldState state);
    bool captureRequested(unsigned slot) const;
    bool motionRequested(unsigned slot) const;
    bool publishMotion(unsigned slot, WorldMotion sample);
    std::unique_ptr<WorldMotion> takeMotion(const WorldState& applied);
    WorldCaptureBudget captureBudget(unsigned slot) const;
    bool hasPendingState(std::uint32_t epoch) const;
    std::optional<WorldState> takeState();
    std::unique_ptr<WorldDetail> takeDetail(const WorldState& applied);
    bool beginStage(const Stage&);
    std::optional<Stage> takeStage();
    bool cinematicReady();
    bool cinematicActive() const;
    bool beginEnding(unsigned ending, const Progress& progress = {}, bool completed = false);
    std::optional<Ending> takeEnding();
    bool requestRoom(const RoomRequest&);
    std::array<std::optional<RoomRequest>, maxPlayers> takeRoomRequests();
    bool sendIntegration(unsigned destination, const std::string& bytes);
    std::optional<IntegrationMessage> takeIntegration();
    bool sendCommunication(unsigned destination, const std::string& bytes);
    std::optional<IntegrationMessage> takeCommunication();
    const std::string& runId() const;
    std::uint32_t worldEpoch() const;
    void applied(std::uint32_t tick);
    std::array<std::uint32_t, maxPlayers> inputSequences() const;
    const std::array<int, maxPlayers>& latency() const;
    // HUD readings expire independently of the RTT retained for prediction.
    int networkLatency(unsigned slot) const;
    int syncLatency(unsigned slot) const;
    void recordSyncLatency(double milliseconds);
    void completed(std::uint32_t tick, std::uint64_t digest = 0);
    const std::string& identity() const;
    Phase phase() const;
    unsigned slot() const;
    unsigned players() const;
    unsigned connectedMask() const;
    unsigned botCount() const;
    unsigned botMask() const;
    // Active gameplay seats excluding temporary stand-ins for absent humans.
    unsigned partyMask() const {
        return connectedMask() | botMask();
    }
    bool configureBots(std::span<const std::uint16_t> characters);
    bool isHost() const;
    ModStatus modStatus() const;
    const std::optional<ModDifference>& modFailure() const;
    const std::string& error() const;
    const std::optional<CompatibilityFailure>& compatibilityFailure() const;
    const Start& settings() const;
    std::optional<std::uint32_t> verifiedTick() const;
    std::uint16_t port() const;
    TransportResources resources() const;
};
} // namespace isaac::lan
