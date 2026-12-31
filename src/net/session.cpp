#include "net/session.h"
#include "net/lockstep.h"
#include "net/mod_mismatch.h"
#include "net/latency.h"
#include "net/side_channel.h"
#include "net/messages.h"
#include "net/peer.h"
#include "net/host_resolution.h"
#include "net/compression.h"
#include "net/host_address.h"
#include <winsock2.h>
#include <ws2tcpip.h>
#include <bcrypt.h>
#include <algorithm>
#include <chrono>
#include <deque>
#include <map>
#include <atomic>

namespace isaac::lan {
std::string newPlayerIdentity() {
    std::array<unsigned char, 16> bytes{};
    if (BCryptGenRandom(nullptr, bytes.data(), bytes.size(), BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0)
        throw std::runtime_error("Cannot create player identity");
    std::string result;
    for (auto value : bytes) {
        result.push_back("0123456789abcdef"[value >> 4]);
        result.push_back("0123456789abcdef"[value & 15]);
    }
    return result;
}
namespace {
using Clock = std::chrono::steady_clock;
constexpr std::uint8_t cinematicReadyCode = 1, cinematicReleaseCode = 2;
struct ModRejected : std::runtime_error {
    ModRejected() : std::runtime_error("帧同步 Mod 校验失败") {}
};
} // namespace
struct Session::Impl {
    Observer observer = nullptr;
    bool debugLogs = false;
    std::shared_ptr<NetworkIo> io;
    std::unique_ptr<BulkWorker> bulk;
    std::shared_ptr<ByteResult<Stage>> encodingStage, decodingStage;
    std::shared_ptr<ByteResult<std::vector<std::uint8_t>>> decodingCheckpoint;
    BulkWorker& bulkWorker() {
        if (!bulk)
            bulk = std::make_unique<BulkWorker>();
        return *bulk;
    }
    void (*logger)(const std::string&);
    bool winsock = false, hosting = false, connecting = false, localReady = false,
         initialStarted = false;
    Phase state = Phase::idle;
    std::string failure, version, fingerprint, identity, mods, hostIP;
    bool transportLost = false;
    std::optional<CompatibilityFailure> compatibilityFailure;
    std::shared_ptr<HostResolution> resolving;
    std::shared_ptr<DatagramRoute> route;
    std::vector<ENetAddress> hostAddresses;
    std::size_t nextHostAddress = 0;
    Clock::time_point joinAt, connectUntil;
    static constexpr auto joinTimeout = std::chrono::seconds(10);
    static constexpr auto addressTimeout = std::chrono::seconds(2);
    ModStatus modAdvisory;
    ModManifest manifest;
    ModMismatch mismatch;
    std::optional<ModDifference> modFailure;
    std::optional<Lockstep> lockstep;
    bool lobbyDirty = false, choicesRequired = false;
    std::array<std::string, maxPlayers> identities;
    LobbyAccess localAccess;
    std::array<LobbyAccess, maxPlayers> access;
    unsigned localSlot = 0, playerCount = 1, humanCount = 1, activeMask = 1;
    // Human seats precede host-controlled seats. Only humans own connections.
    std::vector<std::uint16_t> botCharacters;
    std::uint16_t boundPort = 0;
    std::shared_ptr<ListenerPipe> listener;
    std::array<std::unique_ptr<Peer>, maxPlayers> peers;
    std::vector<std::unique_ptr<Peer>> incoming;
    Start startSettings;
    RunRules runRules;
    std::uint32_t rulesRevision = 0;
    std::array<Choice, maxPlayers> choices{};
    std::optional<std::pair<std::uint32_t, Choice>> publishedPreview;
    std::array<Command, maxPlayers> commands{};
    std::array<InputFrame, maxPlayers> latest{};
    std::array<std::optional<InputRoom>, maxPlayers> inputRooms{};
    std::array<std::uint32_t, maxPlayers> sequences{};
    std::array<int, maxPlayers> latency = [] {
        std::array<int, maxPlayers> result;
        result.fill(-1);
        result.front() = 0;
        return result;
    }();
    std::array<LatencySample, maxPlayers> networkLatency{}, syncLatency{};
    Clock::time_point latencyAt = Clock::now() - std::chrono::seconds(1);
    std::uint32_t nextInput = 0, nextConsume = 0, committed = 0;
    std::optional<std::uint32_t> consumedLocal, verified;
    std::optional<WorldState> receivedState;
    std::optional<Stage> receivedStage;
    std::optional<std::uint32_t> cinematicEpoch;
    unsigned cinematicReadyMask = 0;
    std::optional<unsigned> ending;
    bool endingCompleted = false;
    std::optional<Ending> receivedEnding;
    std::array<std::optional<RoomRequest>, maxPlayers> roomRequests{};
    std::string integrationRun;
    std::uint32_t integrationEpoch = 0;
    SideChannel integration, communication, lifecycle;
    bool restartPending = false;
    unsigned returnedMask = 0;
    std::size_t snapshotSize = 0;
    std::uint32_t takenWorldEpoch = 0;
    std::uint64_t worldSnapshots = 0, deltaSnapshots = 0, rawWorldBytes = 0, wireWorldBytes = 0,
                  fullWorldBytes = 0, comparedWorldBytes = 0;
    std::uint64_t snapshotChecksum = 0;
    Clock::time_point progress = Clock::now(), checkpointAt = Clock::now();

    explicit Impl(std::string modVersion, void (*log)(const std::string&),
                  Observer observe = nullptr, bool debug = false)
        : observer(observe), debugLogs(debug), logger(log), version(std::move(modVersion)) {
        WSADATA data{};
        winsock = WSAStartup(MAKEWORD(2, 2), &data) == 0;
        if (winsock) {
            try {
                io = std::make_shared<NetworkIo>();
            } catch (...) {
                WSACleanup();
                throw;
            }
        }
    }
    ~Impl() {
        shutdown();
        bulk.reset();
        io.reset();
        if (winsock)
            WSACleanup();
    }
    void setLocalIdentity(const std::string& localId) {
        identity = route             ? accountIdentity(route->localAccount())
                   : localId.empty() ? newPlayerIdentity()
                                     : localId;
        if (!validPlayerIdentity(identity))
            throw std::runtime_error("Invalid player identity");
    }
    void shutdown() {
        encodingStage.reset();
        decodingStage.reset();
        decodingCheckpoint.reset();
        // A DNS worker owns its result and its own Winsock reference. Closing
        // a session never waits for DNS or lets that worker touch a new one.
        resolving.reset();
        hostAddresses.clear();
        if (listener) {
            listener->closing.store(true, std::memory_order_release);
            listener.reset();
            io->signal();
        }
        for (auto& peer : peers)
            retirePeer(peer);
        incoming.clear();
        integration = {};
        communication = {};
        lifecycle = {};
        if (bulk)
            bulk->stop();
        if (io)
            io->stop();
    }
    bool workersFinished() const {
        return (!io || io->finished()) && (!bulk || bulk->finished());
    }
    void retirePeer(std::unique_ptr<Peer>& peer) {
        if (peer && peer->pipe) {
            const auto& totals = peer->pipe->world;
            worldSnapshots += totals.snapshots.load();
            deltaSnapshots += totals.deltas.load();
            rawWorldBytes += totals.raw.load();
            wireWorldBytes += totals.wire.load();
            fullWorldBytes += totals.full.load();
            comparedWorldBytes += totals.compared.load();
        }
        peer.reset();
    }
    void resetRun() {
        publishedPreview.reset();
        encodingStage.reset();
        decodingStage.reset();
        decodingCheckpoint.reset();
        returnedMask = 0;
        restartPending = false;
        localReady = initialStarted = false;
        nextInput = nextConsume = committed = 0;
        if (lockstep)
            lockstep.emplace();
        consumedLocal.reset();
        verified.reset();
        latest = {};
        inputRooms = {};
        sequences = {};
        syncLatency = {};
        commands = {};
        roomRequests = {};
        receivedState.reset();
        receivedStage.reset();
        cinematicEpoch.reset();
        cinematicReadyMask = 0;
        ending.reset();
        endingCompleted = false;
        receivedEnding.reset();
        integration = {};
        communication = {};
        lifecycle = {};
        takenWorldEpoch = integrationEpoch;
        for (auto& p : peers)
            if (p) {
                p->ready = p->hasInput = false;
                p->inputSequence = 0;
                p->inputEvents = {};
                p->acknowledged.reset();
                p->resetWorldCache(integrationEpoch);
                p->sendingStage.reset();
                p->floorAfterLoad.reset();
                p->cinematicAfterLoad.reset();
                p->checkpoint.reset();
                p->preparingCheckpoint.reset();
                p->loadingAt = Clock::now();
            }
        progress = Clock::now();
    }
    void connectNextAddress() {
        peers[0].reset();
        while (nextHostAddress < hostAddresses.size()) {
            const auto& address = hostAddresses[nextHostAddress++];
            try {
                peers[0] = std::make_unique<Peer>(
                    io, io->connectDatagram(address, {version, fingerprint}, route));
                connecting = true;
                const auto now = Clock::now();
                const auto candidates = hostAddresses.size() - nextHostAddress + 1;
                connectUntil = now + std::min<Clock::duration>(addressTimeout,
                                                               (joinTimeout - (now - joinAt)) /
                                                                   static_cast<int>(candidates));
                return;
            } catch (const std::runtime_error&) {
                if (nextHostAddress == hostAddresses.size())
                    throw;
            }
        }
        throw ConnectionLost("Cannot connect to host");
    }
    void fail(const std::string& reason, bool disconnected = false) {
        if (state == Phase::failed)
            return;
        if (!hosting && peers[0] &&
            peers[0]->pipe->state.load(std::memory_order_acquire) == ConnectionPipe::failed)
            compatibilityFailure = peers[0]->pipe->compatibilityFailure;
        transportLost = disconnected && !compatibilityFailure && !modFailure;
        failure = reason;
        state = Phase::failed;
        if (logger)
            logger("network_failure=" + reason);
        if (lockstep)
            lockstep->reconnectable = disconnected;
        Writer w(lockstep && disconnected ? Message::goodbye : Message::error);
        if (!lockstep || !disconnected)
            w.string(reason.substr(0, 240));
        for (auto& p : peers)
            if (p) {
                try {
                    p->sendMessage(w);
                    p->flush();
                } catch (...) {
                }
            }
        shutdown();
    }
    void broadcast(const Writer& w) {
        for (auto& p : peers)
            if (p && p->accepted)
                p->sendMessage(w);
    }
    bool sendSideChannel(Message type, SideChannel& channel, std::size_t limit,
                         unsigned destination, const std::string& bytes) {
        const bool chat = type == Message::communication;
        if (destination >= humanCount || bytes.empty() || bytes.size() > limit ||
            (state != Phase::lobby && state != Phase::running &&
             !(chat && state == Phase::waiting)))
            return false;
        if (hosting && !destination)
            return channel.enqueue(0, bytes);
        if (!hosting && destination)
            return false;
        auto& peer = peers[hosting ? destination : 0];
        constexpr std::size_t maxSideChannelBacklog = 32768;
        if (!peer || !peer->accepted || peer->queuedBytes() > maxSideChannelBacklog)
            return false;
        Writer w(type);
        w.blob({reinterpret_cast<const std::uint8_t*>(bytes.data()), bytes.size()});
        peer->sendMessage(w);
        return true;
    }
    void measureLatency() {
        const auto now = Clock::now();
        if (!hosting) {
            if (state == Phase::running && localReady && peers[0] &&
                now - latencyAt >= LatencySample::reportInterval) {
                latencyAt = now;
                Writer report(Message::syncLatency);
                report.string(integrationRun);
                report.u32(integrationEpoch);
                syncLatency[localSlot].write(report, now);
                peers[0]->sendMessage(report);
            }
            return;
        }
        for (unsigned slot = 1; slot < maxPlayers; ++slot)
            if (auto& peer = peers[slot]; peer && peer->accepted) {
                if (now - peer->pingAt < std::chrono::seconds(peer->pingPending ? 5 : 1) ||
                    peer->queuedBytes() > 16384)
                    continue;
                Writer ping(Message::ping);
                ping.u32(++peer->pingSequence);
                peer->sendMessage(ping);
                peer->pingAt = now;
                peer->pingPending = true;
            } else {
                latency[slot] = -1;
                networkLatency[slot] = {};
                syncLatency[slot] = {};
            }
        if (now - latencyAt < LatencySample::reportInterval)
            return;
        latencyAt = now;
        Writer info(Message::latency);
        info.string(integrationRun);
        info.u32(integrationEpoch);
        info.u8(activeMask);
        for (unsigned slot = 0; slot < playerCount; ++slot) {
            if (!(activeMask & (1u << slot)))
                continue;
            networkLatency[slot].write(info, now);
            syncLatency[slot].write(info, now);
        }
        broadcast(info);
    }
    void updateMods(bool force = false) {
        ModStatus next;
        std::string_view reference = mods;
        for (unsigned i = 1; i < maxPlayers; ++i) {
            const auto& peer = peers[i];
            if (!peer || !peer->accepted)
                continue;
            if (mods.empty())
                next.unchecked |= 1;
            if (peer->mods.empty())
                next.unchecked |= 1u << i;
            else if (reference.empty())
                reference = peer->mods;
            else if (peer->mods != reference)
                next.different |= 1u << i;
        }
        if (!force && next == modAdvisory)
            return;
        modAdvisory = next;
        Writer w(Message::modStatus);
        w.u8(next.different);
        w.u8(next.unchecked);
        broadcast(w);
    }
    SyncMode mode() const {
        return lockstep ? SyncMode::lockstep : SyncMode::state;
    }
    bool rulesAvailable(const RunRules& rules, bool continuing = false) const {
        if (!localAccess.allowsRules(rules, mode(), continuing))
            return false;
        if (hosting) {
            for (unsigned i = 1; i < maxPlayers; ++i)
                if (peers[i] && peers[i]->accepted &&
                    !access[i].allowsRules(rules, mode(), continuing))
                    return false;
        } else {
            for (unsigned i = 0; i < playerCount; ++i)
                if (!access[i].allowsRules(rules, mode(), continuing))
                    return false;
        }
        return true;
    }
    void swapLobbySeats(unsigned a, unsigned b) {
        std::swap(peers[a], peers[b]);
        std::swap(choices[a], choices[b]);
        std::swap(identities[a], identities[b]);
        std::swap(access[a], access[b]);
        std::swap(latency[a], latency[b]);
        std::swap(networkLatency[a], networkLatency[b]);
        std::swap(syncLatency[a], syncLatency[b]);
        for (auto* channel : {&integration, &communication, &lifecycle}) {
            std::swap(channel->counts[a], channel->counts[b]);
            for (auto& message : channel->queue) {
                if (message.sender == a)
                    message.sender = b;
                else if (message.sender == b)
                    message.sender = a;
            }
        }
    }
    unsigned botMask() const {
        return (1u << playerCount) - (1u << humanCount);
    }
    // The original transport, identities and ready humans survive a saved-room restore.
    // Send the mode on the reliable channel before the roster and checkpoint.
    void restoreLobby(SyncMode target, const RunRules& rules, std::span<const std::uint16_t> bots) {
        if (mode() == target && runRules == rules && std::ranges::equal(botCharacters, bots))
            return;
        if (mode() != target) {
            Writer change(Message::lobbyMode);
            change.u8(static_cast<std::uint8_t>(target));
            if (target == SyncMode::lockstep) {
                change.string(mods);
                lockstep.emplace();
            } else {
                lockstep.reset();
            }
            broadcast(change);
        }
        runRules = rules;
        botCharacters.assign(bots.begin(), bots.end());
        ++rulesRevision;
        choicesRequired = true;
        arrangeLobby();
        lobbyDirty = true;
    }
    void arrangeLobby() {
        unsigned next = 1;
        for (unsigned i = 1; i < maxPlayers; ++i)
            if (peers[i] && peers[i]->accepted) {
                if (i != next)
                    swapLobbySeats(i, next);
                ++next;
            }
        humanCount = next;
        playerCount = humanCount + botCharacters.size();
        activeMask = (1u << humanCount) - 1;
        for (unsigned i = humanCount; i < maxPlayers; ++i) {
            identities[i].clear();
            if (i < playerCount) {
                access[i] = localAccess;
                choices[i] = {botCharacters[i - humanCount], true};
            } else {
                access[i] = {};
                choices[i] = {};
            }
        }
        for (unsigned i = 0; i < playerCount; ++i) {
            auto& choice = choices[i];
            const auto previous = choice.character;
            if (runRules.character != 65535) {
                choice.candidates.clear();
                choice.character = runRules.character;
            } else if (!access[i].allowsChoice(choice) && !access[i].characters.empty()) {
                choice.candidates.clear();
                choice.character = access[i].characters.front();
                choice.ready = false;
            }
            if (choice.character != previous)
                choice.preview = 0;
        }
        const bool allowed = rulesAvailable(runRules);
        for (unsigned i = 0; i < playerCount; ++i)
            if (!allowed || !access[i].allowsChoice(choices[i]))
                choices[i].ready = false;
    }
    void lobby() {
        arrangeLobby();
        for (unsigned i = 1; i < humanCount; ++i) {
            Writer w(Message::lobby);
            w.u8(playerCount);
            w.u8(i);
            w.u8(humanCount);
            w.u32(rulesRevision);
            writeRules(w, runRules);
            for (const auto& value : std::span(access).first(playerCount))
                w.access(value);
            for (unsigned slot = 0; slot < playerCount; ++slot)
                w.choice(choices[slot], access[slot]);
            peers[i]->sendMessage(w);
        }
        lobbyDirty = false;
        updateMods(true);
    }
    void finishInactiveSeats() {
        // A seat still joining has no completed local run. Discard its pending
        // transfer, but retain the identity until the lobby is compacted.
        for (unsigned slot = 1; slot < maxPlayers; ++slot)
            if (peers[slot] && !(activeMask & (1u << slot))) {
                Writer finish(Message::finish);
                finish.u32(committed);
                try {
                    peers[slot]->sendMessage(finish);
                    peers[slot]->flush();
                } catch (...) {
                }
                remove(slot);
            }
        incoming.clear();
    }
    void finishReturn() {
        if (!hosting || state != Phase::returning || (returnedMask & activeMask) != activeMask)
            return;
        finishInactiveSeats();
        resetRun();
        for (unsigned slot = 1; slot < maxPlayers; ++slot)
            if (!peers[slot]) {
                identities[slot].clear();
                access[slot] = {};
                choices[slot] = {};
            }
        ++rulesRevision;
        choicesRequired = true;
        for (auto& choice : choices)
            choice.ready = false;
        for (auto& peer : peers)
            if (peer)
                peer->loadingAt.reset();
        state = Phase::lobby;
        lobbyDirty = true;
        if (logger)
            logger("network_return=LOBBY");
    }
    void setStartSettings(Start value) {
        std::fill(value.characters.begin() + playerCount, value.characters.end(), 0);
        startSettings = std::move(value);
    }
    Writer startMessage(Message type, const Start& value, std::size_t size = 0,
                        std::uint64_t checksum = snapshotHash({})) {
        Writer w(type);
        writeRules(w, value.rules);
        w.string(value.seed);
        w.u8(value.difficulty);
        writeCharacters(w, std::span(value.characters).first(playerCount), humanCount);
        w.progress(value.progress);
        w.string(integrationRun);
        w.u32(lockstep ? lockstep->history.startEpoch : integrationEpoch);
        w.u32(value.firstTick);
        w.u8(value.connected);
        w.u32(size);
        w.u64(checksum);
        return w;
    }
    static Writer cinematicRelease(std::uint32_t epoch) {
        Writer release(Message::cinematic);
        release.u32(epoch);
        release.u8(cinematicReleaseCode);
        return release;
    }
    void finishCinematic() {
        if (!hosting || !cinematicEpoch || (cinematicReadyMask & activeMask) != activeMask)
            return;
        const auto release = cinematicRelease(*cinematicEpoch);
        for (unsigned i = 1; i < playerCount; ++i)
            if (peers[i] && (activeMask & (1u << i)))
                peers[i]->sendMessage(release);
        cinematicEpoch.reset();
        progress = Clock::now();
        for (auto& p : peers)
            if (p)
                p->inputAt = Clock::now();
    }
    void remove(unsigned slot) {
        if (lockstep)
            lockstep->clearSeat(slot);
        activeMask &= ~(1u << slot);
        latest[slot] = {};
        inputRooms[slot].reset();
        commands[slot] = Command::none;
        roomRequests[slot].reset();
        latency[slot] = -1;
        networkLatency[slot] = {};
        syncLatency[slot] = {};
        retirePeer(peers[slot]);
        for (auto* channel : {&integration, &communication, &lifecycle})
            std::erase_if(channel->queue,
                          [slot](const auto& message) { return message.sender == slot; });
        if (state == Phase::lobby) {
            choices[slot] = {};
            identities[slot].clear();
            access[slot] = {};
            lobbyDirty = true;
        }
        if (logger)
            logger("network_departure slot=" + std::to_string(slot));
    }
    void startRun(std::string runId, Start settings) {
        integrationRun = std::move(runId);
        integrationEpoch = 0;
        syncLatency = {};
        integration.queue.clear();
        setStartSettings(std::move(settings));
        startSettings.firstTick = 0;
        activeMask = (1u << humanCount) - 1;
        startSettings.connected = activeMask;
        if (startSettings.snapshot.empty())
            broadcast(startMessage(Message::start, startSettings));
        for (auto& p : peers)
            if (p)
                p->loadingAt = Clock::now();
        if (!startSettings.snapshot.empty()) {
            const auto job = prepareCheckpoint(bulkWorker(), startSettings);
            for (auto& p : peers)
                if (p)
                    p->preparingCheckpoint = job;
        }
        state = Phase::running;
        progress = Clock::now();
    }
    void sendWelcome(Peer& peer, unsigned slot) {
        Writer welcome(lockstep ? Message::lockstepWelcome : Message::welcome);
        welcome.u8(slot);
        if (lockstep)
            welcome.string(mods);
        peer.sendMessage(welcome);
    }
    Writer lockstepWait() const {
        Writer wait(Message::lockstepWait);
        wait.string(integrationRun);
        writeCharacters(wait, std::span(startSettings.characters).first(playerCount), humanCount);
        return wait;
    }
    void recoverLockstep() {
        if (!lockstep || ending)
            return;
        if (state != Phase::waiting || !localReady || !lockstep->checkpoint)
            return;
        for (unsigned i = 1; i < playerCount; ++i)
            if (peers[i] && !peers[i]->waiting)
                return;
        // A native save is not an exact in-memory simulation snapshot. Every
        // participant, including the host, must resume the same archive.
        auto saved = std::move(*lockstep->checkpoint);
        resetRun();
        for (auto& p : peers)
            if (p) {
                p->rejoining = p->waiting = p->loaded = p->checkpointQueued = false;
                p->pipe->checkpointSent.store(0);
            }
        startRun(newPlayerIdentity(), std::move(saved));
        for (unsigned i = 1; i < playerCount; ++i)
            if (!peers[i])
                activeMask &= ~(1u << i);
        if (logger)
            logger("lockstep_recovery=RESTORING");
    }
    void deferReplay(unsigned slot) {
        // A transient run has no shared save to fall back to. Reject just
        // this replay inside the peer's receive/pump exception boundary.
        if (runRules.transient)
            throw std::runtime_error("临时对局无法恢复追帧，请等待下一局");
        auto& p = *peers[slot];
        auto& replay = lockstep->replay[slot];
        if (p.waiting || (replay && replay->fallback && !p.ready))
            return;
        replay.emplace().fallback = true;
        p.rejoining = true;
        p.ready = false;
        p.loadingAt = Clock::now();
        p.sendMessage(lockstepWait());
        if (logger)
            logger("lockstep_replay=WAIT_CLEAR slot=" + std::to_string(slot));
    }
    void beginReplay(unsigned slot, std::uint32_t cursor, bool resume) {
        auto& p = *peers[slot];
        activeMask &= ~(1u << slot);
        commands[slot] = Command::none;
        lockstep->clearSeat(slot);
        if (!lockstep->history.available(cursor, nextConsume)) {
            deferReplay(slot);
            return;
        }
        p.rejoining = true;
        lockstep->replay[slot].emplace(cursor);
        Writer replay(Message::lockstepReplay);
        replay.string(integrationRun);
        writeCharacters(replay, std::span(startSettings.characters).first(playerCount), humanCount);
        replay.u32(cursor);
        replay.u32(nextConsume);
        replay.u8(resume);
        p.sendMessage(replay);
        if (!p.ready) {
            p.loadingAt = Clock::now();
            if (!resume) {
                if (startSettings.snapshot.empty())
                    p.sendMessage(startMessage(Message::start, startSettings));
                else
                    p.preparingCheckpoint = prepareCheckpoint(bulkWorker(), startSettings);
            }
        }
        if (logger)
            logger("lockstep_replay=BEGIN slot=" + std::to_string(slot) +
                   " from=" + std::to_string(cursor) + " next=" + std::to_string(nextConsume));
    }
    void pumpReplay(unsigned slot) {
        auto& p = *peers[slot];
        auto& replay = lockstep->replay[slot];
        if (!p.ready || !replay || replay->fallback || ending || state != Phase::running)
            return;
        if (!lockstep->history.available(replay->sent, nextConsume)) {
            deferReplay(slot);
            return;
        }
        // Only a completed half step can supply a trustworthy digest.
        while (replay->canSend(committed) && p.queuedBytes() < maxSocketQueueBytes / 2) {
            p.sendMessage(lockstep->history.at(replay->sent));
            ++replay->sent;
        }
        if (cinematicEpoch || !replay->caughtUp(nextConsume))
            return;
        const auto verifiedTick = replay->verified - 1;
        Writer live(Message::lockstepLive);
        live.string(integrationRun);
        const auto tick = lockstep->admit(slot, nextConsume);
        live.u32(tick);
        p.sendMessage(live);
        p.rejoining = false;
        if (logger)
            logger("lockstep_replay=LIVE slot=" + std::to_string(slot) +
                   " verified=" + std::to_string(verifiedTick) + " tick=" + std::to_string(tick));
    }
    void replayProgress(unsigned slot, Reader& r) {
        auto& p = *peers[slot];
        const auto run = r.string();
        const auto cursor = r.u32();
        const auto proof = r.u64();
        r.finish();
        auto& replay = lockstep->replay[slot];
        if (state != Phase::running || ending || run != integrationRun || !replay ||
            replay->fallback || !p.ready || cursor <= replay->consumed)
            return;
        p.inputAt = Clock::now();
        replay->acknowledge(cursor, proof, lockstep->history);
        if (replay->fallback)
            deferReplay(slot);
    }
    void receiveReplay(Reader& r) {
        const auto run = r.string();
        decltype(startSettings.characters) characters{};
        unsigned humans;
        const auto count = readCharacters(r, characters, humans);
        const auto cursor = r.u32();
        const auto target = r.u32();
        const auto resume = r.u8();
        r.finish();
        if (cursor > target || !validPlayerIdentity(run) || localSlot >= humans ||
            (resume ? (resume != 1 || state != Phase::running || run != integrationRun ||
                       count != playerCount || humans != humanCount ||
                       characters != startSettings.characters ||
                       cursor != nextConsume + lockstep->buffered())
                    : (state != Phase::lobby || cursor)))
            throw std::runtime_error("Invalid replay origin");
        playerCount = count;
        humanCount = humans;
        startSettings.characters = characters;
        integrationRun = run;
        lockstep->replayTarget = target;
        lockstep->replaying = true;
        if (lockstep->resuming) {
            lockstep->resuming = false;
            Writer ready(Message::ready);
            ready.string(run);
            ready.u32(startSettings.firstTick);
            peers[0]->sendMessage(ready);
        }
        if (logger)
            logger("lockstep_replay=START from=" + std::to_string(cursor));
    }
    void requireMods(const Peer& peer) const {
        if (lockstep && (mods.empty() || peer.mods != mods))
            throw ModRejected{};
    }
    void reject(Peer& peer, const std::exception& error) const {
        try {
            if (dynamic_cast<const ModRejected*>(&error)) {
                ModMismatch::send(manifest, [&](const Writer& w) { peer.sendMessage(w); });
            } else {
                Writer w(Message::error);
                w.string(std::string(error.what()).substr(0, 240));
                peer.sendMessage(w);
            }
            peer.flush();
        } catch (...) {
            // The peer may already be gone. Never fail the other seats.
        }
    }
    void acceptHello(unsigned slot, Reader& r) {
        if (r.u16() != protocolVersion || r.string() != fingerprint)
            throw std::runtime_error("Game, extension or protocol mismatch");
        const auto id = r.string();
        auto& p = *peers[slot];
        p.mods = r.string();
        const auto declaredAccess = r.access();
        r.finish();
        if (!validPlayerIdentity(id) ||
            (p.pipe->remoteAccount && accountIdentity(p.pipe->remoteAccount) != id) ||
            std::find(identities.begin(), identities.end(), id) != identities.end())
            throw std::runtime_error("Invalid or duplicate player identity");
        requireMods(p);
        identities[slot] = id;
        access[slot] = declaredAccess;
        choices[slot] = {};
        p.accepted = true;
        if (!rulesAvailable(runRules)) {
            for (auto& choice : choices)
                choice.ready = false;
            ++rulesRevision;
        }
        sendWelcome(p, slot);
        lobbyDirty = true;
    }
    void engineReady(unsigned slot, Peer& p) {
        if (p.floorAfterLoad) {
            // Recreate the destination locally, even if the original party has
            // already resumed. This peer cannot play or hold up that party yet.
            p.beginStage(*p.floorAfterLoad);
            if (p.floorAfterLoad->cinematic) {
                p.cinematicAfterLoad = p.floorAfterLoad->epoch;
                p.loadingAt = Clock::now();
            }
            p.floorAfterLoad.reset();
        }
        if (p.cinematicAfterLoad)
            return;
        p.ready = true;
        p.loadingAt.reset();
        p.inputAt = Clock::now();
        if (p.rejoining && !lockstep) {
            activeMask |= 1u << slot;
            p.rejoining = false;
            p.waiting = false;
        }
    }
    void message(unsigned slot, Reader& r) {
        const auto type = static_cast<Message>(r.u8());
        auto& p = *peers[slot];
        if (type == Message::modMismatch || mismatch.started()) {
            if (hosting || state != Phase::connecting || p.accepted || type != Message::modMismatch)
                throw std::runtime_error("Unexpected Mod rejection");
            modFailure = mismatch.read(r, manifest);
            if (modFailure) {
                if (mods.empty())
                    modFailure.emplace();
                throw ModRejected{};
            }
            return;
        }
        if ((type == Message::integration || type == Message::communication ||
             type == Message::lifecycle) &&
            p.accepted) {
            const bool chat = type == Message::communication;
            auto bytes = r.blob(chat ? maxCommunicationSize : maxIntegrationSize);
            r.finish();
            if (bytes.empty() || (state != Phase::lobby && state != Phase::running &&
                                  !(chat && state == Phase::waiting)))
                return;
            if (hosting && state == Phase::running && (!chat || lockstep) &&
                (!p.ready || p.waiting || p.rejoining ||
                 (lockstep && !(activeMask & (1u << slot)))))
                return;
            (chat                         ? communication
             : type == Message::lifecycle ? lifecycle
                                          : integration)
                .receive(hosting ? slot : 0, {bytes.begin(), bytes.end()});
            return;
        }
        if (type == Message::ping && !hosting && p.accepted) {
            Writer response(Message::pong);
            response.u32(r.u32());
            p.sendMessage(response);
            return;
        }
        if (type == Message::pong && hosting && p.accepted) {
            const auto sequence = r.u32();
            if (p.pingPending && sequence == p.pingSequence) {
                latency[slot] = static_cast<int>(std::min<std::int64_t>(
                    65534,
                    std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - p.pingAt)
                        .count()));
                p.pingPending = false;
                networkLatency[slot].record(latency[slot]);
                p.minimumLatency = p.pathLatency.observe(latency[slot], Clock::now());
                p.pipe->minimumLatency.store(p.minimumLatency);
            }
            return;
        }
        if (type == Message::latency && !hosting && p.accepted) {
            const auto run = r.string();
            const auto epoch = r.u32();
            const auto members = r.u8();
            if (!(members & 1))
                throw std::runtime_error("Invalid latency roster");
            const auto now = Clock::now();
            for (unsigned i = 0; i < maxPlayers; ++i) {
                if (!(members & (1u << i))) {
                    networkLatency[i] = syncLatency[i] = {};
                    latency[i] = -1;
                    continue;
                }
                networkLatency[i] = LatencySample::read(r, now);
                const auto response = LatencySample::read(r, now);
                if (const auto ms = networkLatency[i].value(now); ms >= 0)
                    latency[i] = ms;
                if (i != localSlot && run == integrationRun && epoch == integrationEpoch)
                    syncLatency[i] = response;
            }
            return;
        }
        if (type == Message::syncLatency && hosting && p.accepted) {
            const auto run = r.string();
            const auto epoch = r.u32();
            const auto response = LatencySample::read(r);
            if (state == Phase::running && p.ready && (activeMask & (1u << slot)) && !ending &&
                !cinematicEpoch && run == integrationRun && epoch == integrationEpoch)
                syncLatency[slot] = response;
            return;
        }
        if (type == Message::error)
            throw std::runtime_error("Peer: " + r.string());
        if (type == Message::goodbye)
            throw ConnectionLost("Peer left the session");
        if (hosting) {
            if (!p.accepted && type == Message::hello && state == Phase::lobby) {
                acceptHello(slot, r);
                return;
            }
            if (!p.accepted)
                throw std::runtime_error("Handshake required");
            if (lockstep && type == Message::lockstepProgress) {
                replayProgress(slot, r);
                return;
            }
            if (lockstep && type == Message::lockstepMismatch) {
                if (r.string() == integrationRun && state == Phase::running && !ending &&
                    lockstep->replay[slot] && p.ready)
                    deferReplay(slot);
                return;
            }
            if (lockstep && type == Message::lockstepAtMenu &&
                (state == Phase::waiting || (state == Phase::running && lockstep->replay[slot] &&
                                             lockstep->replay[slot]->fallback))) {
                if (r.string() != integrationRun)
                    throw std::runtime_error("Stale lockstep recovery");
                p.waiting = true;
                p.loadingAt.reset();
                return;
            }
            if (type == Message::returnLobby) {
                const auto run = r.string();
                if (run == integrationRun && ending && *ending != ending::gameOver &&
                    (state == Phase::running || state == Phase::returning))
                    returnedMask |= 1u << slot;
                return;
            }
            if (type == Message::cinematic && state == Phase::running) {
                const auto epoch = r.u32();
                if (r.u8() != cinematicReadyCode)
                    throw std::runtime_error("Invalid cinematic readiness");
                if (p.cinematicAfterLoad == epoch) {
                    p.cinematicAfterLoad.reset();
                    engineReady(slot, p);
                    if (cinematicEpoch != epoch) {
                        p.sendMessage(cinematicRelease(epoch));
                        return;
                    }
                }
                if (cinematicEpoch != epoch || !(activeMask & (1u << slot)))
                    throw std::runtime_error("Invalid cinematic readiness");
                cinematicReadyMask |= 1u << slot;
                finishCinematic();
                return;
            }
            if (type == Message::choice && state == Phase::lobby) {
                const auto revision = r.u32();
                auto choice = r.choice(access[slot]);
                if (revision != rulesRevision)
                    return; // Choice from the previous lobby rules.
                if (runRules.character != 65535 &&
                    (choice.character != runRules.character || !choice.candidates.empty()))
                    return;
                if (!access[slot].allowsChoice(choice) ||
                    (choice.ready && !rulesAvailable(runRules)))
                    return;
                choices[slot] = std::move(choice);
                choicesRequired = true;
                lobbyDirty = true;
                return;
            }
            if (type == Message::choicePreview) {
                const auto revision = r.u32();
                const auto character = r.u16();
                const auto preview = r.u32();
                if (state == Phase::lobby && revision == rulesRevision &&
                    choices[slot].candidates.empty() && choices[slot].character == character &&
                    choices[slot].preview != preview) {
                    choices[slot].preview = preview;
                    lobbyDirty = true;
                }
                return;
            }
            if (type == Message::loaded && p.checkpoint) {
                if (p.loaded ||
                    p.pipe->checkpointSent.load(std::memory_order_acquire) !=
                        p.checkpoint->wire.size() ||
                    r.u64() != p.checkpoint->checksum)
                    throw std::runtime_error("Invalid checkpoint receipt");
                p.loaded = true;
                p.advancedAt = Clock::now();
                return;
            }
            if (type == Message::ready && state == Phase::running) {
                const auto run = r.string();
                const auto epoch = r.u32();
                if (run != integrationRun)
                    return;
                if (epoch != (p.checkpoint ? p.checkpoint->settings.firstTick
                                           : startSettings.firstTick) ||
                    (p.checkpoint && !p.loaded))
                    throw std::runtime_error("Invalid engine readiness");
                p.checkpoint.reset();
                p.hasInput = false;
                p.inputSequence = 0;
                p.inputEvents = {};
                latest[slot] = {};
                inputRooms[slot].reset();
                // Readiness starts a new input stream after loading/rejoin.
                // A view can precede its first sample; acknowledging the old
                // stream would make prediction reject new inputs until catch-up.
                sequences[slot] = 0;
                syncLatency[slot] = {};
                engineReady(slot, p);
                return;
            }
            if (type == Message::lockstepInput && lockstep) {
                const auto run = r.string();
                const auto sample = readInput(r);
                r.finish();
                // Guests can send ahead until they receive the host's finish message.
                if (run != integrationRun || ending || state == Phase::finishing ||
                    state == Phase::returning || state == Phase::waiting)
                    return;
                if (p.rejoining)
                    return;
                if (!p.ready || state != Phase::running ||
                    (!(activeMask & (1u << slot)) && !lockstep->admitted(slot)))
                    throw std::runtime_error("Unexpected lockstep input");
                if (lockstep->submit(slot, nextConsume, sample))
                    p.inputAt = Clock::now();
                return;
            }
            if (!lockstep && (type == Message::input || type == Message::inputEdges) &&
                (state == Phase::running || state == Phase::finishing ||
                 state == Phase::returning)) {
                const bool accepting = p.ready && !p.waiting && state == Phase::running;
                if (type == Message::inputEdges) {
                    const auto event = readInputEvent(r);
                    r.finish();
                    if (accepting)
                        p.inputEvents.receive(event);
                    return;
                }
                const auto sample = readInput(r);
                const auto count = r.u8();
                if (count > maxRepeatedInputEvents)
                    throw std::runtime_error("Too many repeated input events");
                for (unsigned i = 0; i < count; ++i) {
                    const auto event = readInputEvent(r);
                    if (event.sample.sequence > sample.sequence)
                        throw std::runtime_error("Input event precedes its sample");
                    if (accepting)
                        p.inputEvents.receive(event);
                }
                r.finish();
                if (!accepting)
                    return;
                const auto sequence = sample.sequence;
                const auto& value = sample.input;
                const auto& room = sample.room;
                if (p.hasInput && sequence <= p.inputSequence)
                    return;
                if (value.triggered)
                    throw std::runtime_error("Unreliable input contains one-shot actions");
                p.hasInput = true;
                p.inputSequence = sequence;
                p.inputAt = Clock::now();
                const auto edges = retainedInputEdges(latest[slot], inputRooms[slot], room);
                latest[slot] = value;
                latest[slot].triggered |= edges;
                inputRooms[slot] = room;
                sequences[slot] = sequence;
                return;
            }
            if (type == Message::control && (state == Phase::running || state == Phase::returning ||
                                             (lockstep && state == Phase::waiting))) {
                const auto c = r.u8();
                if (!c || c > static_cast<unsigned>(Command::leave) ||
                    c == static_cast<unsigned>(Command::saveExit))
                    throw std::runtime_error("Unauthorized shared command");
                if (p.ready && state == Phase::running && (activeMask & (1u << slot)))
                    commands[slot] = static_cast<Command>(c);
                return;
            }
            if (!lockstep && type == Message::roomRequest &&
                (state == Phase::running || state == Phase::returning)) {
                RoomRequest value;
                value.stage = r.u8();
                value.type = r.u8();
                value.sourceDimension = r.u8();
                value.dimension = r.u8();
                value.source = static_cast<std::int16_t>(r.u16());
                value.destination = static_cast<std::int16_t>(r.u16());
                const auto teleport = r.u8();
                if (value.stage < 1 || value.stage > 13 || value.type > 5 ||
                    value.sourceDimension > 2 || value.dimension > 2 || value.source < -20 ||
                    value.source >= 169 || value.destination < -20 || value.destination >= 169 ||
                    teleport > 1)
                    throw std::runtime_error("Invalid room command");
                value.teleport = teleport != 0;
                if (p.ready && !p.waiting && !p.rejoining && state == Phase::running)
                    roomRequests[slot] = value;
                return;
            }
            if (type == Message::applied && (state == Phase::running || state == Phase::finishing ||
                                             state == Phase::returning)) {
                const auto epoch = r.u32();
                const auto tick = r.u32();
                if (state == Phase::returning)
                    return;
                // A receipt sent before a reliable floor boundary may arrive
                // after its caches were retired. It cannot establish a new base.
                if (epoch < integrationEpoch)
                    return;
                if (epoch != integrationEpoch)
                    throw std::runtime_error("Invalid state receipt epoch");
                if (tick >= nextConsume || (p.acknowledged && tick <= *p.acknowledged))
                    throw std::runtime_error("Invalid state receipt");
                p.acknowledged = tick;
                p.advancedAt = Clock::now();
                return;
            }
            throw std::runtime_error("Unexpected client message");
        }
        if ((type == Message::welcome || type == Message::lockstepWelcome) &&
            state == Phase::connecting) {
            const auto assigned = r.u8();
            const bool resume = lockstep && lockstep->resuming;
            if (resume && (type != Message::lockstepWelcome || assigned != localSlot))
                throw std::runtime_error("Lockstep resume changed seat");
            localSlot = assigned;
            if (type == Message::lockstepWelcome) {
                if (mods.empty() || mods != r.string()) {
                    modFailure.emplace();
                    throw ModRejected{};
                }
                if (!resume)
                    lockstep.emplace();
            }
            if (!localSlot || localSlot >= maxPlayers)
                throw std::runtime_error("Invalid assigned slot");
            p.accepted = true;
            p.pipe->answerPing.store(true);
            state = resume ? Phase::running : Phase::lobby;
            return;
        }
        if (!p.accepted)
            throw std::runtime_error("Handshake required");
        if (lockstep && type == Message::lockstepReplay) {
            receiveReplay(r);
            return;
        }
        if (lockstep && type == Message::lockstepLive && state == Phase::running &&
            lockstep->replaying) {
            if (r.string() != integrationRun)
                throw std::runtime_error("Stale lockstep handoff");
            nextInput = r.u32();
            r.finish();
            if (nextInput < nextConsume + lockstep->buffered() ||
                nextInput - nextConsume > ReplayCursor::window + Lockstep::checkPeriod)
                throw std::runtime_error("Invalid lockstep handoff");
            lockstep->replaying = false;
            lockstep->canResume = true;
            if (logger)
                logger("lockstep_replay=LIVE tick=" + std::to_string(nextInput));
            return;
        }
        if (lockstep && type == Message::lockstepFrame && state == Phase::running && localReady) {
            lockstep->receive(r, integrationRun, playerCount, botMask(), nextConsume);
            progress = Clock::now();
            return;
        }
        if (type == Message::modStatus) {
            const ModStatus next{r.u8(), r.u8()};
            if ((next.different & 1) || (next.different & next.unchecked))
                throw std::runtime_error("Invalid Mod advisory");
            modAdvisory = next;
            return;
        }
        if (type == Message::finish) {
            r.u32();
            p.finished = true;
            state = Phase::closed;
            return;
        }
        if (type == Message::cinematic && state == Phase::running) {
            const auto epoch = r.u32();
            if (!cinematicEpoch || epoch != *cinematicEpoch || r.u8() != cinematicReleaseCode ||
                !(cinematicReadyMask & (1u << localSlot)))
                throw std::runtime_error("Invalid cinematic release");
            cinematicEpoch.reset();
            progress = Clock::now();
            return;
        }
        if (type == Message::ending && state == Phase::running) {
            const auto value = r.u8();
            const auto completed = r.u8();
            if (value < ending::gameOver || value > ending::lastCinematic || ending ||
                completed > 1 || (completed && (!runRules.id || value == ending::gameOver)))
                throw std::runtime_error("Invalid authoritative ending");
            const auto progress = r.progress();
            if (!progress)
                throw std::runtime_error("Missing ending progression");
            ending = value;
            endingCompleted = completed != 0;
            receivedEnding = Ending{value, *progress, endingCompleted};
            receivedState.reset();
            receivedStage.reset();
            return;
        }
        if (type == Message::lobbyMode && state == Phase::lobby) {
            const auto target = static_cast<SyncMode>(r.u8());
            if (target == SyncMode::lockstep && !lockstep) {
                if (mods.empty() || mods != r.string()) {
                    modFailure.emplace();
                    throw ModRejected{};
                }
                lockstep.emplace();
            } else if (target == SyncMode::state && lockstep) {
                lockstep.reset();
            } else {
                throw std::runtime_error("Unexpected saved room mode");
            }
            return;
        }
        if (type == Message::lobby && (state == Phase::lobby || state == Phase::returning)) {
            if (state == Phase::returning) {
                resetRun();
                p.loadingAt.reset();
                state = Phase::lobby;
            }
            const auto players = r.u8(), seat = r.u8(), humans = r.u8();
            if (humans > players || players > maxPlayers || !seat || seat >= humans)
                throw std::runtime_error("Invalid lobby");
            playerCount = players;
            localSlot = seat;
            humanCount = humans;
            rulesRevision = r.u32();
            runRules = readRules(r);
            for (auto& value : std::span(access).first(playerCount))
                value = r.access();
            for (unsigned slot = 0; slot < playerCount; ++slot)
                choices[slot] = r.choice(access[slot]);
            std::fill(access.begin() + playerCount, access.end(), LobbyAccess{});
            std::fill(choices.begin() + playerCount, choices.end(), Choice{});
            if (access[localSlot] != localAccess)
                throw std::runtime_error("Lobby changed local profile access");
            activeMask = (1u << humanCount) - 1;
            return;
        }
        if (lockstep && type == Message::lockstepWait &&
            (state == Phase::lobby || state == Phase::running)) {
            const auto run = r.string();
            decltype(startSettings.characters) characters{};
            unsigned humans;
            const auto count = readCharacters(r, characters, humans);
            if (!validPlayerIdentity(run) || localSlot >= humans ||
                (state == Phase::running &&
                 (run != integrationRun || count != playerCount || humans != humanCount ||
                  characters != startSettings.characters)))
                throw std::runtime_error("Invalid lockstep recovery roster");
            startSettings.characters = characters;
            integrationRun = run;
            playerCount = count;
            humanCount = humans;
            state = Phase::waiting;
            localReady = false;
            return;
        }
        if (!lockstep && type == Message::waitFloor) {
            playerCount = readCharacters(r, startSettings.characters, humanCount);
            failure = r.string();
            if (localSlot >= humanCount)
                throw std::runtime_error("Invalid waiting roster");
            state = Phase::waiting;
            localReady = false;
            syncLatency = {};
            receivedState.reset();
            return;
        }
        if ((type == Message::start && (state == Phase::lobby || state == Phase::waiting)) ||
            (type == Message::restart && state == Phase::running)) {
            const bool restarting = type == Message::restart;
            const auto previousEpoch = integrationEpoch;
            auto envelope = readStart(r);
            if (envelope.players != playerCount || envelope.humans != humanCount)
                throw std::runtime_error("Start roster does not match the lobby");
            auto value = std::move(envelope.settings);
            if (lockstep && lockstep->replaying && state == Phase::lobby &&
                (envelope.run != integrationRun || value.characters != startSettings.characters))
                throw std::runtime_error("Replay start changed roster");
            if (lockstep && state == Phase::waiting &&
                (!localReady || !envelope.size || envelope.run == integrationRun ||
                 value.characters != startSettings.characters))
                throw std::runtime_error("Invalid lockstep recovery checkpoint");
            integrationRun = std::move(envelope.run);
            integrationEpoch = envelope.epoch;
            if (restarting && integrationEpoch <= previousEpoch)
                throw std::runtime_error("Invalid new run epoch");
            integration.queue.clear();
            snapshotSize = envelope.size;
            snapshotChecksum = envelope.checksum;
            if (value.seed.size() != 8 || value.difficulty > 3 || !(value.connected & 1) ||
                value.connected >= (1u << humanCount) ||
                snapshotSize > maxSnapshotSize + StateCompression::headerSize)
                throw std::runtime_error("Invalid start state");
            if ((lockstep && (value.connected != (1u << humanCount) - 1 || value.firstTick)) ||
                !localAccess.allowsRules(value.rules, mode(), snapshotSize != 0) ||
                !localAccess.allowsCharacter(value.characters[localSlot], snapshotSize != 0) ||
                (value.rules.character != 65535 &&
                 value.characters[localSlot] != value.rules.character) ||
                (value.rules.difficulty != 255 && value.difficulty != value.rules.difficulty))
                throw std::runtime_error("Start is unavailable for the local profile");
            if (state == Phase::lobby && !snapshotSize && !choices[localSlot].candidates.empty() &&
                !choices[localSlot].accepts(value.characters[localSlot]))
                throw std::runtime_error("Start is outside the selected candidates");
            if (lockstep && state == Phase::waiting)
                resetRun();
            if (restarting) {
                if (snapshotSize || value.firstTick || value.rules != runRules ||
                    value.characters != startSettings.characters ||
                    value.difficulty != startSettings.difficulty)
                    throw std::runtime_error("Invalid new run settings");
                resetRun();
                restartPending = true;
            }
            localReady = false;
            syncLatency = {};
            receivedState.reset();
            startSettings = value;
            runRules = value.rules;
            activeMask = value.connected;
            nextConsume = value.firstTick;
            nextInput = 0;
            state = snapshotSize ? Phase::loading : Phase::running;
            checkpointAt = Clock::now();
            progress = Clock::now();
            return;
        }
        throw std::runtime_error("Unexpected host message");
    }
    void receiveBulk(ReceivedBulk value) {
        if (hosting || (lockstep && value.stage))
            throw std::runtime_error("Unexpected bulk transfer");
        receivedState.reset();
        progress = Clock::now();
        if (value.stage) {
            if (state != Phase::running || !localReady)
                throw std::runtime_error("Unexpected floor transfer");
            peers[0]->resetWorldCache();
            if (value.stage->rewind.empty())
                receiveStage(std::move(*value.stage));
            else
                decodingStage = bulkWorker().submit(
                    [stage = std::move(*value.stage)](StateCompression& codec) mutable {
                        stage.rewind = codec.expand(stage.rewind);
                        return stage;
                    });
        } else {
            if (state != Phase::loading || value.checkpoint.size() != snapshotSize ||
                decodingCheckpoint)
                throw std::runtime_error("Unexpected checkpoint transfer");
            decodingCheckpoint =
                restoreCheckpoint(bulkWorker(), std::move(value.checkpoint), snapshotChecksum);
        }
    }
    void receiveStage(Stage value) {
        integrationEpoch = value.epoch;
        syncLatency = {};
        if (value.cinematic) {
            if (cinematicEpoch)
                throw std::runtime_error("Overlapping cinematic transaction");
            cinematicEpoch = value.epoch;
            cinematicReadyMask = 0;
        }
        receivedStage = std::move(value);
    }
    void sendStage(const Stage& encoded) {
        const auto data = std::make_shared<const Stage>(encoded);
        for (unsigned slot = 1; slot < playerCount; ++slot)
            if (auto& p = peers[slot]; p && p->accepted) {
                if (p->rejoining) {
                    p->floorAfterLoad = encoded;
                    continue;
                }
                if (p->ready && !p->waiting)
                    p->sendingStage = data;
            }
    }
    void finishBytes() {
        io->check();
        if (bulk)
            bulk->check();
        if (decodingCheckpoint && decodingCheckpoint->ready()) {
            startSettings.snapshot = decodingCheckpoint->take();
            if (logger)
                logger("checkpoint_received wire=" + std::to_string(snapshotSize) +
                       " raw=" + std::to_string(startSettings.snapshot.size()) + " restore_ms=" +
                       std::to_string(decodingCheckpoint->milliseconds) + " transfer_restore_ms=" +
                       std::to_string(
                           std::chrono::duration<double, std::milli>(Clock::now() - checkpointAt)
                               .count()));
            decodingCheckpoint.reset();
            Writer loaded(Message::loaded);
            loaded.u64(snapshotChecksum);
            peers[0]->sendMessage(loaded);
            state = Phase::running;
            progress = Clock::now();
        }
        if (decodingStage && decodingStage->ready()) {
            receiveStage(decodingStage->take());
            decodingStage.reset();
        }
        if (encodingStage && encodingStage->ready()) {
            sendStage(encodingStage->take());
            encodingStage.reset();
        }
    }
    void offerWorld(Peer& p) {
        // A checkpoint, a floor fence or preceding control data must still
        // enter the worker first, even during a staggered room capture.
        if (!p.pending || encodingStage || p.sendingStage || p.preparingCheckpoint ||
            (p.checkpoint && !p.loaded))
            return;
        p.flush();
        if (!p.outgoing.empty())
            return;
        p.pending->epoch = integrationEpoch;
        p.pipe->publication.publish(std::make_unique<WorldPublication>(
            WorldPublication{p.pipe->generation.load(), std::move(*p.pending)}));
        p.pending.reset();
        io->signal();
    }
    void sendPending() {
        if (!hosting)
            return;
        for (unsigned slot = 1; slot < playerCount; ++slot)
            if (peers[slot]) {
                auto& p = *peers[slot];
                if (p.preparingCheckpoint) {
                    if (!p.preparingCheckpoint->ready())
                        continue;
                    // One immutable compressed result is shared by all recipients.
                    if (p.preparingCheckpoint->error)
                        std::rethrow_exception(p.preparingCheckpoint->error);
                    p.checkpoint = p.preparingCheckpoint->value.value();
                    if (logger)
                        logger("checkpoint_pack slot=" + std::to_string(slot) +
                               " raw=" + std::to_string(p.checkpoint->rawSize) +
                               " wire=" + std::to_string(p.checkpoint->wire.size()) +
                               " ms=" + std::to_string(p.preparingCheckpoint->milliseconds));
                    p.preparingCheckpoint.reset();
                }
                if (p.checkpoint && !p.loaded) {
                    if (!p.checkpointQueued) {
                        auto transfer = std::make_shared<ReliableTransfer>();
                        transfer->checkpoint = p.checkpoint;
                        transfer->header =
                            startMessage(Message::start, p.checkpoint->settings,
                                         p.checkpoint->wire.size(), p.checkpoint->checksum)
                                .bytes;
                        p.checkpointQueued = p.sendTransfer(std::move(transfer));
                    }
                    continue;
                }
                if (!p.ready && !p.cinematicAfterLoad)
                    continue;
                if (p.sendingStage) {
                    auto transfer = std::make_shared<ReliableTransfer>();
                    transfer->stage = p.sendingStage;
                    if (!p.sendTransfer(std::move(transfer)))
                        continue;
                    p.sendingStage.reset();
                }
                offerWorld(p);
            }
    }
    void receiveReturning() {
        for (auto it = incoming.begin(); it != incoming.end();) {
            auto& p = **it;
            std::optional<unsigned> slot;
            std::optional<LobbyAccess> returnedAccess;
            bool rejected = false;
            std::optional<std::uint32_t> resume;
            try {
                if (Clock::now() - p.connectedAt > std::chrono::seconds(10))
                    throw std::runtime_error("Handshake timed out");
                p.receive([&](Reader& r) {
                    const auto type = static_cast<Message>(r.u8());
                    if (slot ||
                        (type != Message::hello &&
                         !(lockstep && type == Message::lockstepResume)) ||
                        r.u16() != protocolVersion || r.string() != fingerprint)
                        throw std::runtime_error("Game, extension or protocol mismatch");
                    const auto id = r.string();
                    p.mods = r.string();
                    const auto declaredAccess = r.access();
                    if (type == Message::lockstepResume) {
                        if (r.string() != integrationRun || state != Phase::running)
                            throw std::runtime_error("Stale lockstep resume");
                        resume = r.u32();
                        if (*resume > nextConsume)
                            throw std::runtime_error("Invalid lockstep cursor");
                    }
                    r.finish();
                    const auto found =
                        std::find(identities.begin() + 1, identities.begin() + humanCount, id);
                    if (!validPlayerIdentity(id) ||
                        (p.pipe->remoteAccount && accountIdentity(p.pipe->remoteAccount) != id) ||
                        found == identities.begin() + humanCount)
                        throw std::runtime_error("Only original players can rejoin");
                    const auto i = static_cast<unsigned>(found - identities.begin());
                    if (peers[i] || (activeMask & (1u << i)))
                        throw std::runtime_error("Player already connected");
                    requireMods(p);
                    if (!declaredAccess.allowsRules(runRules, mode(), true) ||
                        !declaredAccess.allowsCharacter(startSettings.characters[i], true))
                        throw std::runtime_error("Saved seat is unavailable for the local profile");
                    if (lockstep && runRules.transient &&
                        !lockstep->history.available(resume.value_or(0), nextConsume))
                        throw std::runtime_error("临时对局已超出追帧范围，请等待下一局");
                    returnedAccess = declaredAccess;
                    slot = i;
                });
            } catch (const std::exception& e) {
                if (logger)
                    logger("network_rejoin_rejected reason=" + std::string(e.what()));
                reject(p, e);
                rejected = true;
            }
            if (slot && !rejected) {
                access[*slot] = std::move(*returnedAccess);
                peers[*slot] = std::move(*it);
                auto& q = *peers[*slot];
                q.accepted = true;
                sendWelcome(q, *slot);
                if (lockstep) {
                    if (state == Phase::waiting)
                        q.sendMessage(lockstepWait());
                    else
                        beginReplay(*slot, resume.value_or(0), resume.has_value());
                } else {
                    q.waiting = true;
                    Writer wait(Message::waitFloor);
                    writeCharacters(wait, std::span(startSettings.characters).first(playerCount),
                                    humanCount);
                    wait.string("");
                    q.sendMessage(wait);
                }
                updateMods(true);
            }
            if (slot || rejected)
                it = incoming.erase(it);
            else
                ++it;
        }
    }
};
Session::Session(std::string version, void (*logger)(const std::string&), Observer observer,
                 bool debugLogs, ModManifest manifest)
    : impl(std::make_unique<Impl>(std::move(version), logger, observer, debugLogs)) {
    impl->manifest = std::move(manifest);
}
Session::~Session() = default;
bool Session::host(std::uint16_t port, const std::string& fingerprint, const std::string& mods,
                   const LobbyAccess& access, std::shared_ptr<DatagramRoute> route,
                   const std::string& identity, SyncMode mode) {
    if (!impl->winsock || impl->state != Phase::idle ||
        !BuildIdentity{impl->version, fingerprint}.valid() || !access.valid())
        return false;
    try {
        if (mode == SyncMode::lockstep) {
            if (mods.empty())
                throw std::runtime_error("无法核对帧同步 Mod");
            impl->lockstep.emplace();
        }
        impl->route = std::move(route);
        impl->setLocalIdentity(identity);
        impl->identities[0] = impl->identity;
        impl->listener = impl->io->listenDatagram(port, {impl->version, fingerprint}, impl->route);
        impl->boundPort = impl->listener->port;
        impl->hosting = true;
        impl->fingerprint = fingerprint;
        impl->mods = mods;
        impl->localAccess = impl->access[0] = access;
        impl->state = Phase::lobby;
        return true;
    } catch (const std::exception& e) {
        impl->fail(e.what());
        return false;
    }
}
bool Session::join(const std::string& ip, std::uint16_t port, const std::string& fingerprint,
                   const std::string& identity, const std::string& mods, const LobbyAccess& access,
                   std::shared_ptr<DatagramRoute> route) {
    if (!impl->winsock || impl->state != Phase::idle ||
        !BuildIdentity{impl->version, fingerprint}.valid() || !access.valid())
        return false;
    try {
        impl->route = std::move(route);
        impl->setLocalIdentity(identity);
        if (!impl->route && !validHostAddress(ip))
            throw std::runtime_error("Enter a valid IPv4/IPv6 address or host name");
        impl->fingerprint = fingerprint;
        impl->mods = mods;
        impl->localAccess = access;
        impl->hostIP = ip;
        impl->boundPort = port;
        impl->state = Phase::connecting;
        impl->joinAt = Clock::now();
        ENetAddress address{};
        address.port = port;
        const std::string host(unbracketHostAddress(ip));
        if (impl->route) {
            impl->hostAddresses.push_back(accountAddress(impl->route->hostAccount()));
        } else if (enet_address_set_host_ip(&address, host.c_str()) == 0) {
            impl->hostAddresses.push_back(address);
            impl->connectNextAddress();
        } else {
            impl->resolving = resolveHost(host, port);
        }
        return true;
    } catch (const std::exception& e) {
        impl->fail(e.what());
        return false;
    }
}
const std::shared_ptr<DatagramRoute>& Session::route() const {
    return impl->route;
}
std::span<const std::string> Session::accountSeats() const {
    if (!impl->hosting || !impl->route)
        return {};
    return std::span(impl->identities).subspan(1, impl->humanCount - 1);
}
PlayerRoster Session::playerRoster() const {
    if (!impl->hosting)
        return {};
    return {impl->route ? IdentitySource::steamAccount : IdentitySource::localFile,
            {impl->identities.begin(), impl->identities.begin() + impl->humanCount},
            botCount()};
}
bool Session::transportLost() const {
    return impl->state == Phase::failed && impl->transportLost;
}
bool Session::canReconnect() const {
    return !lockstep() || impl->lockstep->reconnectable;
}
bool Session::reconnect() {
    if (!canReconnect())
        return false;
    if (impl->hosting || (impl->state != Phase::failed && impl->state != Phase::closed) ||
        (!impl->route && impl->hostIP.empty()))
        return false;
    std::erase_if(retiring, [](const auto& value) { return value->workersFinished(); });
    constexpr std::size_t maxRetiringConnections = 2;
    if (retiring.size() >= maxRetiringConnections)
        return false;
    const auto ip = impl->hostIP, identity = impl->identity, fingerprint = impl->fingerprint,
               mods = impl->mods, version = impl->version;
    auto route = impl->route ? impl->route->reconnect() : nullptr;
    if (impl->route && !route)
        return false;
    const auto port = impl->boundPort;
    const auto logger = impl->logger;
    const auto observer = impl->observer;
    const auto debug = impl->debugLogs;
    const auto choices = impl->choices;
    const auto access = impl->localAccess;
    impl->shutdown();
    retiring.push_back(std::move(impl));
    impl = std::make_unique<Impl>(version, logger, observer, debug);
    impl->manifest = std::move(retiring.back()->manifest);
    impl->choices = choices;
    return join(ip, port, fingerprint, identity, mods, access, std::move(route));
}
bool Session::resumeLockstep() {
    if (!lockstep() || !impl->lockstep->canResume || !impl->localReady || impl->hosting ||
        impl->ending || impl->cinematicEpoch || !impl->verified ||
        impl->committed != impl->nextConsume || !reconnect())
        return false;
    // Keep the live simulator, never queued controls or unconsumed frames.
    const auto& old = *retiring.back();
    impl->lockstep.emplace();
    impl->lockstep->resuming = impl->lockstep->replaying = true;
    impl->lockstep->canResume = false;
    impl->lockstep->complete(old.lockstep->lastDigest());
    impl->startSettings = old.startSettings.metadata();
    impl->runRules = old.runRules;
    impl->rulesRevision = old.rulesRevision;
    impl->integrationRun = old.integrationRun;
    impl->integrationEpoch = old.integrationEpoch;
    impl->activeMask = old.activeMask;
    impl->playerCount = old.playerCount;
    impl->humanCount = old.humanCount;
    impl->localSlot = old.localSlot;
    impl->localReady = impl->initialStarted = true;
    impl->verified = old.verified;
    impl->committed = impl->nextConsume = old.nextConsume;
    if (impl->logger)
        impl->logger("lockstep_replay=RESUME next=" + std::to_string(impl->nextConsume));
    return true;
}
bool Session::beginStage(const Stage& value) {
    if ((!impl->hosting && !lockstep()) || impl->state != Phase::running || impl->ending)
        return false;
    if (value.sourceRoom < -20 || value.sourceRoom >= 169 || value.restart > 2 ||
        !value.validDepartureAnimations() ||
        (value.restart && (value.same || value.animation || value.level != 1 || value.type ||
                           !value.rewind.empty() || value.cinematic)) ||
        impl->cinematicEpoch ||
        (value.cinematic &&
         (value.cinematic != 25 || value.level != 13 || value.type != 1 || value.animation != 1 ||
          value.same || value.restart || !value.rewind.empty())))
        return false;
    if (value.cinematic) {
        impl->cinematicEpoch = value.epoch;
        impl->cinematicReadyMask = 0;
    }
    impl->integrationEpoch = value.epoch;
    impl->syncLatency = {};
    if (lockstep())
        return true;
    for (auto& p : impl->peers)
        if (p)
            p->resetWorldCache(value.epoch);
    if (value.rewind.empty()) {
        impl->encodingStage.reset();
        impl->sendStage(value);
    } else {
        impl->encodingStage =
            impl->bulkWorker().submit([value = Stage(value)](StateCompression& codec) mutable {
                value.rewind = codec.compress(value.rewind);
                return value;
            });
    }
    impl->sendPending();
    for (unsigned slot = 1; slot < impl->playerCount; ++slot)
        if (auto& p = impl->peers[slot]; p) {
            try {
                p->flush();
            } catch (const std::exception&) {
                impl->remove(slot);
            }
        }
    return true;
}
std::optional<Stage> Session::takeStage() {
    auto value = impl->receivedStage;
    impl->receivedStage.reset();
    return value;
}
bool Session::cinematicActive() const {
    return impl->cinematicEpoch.has_value();
}
bool Session::cinematicReady() {
    if (impl->state != Phase::running || !impl->cinematicEpoch)
        return false;
    const unsigned bit = 1u << impl->localSlot;
    if (impl->cinematicReadyMask & bit)
        return true;
    impl->cinematicReadyMask |= bit;
    if (lockstep() && !impl->hosting && (replaying() || !(impl->activeMask & bit))) {
        // Historical movies and seats not yet activated have no barrier to answer.
        impl->cinematicEpoch.reset();
    } else if (impl->hosting)
        impl->finishCinematic();
    else {
        Writer ready(Message::cinematic);
        ready.u32(*impl->cinematicEpoch);
        ready.u8(cinematicReadyCode);
        impl->peers[0]->sendMessage(ready);
    }
    return true;
}
bool Session::beginEnding(unsigned ending, const Progress& progress, bool completed) {
    if (!impl->hosting || impl->state != Phase::running || ending < ending::gameOver ||
        ending > ending::lastCinematic ||
        (completed && (!impl->runRules.id || ending == ending::gameOver)))
        return false;
    if (impl->ending)
        return *impl->ending == ending && impl->endingCompleted == completed;
    impl->ending = ending;
    impl->endingCompleted = completed;
    // Only recipients of the ending can acknowledge return or restart.
    // A late checkpoint acknowledgement must not change that roster.
    if (!lockstep())
        impl->finishInactiveSeats();
    Writer w(Message::ending);
    w.u8(static_cast<std::uint8_t>(ending));
    w.u8(completed);
    w.progress(progress);
    for (unsigned slot = 1; slot < impl->playerCount; ++slot)
        if (auto& p = impl->peers[slot]; p && p->accepted && p->ready && !p->waiting) {
            // The terminal event precedes finish/EOF. Never append an unfinished
            // view after it, even when the engine exits during this update.
            try {
                p->resetWorldCache(impl->integrationEpoch);
                p->pending.reset();
                p->sendingStage.reset();
                p->sendMessage(w);
                p->flush();
            } catch (const std::exception&) {
                impl->remove(slot);
            }
        }
    return true;
}
std::optional<Ending> Session::takeEnding() {
    const auto value = impl->receivedEnding;
    impl->receivedEnding.reset();
    return value;
}
bool Session::requestRoom(const RoomRequest& value) {
    if (lockstep())
        return false;
    if (impl->hosting || impl->state != Phase::running || !impl->localReady)
        return false;
    Writer w(Message::roomRequest);
    w.u8(value.stage);
    w.u8(value.type);
    w.u8(value.sourceDimension);
    w.u8(value.dimension);
    w.u16(static_cast<std::uint16_t>(value.source));
    w.u16(static_cast<std::uint16_t>(value.destination));
    w.u8(value.teleport);
    impl->peers[0]->sendMessage(w);
    return true;
}
std::array<std::optional<RoomRequest>, maxPlayers> Session::takeRoomRequests() {
    auto result = std::move(impl->roomRequests);
    impl->roomRequests = {};
    return result;
}
bool Session::sendIntegration(unsigned destination, const std::string& bytes) {
    return impl->sendSideChannel(Message::integration, impl->integration, maxIntegrationSize,
                                 destination, bytes);
}
std::optional<IntegrationMessage> Session::takeIntegration() {
    return impl->integration.take();
}
bool Session::sendCommunication(unsigned destination, const std::string& bytes) {
    return impl->sendSideChannel(Message::communication, impl->communication, maxCommunicationSize,
                                 destination, bytes);
}
std::optional<IntegrationMessage> Session::takeCommunication() {
    return impl->communication.take();
}
const std::string& Session::runId() const {
    return impl->integrationRun;
}
std::uint32_t Session::worldEpoch() const {
    return impl->integrationEpoch;
}
void Session::poll() {
    std::erase_if(retiring, [](const auto& value) { return value->workersFinished(); });
    if (impl->state == Phase::failed || impl->state == Phase::closed || impl->state == Phase::idle)
        return;
    try {
        impl->finishBytes();
        if (impl->route && impl->state == Phase::connecting && !impl->nextHostAddress) {
            constexpr auto platformTimeout = std::chrono::seconds(40);
            auto state = impl->route->state();
            if (state == DatagramRoute::State::closed ||
                Clock::now() - impl->joinAt >= platformTimeout)
                throw std::runtime_error("Steam P2P connection unavailable");
            if (state == DatagramRoute::State::connecting)
                return;
            impl->joinAt = Clock::now();
            impl->connectNextAddress();
        }
        if (impl->resolving) {
            if (!impl->resolving->ready.load(std::memory_order_acquire)) {
                if (Clock::now() - impl->joinAt > Impl::joinTimeout)
                    throw ConnectionLost("Host name resolution timed out");
                return;
            }
            if (impl->resolving->error || impl->resolving->addresses.empty())
                throw std::runtime_error("Cannot resolve host name to an IPv4/IPv6 address");
            impl->hostAddresses = std::move(impl->resolving->addresses);
            impl->resolving.reset();
            impl->connectNextAddress();
        }
        if (impl->listener) {
            if (impl->listener->failed.load(std::memory_order_acquire))
                throw std::runtime_error("LAN accept failed");
            if (auto accepted = impl->listener->accepted.pop()) {
                auto peer = std::make_unique<Peer>(impl->io, std::move(*accepted));
                if ((impl->state == Phase::running ||
                     (lockstep() && impl->state == Phase::waiting)) &&
                    !impl->ending && impl->incoming.size() < maxPlayers - 1)
                    impl->incoming.push_back(std::move(peer));
                else {
                    unsigned slot = 1;
                    while (slot < maxPlayers && impl->peers[slot])
                        ++slot;
                    if (slot < maxPlayers - impl->botCharacters.size() &&
                        impl->state == Phase::lobby)
                        impl->peers[slot] = std::move(peer);
                }
            }
        }
        if (impl->connecting) {
            auto& p = *impl->peers[0];
            const auto status = p.pipe->state.load(std::memory_order_acquire);
            if (status == ConnectionPipe::failed || status == ConnectionPipe::closed) {
                if (status == ConnectionPipe::failed && p.pipe->compatibilityFailure)
                    throw std::runtime_error(p.pipe->error);
                impl->connectNextAddress();
                return;
            }
            if (status != ConnectionPipe::connected) {
                const auto now = Clock::now();
                if (now - impl->joinAt > Impl::joinTimeout)
                    throw ConnectionLost("Host connection timed out");
                if (impl->nextHostAddress < impl->hostAddresses.size() && now >= impl->connectUntil)
                    impl->connectNextAddress();
                return;
            }
            impl->connecting = false;
            const bool resume = lockstep() && impl->lockstep->resuming;
            Writer hello(resume ? Message::lockstepResume : Message::hello);
            hello.u16(protocolVersion);
            hello.string(impl->fingerprint);
            hello.string(impl->identity);
            hello.string(impl->mods);
            hello.access(impl->localAccess);
            if (resume) {
                hello.string(impl->integrationRun);
                hello.u32(impl->nextConsume);
            }
            p.sendMessage(hello);
        }
        for (unsigned i = 0; i < maxPlayers; ++i)
            if (impl->peers[i]) {
                auto& p = *impl->peers[i];
                try {
                    if (!p.accepted && Clock::now() - p.connectedAt > std::chrono::seconds(10))
                        throw ConnectionLost("Handshake timed out");
                    p.flush();
                    p.receive(
                        [&](Reader& r) {
                            impl->message(i, r);
                            p.packetAt = Clock::now();
                        },
                        [&](WorldState value) {
                            if (lockstep())
                                throw std::runtime_error("World state in lockstep session");
                            if (!impl->hosting &&
                                (impl->state != Phase::running ||
                                 value.epoch != impl->integrationEpoch ||
                                 (impl->verified && value.tick <= *impl->verified)))
                                return;
                            if (impl->hosting || impl->state != Phase::running ||
                                value.epoch != impl->integrationEpoch ||
                                value.connected >= (1u << impl->humanCount) ||
                                value.pauseOwner >= impl->playerCount ||
                                (impl->verified && value.tick <= *impl->verified))
                                throw std::runtime_error("Unexpected decoded world state");
                            impl->receivedState = std::move(value);
                            impl->progress = p.packetAt = Clock::now();
                        },
                        [&] {
                            return impl->decodingStage != nullptr ||
                                   impl->decodingCheckpoint != nullptr;
                        },
                        [&](ReceivedBulk value) {
                            impl->receiveBulk(std::move(value));
                            p.packetAt = Clock::now();
                        });
                    while (auto sample = p.pipe->samples.pop())
                        if (impl->observer)
                            impl->observer(sample->name, sample->milliseconds);
                    while (auto trace = p.pipe->traces.pop())
                        if (impl->logger && impl->debugLogs)
                            impl->logger("state_transfer slot=" + std::to_string(i) +
                                         " tick=" + std::to_string(trace->tick) +
                                         " raw=" + std::to_string(trace->raw) +
                                         " wire=" + std::to_string(trace->wire) +
                                         " full_wire=" + std::to_string(trace->full) +
                                         " delta=" + std::to_string(trace->delta) +
                                         " base=" + std::to_string(trace->base));
                    if (impl->hosting && lockstep() && p.rejoining)
                        impl->pumpReplay(i);
                    if (impl->hosting && !p.ready && p.loadingAt &&
                        Clock::now() - *p.loadingAt > std::chrono::seconds(60))
                        throw ConnectionLost("Player loading timed out");
                    if (impl->hosting && impl->initialStarted && p.ready &&
                        Clock::now() -
                                (impl->cinematicEpoch || impl->ending ? p.packetAt : p.inputAt) >
                            std::chrono::seconds(15))
                        throw ConnectionLost("Player connection timed out");
                } catch (const std::exception& e) {
                    const bool lostSeat = lockstep() && dynamic_cast<const ConnectionLost*>(&e);
                    if (!impl->hosting)
                        throw;
                    if (impl->logger)
                        impl->logger("network_peer_removed slot=" + std::to_string(i) +
                                     " reason=" + e.what());
                    if (!lostSeat)
                        impl->reject(p, e);
                    impl->remove(i);
                }
            }
        impl->finishReturn();
        if (impl->hosting && impl->lobbyDirty)
            impl->lobby();
        if (impl->hosting) {
            impl->receiveReturning();
            impl->updateMods();
            impl->finishCinematic();
            impl->recoverLockstep();
            impl->sendPending();
        }
        impl->measureLatency();
        for (unsigned i = 0; i < maxPlayers; ++i)
            if (impl->peers[i]) {
                try {
                    impl->peers[i]->flush();
                } catch (const std::exception&) {
                    if (!impl->hosting)
                        throw;
                    impl->remove(i);
                }
            }
        if (impl->state == Phase::finishing) {
            const bool drained =
                std::all_of(impl->peers.begin(), impl->peers.end(),
                            [](const auto& p) { return !p || p->queuedBytes() == 0; });
            if (drained || Clock::now() - impl->progress > std::chrono::seconds(5)) {
                impl->shutdown();
                impl->state = Phase::closed;
            }
        }
        if (!impl->hosting && (impl->state == Phase::running || impl->state == Phase::returning) &&
            impl->localReady &&
            Clock::now() - ((impl->cinematicEpoch || impl->ending) && impl->peers[0]
                                ? impl->peers[0]->packetAt
                                : impl->progress) >
                std::chrono::seconds(impl->verified ? 20 : 90))
            throw ConnectionLost("Host state transfer timed out");
    } catch (const ConnectionLost& e) {
        impl->fail(e.what(), true);
    } catch (const std::exception& e) {
        impl->fail(e.what());
    }
}
void Session::close() {
    Writer bye(Message::goodbye);
    for (auto& p : impl->peers)
        if (p) {
            try {
                p->sendMessage(bye);
                p->flush();
            } catch (...) {
            }
        }
    impl->shutdown();
    impl->state = Phase::closed;
}
bool Session::returnToLobby() {
    if (impl->state == Phase::returning)
        return true;
    if (impl->state != Phase::running || !impl->ending || *impl->ending == ending::gameOver)
        return false;
    if (!impl->hosting) {
        Writer request(Message::returnLobby);
        request.string(impl->integrationRun);
        impl->peers[0]->sendMessage(request);
    }
    impl->returnedMask |= 1u << impl->localSlot;
    impl->state = Phase::returning;
    return true;
}
void Session::finish() {
    if (!impl->hosting || impl->state != Phase::running) {
        close();
        return;
    }
    try {
        Writer w(Message::finish);
        w.u32(impl->nextConsume);
        impl->broadcast(w);
        impl->state = Phase::finishing;
        impl->progress = Clock::now();
        for (auto& peer : impl->peers)
            if (peer)
                peer->flush();
    } catch (const std::exception& e) {
        impl->fail(e.what());
    }
}
void Session::abort(const std::string& reason) {
    impl->fail(reason);
}
Session::StartResult Session::tryStart(const Start& settings,
                                       const std::optional<PlayerRoster>& savedRoster,
                                       std::optional<SavedLobby> savedLobby) {
    const bool continuing = !settings.snapshot.empty();
    const unsigned players = savedLobby ? savedLobby->players : impl->playerCount;
    if (!impl->hosting || impl->state != Phase::lobby || !players || players > maxPlayers ||
        settings.seed.size() != 8 || settings.difficulty > 3 ||
        settings.snapshot.size() > maxSnapshotSize ||
        (settings.rules.difficulty != 255 && settings.difficulty != settings.rules.difficulty) ||
        !impl->rulesAvailable(settings.rules, continuing))
        return StartResult::unavailable;
    if (savedLobby) {
        if (!continuing || impl->runRules.id || settings.rules.id || settings.rules.transient ||
            (savedLobby->mode != SyncMode::state && savedLobby->mode != SyncMode::lockstep))
            return StartResult::unavailable;
    } else if (settings.rules != impl->runRules)
        return StartResult::unavailable;
    for (unsigned i = 1; i < maxPlayers; ++i)
        if ((i < impl->humanCount && (!impl->peers[i] || !impl->peers[i]->accepted)) ||
            (i >= impl->humanCount && impl->peers[i]))
            return StartResult::unavailable;
    if (savedRoster) {
        if (!continuing || !savedRoster->valid(players))
            return StartResult::unavailable;
        if (!savedLobby && savedRoster->bots != botCount())
            return StartResult::originalParty;
        const auto steam = savedRoster->source == IdentitySource::steamAccount;
        if (steam != static_cast<bool>(impl->route))
            return steam ? StartResult::steamRequired : StartResult::directRequired;
        if (savedRoster->players.front() != impl->identities[0])
            return StartResult::originalHost;
    }
    const unsigned bots = savedLobby ? (savedRoster ? savedRoster->bots : 0) : botCount();
    const unsigned humans = players - bots;
    if (impl->humanCount > humans)
        return StartResult::originalParty;
    bool ready = impl->humanCount == humans;
    for (unsigned i = 0; i < impl->humanCount; ++i) {
        auto seat = i;
        if (savedRoster) {
            const auto found = std::ranges::find(savedRoster->players, impl->identities[i]);
            if (found == savedRoster->players.end())
                return StartResult::originalParty;
            seat = static_cast<unsigned>(found - savedRoster->players.begin());
        }
        if (!impl->access[i].allowsCharacter(settings.characters[seat], continuing) ||
            (settings.rules.character != 65535 &&
             settings.characters[seat] != settings.rules.character))
            return StartResult::characterUnavailable;
        if (savedLobby && savedLobby->mode == SyncMode::lockstep &&
            (impl->mods.empty() || (i && impl->peers[i]->mods != impl->mods)))
            return StartResult::modsRequired;
        if (savedLobby && !impl->choices[i].ready)
            ready = false;
    }
    if (savedLobby) {
        const auto characters = std::span(settings.characters).subspan(humans, bots);
        for (auto id : characters)
            if (!impl->localAccess.allowsCharacter(id, true))
                return StartResult::characterUnavailable;
        // Validate the whole available party before changing any room settings.
        impl->restoreLobby(savedLobby->mode, settings.rules, characters);
        if (!ready)
            return StartResult::waitingForParty;
    } else {
        for (unsigned i = impl->humanCount; i < players; ++i)
            if (!impl->access[i].allowsCharacter(settings.characters[i], continuing) ||
                (settings.rules.character != 65535 &&
                 settings.characters[i] != settings.rules.character))
                return StartResult::characterUnavailable;
        if (impl->choicesRequired)
            for (unsigned i = 0; i < players; ++i)
                if (!impl->choices[i].ready ||
                    (!continuing && !impl->choices[i].accepts(settings.characters[i])))
                    return StartResult::unavailable;
    }
    auto runId = newPlayerIdentity();
    // All identities, readiness and saved characters matched before moving any peer.
    // The reliable lobby assignment precedes the checkpoint on the same connection.
    if (savedRoster && !std::equal(savedRoster->players.begin(), savedRoster->players.end(),
                                   impl->identities.begin())) {
        for (unsigned seat = 1; seat < impl->humanCount; ++seat) {
            const auto found =
                std::find(impl->identities.begin() + seat,
                          impl->identities.begin() + impl->humanCount, savedRoster->players[seat]);
            const auto index = static_cast<unsigned>(found - impl->identities.begin());
            if (index != seat)
                impl->swapLobbySeats(seat, index);
        }
        impl->lobbyDirty = true;
    }
    if (impl->lobbyDirty)
        impl->lobby();
    impl->startRun(std::move(runId), settings);
    return StartResult::started;
}
bool Session::restart(const Start& settings) {
    if (!impl->hosting || impl->state != Phase::running || !impl->localReady ||
        impl->cinematicEpoch || settings.seed.size() != 8 || !settings.snapshot.empty() ||
        settings.rules != impl->runRules ||
        !std::equal(settings.characters.begin(), settings.characters.begin() + impl->playerCount,
                    impl->startSettings.characters.begin()) ||
        settings.difficulty != impl->startSettings.difficulty)
        return false;
    // A checkpoint loader still owns its previous run transaction. Wait for
    // that boundary rather than interrupting a partially transferred archive.
    for (unsigned slot = 1; slot < impl->playerCount; ++slot)
        if (const auto& peer = impl->peers[slot];
            peer && peer->accepted &&
            (!peer->ready || peer->waiting || peer->rejoining ||
             (lockstep() && !(impl->activeMask & (1u << slot)))))
            return false;
    for (unsigned slot = 0; slot < impl->playerCount; ++slot)
        if ((impl->activeMask & (1u << slot)) &&
            (!impl->access[slot].allowsRules(settings.rules, impl->mode()) ||
             !impl->access[slot].allowsCharacter(settings.characters[slot]) ||
             (slot && (!impl->peers[slot] || !impl->peers[slot]->ready))))
            return false;
    ++impl->integrationEpoch;
    impl->integrationRun = newPlayerIdentity();
    impl->setStartSettings(settings);
    impl->startSettings.firstTick = 0;
    impl->startSettings.connected = lockstep() ? (1u << impl->humanCount) - 1 : impl->activeMask;
    impl->resetRun();
    if (lockstep())
        impl->lockstep->history.startEpoch = impl->integrationEpoch;
    const auto message = impl->startMessage(Message::restart, impl->startSettings);
    for (unsigned slot = 1; slot < impl->playerCount; ++slot)
        if ((impl->activeMask & (1u << slot)) && impl->peers[slot])
            impl->peers[slot]->sendMessage(message);
    impl->restartPending = true;
    return true;
}
bool Session::takeRestart() {
    const bool pending = impl->restartPending;
    impl->restartPending = false;
    return pending;
}
bool Session::sendLifecycle(unsigned destination, const std::string& bytes) {
    // Consumers discard lifecycle messages until their new run is ready.
    // Report that boundary to the caller so initial vote state is retried.
    if (impl->state != Phase::running || !impl->localReady || destination >= impl->playerCount)
        return false;
    if (impl->hosting && destination) {
        const auto& peer = impl->peers[destination];
        if (!peer || !peer->ready || peer->waiting || peer->rejoining)
            return false;
    }
    return impl->sendSideChannel(Message::lifecycle, impl->lifecycle, maxIntegrationSize,
                                 destination, bytes);
}
std::optional<IntegrationMessage> Session::takeLifecycle() {
    return impl->lifecycle.take();
}
bool Session::checkpoint(const Start& settings, std::uint32_t tick) {
    if (!impl->hosting || impl->state != Phase::running || impl->ending || impl->cinematicEpoch ||
        settings.snapshot.empty() || settings.snapshot.size() > maxSnapshotSize ||
        tick != impl->committed || settings.rules != impl->runRules)
        return false;
    impl->setStartSettings(settings.metadata());
    impl->startSettings.firstTick = tick;
    impl->startSettings.connected = impl->activeMask;
    auto saved = impl->startSettings;
    saved.snapshot = settings.snapshot;
    const auto job = prepareCheckpoint(impl->bulkWorker(), std::move(saved));
    for (unsigned slot = 1; slot < impl->playerCount; ++slot)
        if (auto& p = impl->peers[slot]; p && p->accepted && p->waiting) {
            impl->latest[slot] = {};
            impl->inputRooms[slot].reset();
            impl->commands[slot] = Command::none;
            p->ready = false;
            p->loadingAt = Clock::now();
            p->loaded = false;
            p->checkpointQueued = false;
            p->pipe->checkpointSent.store(0);
            p->preparingCheckpoint = job;
            p->pending.reset();
            // Finish a partly transmitted view before the checkpoint header.
            // All queued chunks are bounded; the receiver discards the old view.
            p->resetWorldCache(impl->integrationEpoch);
            p->rejoining = true;

            p->waiting = false;
        }
    return true;
}
bool Session::checkpointNeeded() const {
    if (lockstep() || !impl->hosting || impl->state != Phase::running || impl->ending ||
        impl->cinematicEpoch)
        return false;
    return std::any_of(impl->peers.begin(), impl->peers.end(),
                       [](const auto& p) { return p && p->accepted && p->waiting; });
}
bool Session::choose(Choice choice) {
    if (impl->state != Phase::lobby ||
        (impl->runRules.character != 65535 &&
         (choice.character != impl->runRules.character || !choice.candidates.empty())) ||
        !impl->localAccess.allowsChoice(choice) ||
        (choice.ready && !impl->rulesAvailable(impl->runRules)))
        return false;
    impl->publishedPreview.reset();
    if (impl->hosting) {
        impl->choices[0] = choice;
        impl->choicesRequired = true;
        impl->lobbyDirty = true;
    } else {
        Writer w(Message::choice);
        w.u32(impl->rulesRevision);
        w.choice(choice, impl->localAccess);
        impl->peers[0]->sendMessage(w);
    }
    return true;
}
bool Session::publishChoicePreview(std::uint16_t character, std::uint32_t preview) {
    if (impl->state != Phase::lobby || !impl->choices[impl->localSlot].candidates.empty() ||
        impl->choices[impl->localSlot].character != character)
        return false;
    const auto value = std::pair{impl->rulesRevision, Choice{character, false, preview}};
    if (impl->publishedPreview == value)
        return true;
    if (impl->hosting) {
        if (impl->choices[0].preview != preview) {
            impl->choices[0].preview = preview;
            impl->lobbyDirty = true;
        }
    } else {
        Writer w(Message::choicePreview);
        w.u32(impl->rulesRevision);
        w.u16(character);
        w.u32(preview);
        impl->peers[0]->sendMessage(w);
    }
    impl->publishedPreview = value;
    return true;
}
unsigned Session::botCount() const {
    return impl->playerCount - impl->humanCount;
}
unsigned Session::botMask() const {
    return impl->botMask();
}
bool Session::configureBots(std::span<const std::uint16_t> characters) {
    if (!impl->hosting || impl->state != Phase::lobby || characters.size() >= maxPlayers)
        return false;
    const auto peers = std::ranges::count_if(impl->peers, [](const auto& peer) { return !!peer; });
    if (1 + peers + characters.size() > maxPlayers || std::ranges::any_of(characters, [&](auto id) {
            return !impl->localAccess.allowsCharacter(id);
        }))
        return false;
    impl->botCharacters.assign(characters.begin(), characters.end());
    impl->choicesRequired = true;
    impl->arrangeLobby();
    impl->lobbyDirty = true;
    return true;
}
bool Session::configureRules(const RunRules& rules) {
    if (!impl->hosting || impl->state != Phase::lobby || !impl->rulesAvailable(rules))
        return false;
    if (rules == impl->runRules)
        return true;
    impl->runRules = rules;
    ++impl->rulesRevision;
    for (unsigned i = 0; i < maxPlayers; ++i) {
        auto& choice = impl->choices[i];
        const auto previous = choice.character;
        choice.ready = false;
        if (rules.character != 65535) {
            choice.candidates.clear();
            choice.character = rules.character;
        } else if (!impl->access[i].allowsChoice(choice) && !impl->access[i].characters.empty()) {
            choice.candidates.clear();
            choice.character = impl->access[i].characters.front();
        }
        if (choice.character != previous)
            choice.preview = 0;
    }
    impl->choicesRequired = true;
    impl->lobbyDirty = true;
    return true;
}
bool Session::rulesAvailable(const RunRules& rules) const {
    return impl->rulesAvailable(rules);
}
const LobbyAccess& Session::localAccess() const {
    return impl->localAccess;
}
const std::array<LobbyAccess, maxPlayers>& Session::access() const {
    return impl->access;
}
const RunRules& Session::rules() const {
    return impl->runRules;
}
const std::array<Choice, maxPlayers>& Session::choices() const {
    return impl->choices;
}
bool Session::command(Command c) {
    if (impl->state != Phase::running || c == Command::none || c > Command::leave ||
        (!impl->hosting && c == Command::saveExit) || (impl->hosting && c == Command::leave))
        return false;
    if (c == Command::leave) {
        close();
        return true;
    }
    if (impl->hosting)
        impl->commands[0] = c;
    else {
        Writer w(Message::control);
        w.u8(static_cast<unsigned>(c));
        impl->peers[0]->sendMessage(w);
    }
    return true;
}
bool Session::lockstep() const {
    return impl->lockstep.has_value();
}
bool Session::saveLockstepCheckpoint(Start settings) {
    if (!lockstep() || !impl->hosting || impl->state != Phase::waiting ||
        impl->lockstep->checkpoint || settings.snapshot.empty() ||
        settings.snapshot.size() > maxSnapshotSize || settings.seed != impl->startSettings.seed ||
        settings.rules != impl->runRules || settings.difficulty != impl->startSettings.difficulty ||
        settings.characters != impl->startSettings.characters)
        return false;
    impl->lockstep->checkpoint = std::move(settings);
    return true;
}
void Session::lockstepAtMenu() {
    if (!lockstep() || impl->state != Phase::waiting || impl->localReady)
        return;
    if (!impl->hosting) {
        Writer w(Message::lockstepAtMenu);
        w.string(impl->integrationRun);
        impl->peers[0]->sendMessage(w);
    }
    impl->localReady = true;
}
bool Session::replaying() const {
    return lockstep() && impl->lockstep->replaying &&
           (impl->state == Phase::running || impl->state == Phase::connecting ||
            impl->state == Phase::lobby || impl->state == Phase::loading);
}
std::pair<std::uint32_t, std::uint32_t> Session::replayProgress() const {
    if (!replaying())
        return {};
    return {impl->nextConsume,
            std::max(impl->lockstep->replayTarget,
                     impl->nextConsume + static_cast<std::uint32_t>(impl->lockstep->buffered()))};
}
bool Session::catchUpDue() const {
    return lockstep() && !impl->hosting && impl->state == Phase::running && !impl->cinematicEpoch &&
           !impl->ending && !impl->lockstep->blocked && impl->lockstep->buffered() > 0;
}
std::uint32_t Session::inputTick() const {
    return impl->nextInput;
}
bool Session::needsLockstepRestore() const {
    if (!lockstep() || !impl->hosting || impl->state != Phase::running || !impl->localReady ||
        impl->ending || impl->cinematicEpoch)
        return false;
    bool requested = false;
    for (unsigned slot = 1; slot < impl->playerCount; ++slot) {
        const auto& p = impl->peers[slot];
        if (p && p->waiting)
            requested = true;
        else if (p && (!p->ready || p->rejoining))
            return false;
    }
    return requested;
}
void Session::restoreLockstep() {
    if (!needsLockstepRestore())
        return;
    impl->state = Phase::waiting;
    impl->localReady = false;
    const auto wait = impl->lockstepWait();
    for (auto& p : impl->peers)
        if (p && !p->waiting) {
            p->ready = false;
            p->loadingAt = Clock::now();
            p->sendMessage(wait);
        }
    if (impl->logger)
        impl->logger("lockstep_recovery=WAITING");
}
bool Session::inputDue() const {
    return !lockstep() ||
           (!replaying() &&
            Lockstep::canSubmit(impl->nextInput, impl->nextConsume,
                                impl->hosting ? 0 : networkLatency(impl->localSlot)));
}
bool Session::submit(std::uint32_t sequence, const InputFrame& input,
                     std::optional<InputRoom> room) {
    if (impl->state != Phase::running || sequence != impl->nextInput)
        return false;
    if (lockstep()) {
        if (!inputDue() || !impl->localReady)
            return false;
        if (impl->hosting)
            impl->lockstep->submit(0, impl->nextConsume, {sequence, input, room});
        else
            impl->peers[0]->sendMessage(
                Lockstep::input(impl->integrationRun, {sequence, input, room}));
    } else if (impl->hosting) {
        const auto edges = impl->latest[0].triggered;
        impl->latest[0] = input;
        impl->latest[0].triggered |= edges;
        impl->sequences[0] = sequence;
        impl->inputRooms[0] = room;
    } else {
        impl->peers[0]->submitInput({sequence, input, room});
    }
    ++impl->nextInput;
    return true;
}
bool Session::scheduleAction(std::string_view action) {
    return impl->hosting && lockstep() && impl->state == Phase::running && !impl->ending &&
           impl->lockstep->schedule(action);
}
std::optional<Frame> Session::take(bool stable, SupplyInputs supply) {
    if ((!impl->hosting && !lockstep()) || impl->state != Phase::running || impl->cinematicEpoch ||
        !impl->localReady || (!impl->nextInput && (impl->hosting || !lockstep())))
        return {};
    // A host exit must be consumable while a guest is still loading.
    // The runtime already has its native roster when localReady is true.
    if (!impl->initialStarted && impl->commands[0] != Command::saveExit) {
        for (unsigned i = 1; i < impl->playerCount; ++i)
            if ((impl->activeMask & (1u << i)) && impl->peers[i] && !impl->peers[i]->ready)
                return {};
        impl->initialStarted = true;
        for (auto& p : impl->peers)
            if (p && p->ready)
                p->inputAt = Clock::now();
    }
    if (lockstep()) {
        auto& sync = *impl->lockstep;
        if (impl->ending)
            return {};
        std::optional<Frame> frame;
        if (impl->hosting) {
            const auto now = Clock::now();
            for (unsigned i = 1; i < impl->playerCount; ++i) {
                if (!impl->peers[i] || !(impl->activeMask & (1u << i)) ||
                    !sync.shouldPark(i, now, stable))
                    continue;
                try {
                    impl->beginReplay(i, impl->nextConsume, true);
                } catch (const std::exception&) {
                    impl->remove(i);
                }
            }
            frame = sync.assemble(impl->playerCount, impl->nextConsume, impl->activeMask, now);
            if (!frame)
                return {};
            frame->commands = impl->commands;
            impl->commands = {};
            impl->activeMask = frame->connected;
            frame->assisted = botMask();
            if (supply)
                supply(*frame);
            const auto& packet =
                sync.history.append(frame->tick, sync.encode(impl->integrationRun, *frame));
            for (unsigned i = 1; i < impl->playerCount; ++i)
                if (auto& p = impl->peers[i]; p && p->ready && !p->rejoining) {
                    try {
                        p->sendMessage(packet);
                    } catch (const std::exception&) {
                        impl->remove(i);
                    }
                }
        } else {
            try {
                frame = sync.take(impl->nextConsume);
            } catch (const Lockstep::Desync& mismatch) {
                if (impl->logger)
                    impl->logger(mismatch.what());
                sync.canResume = false;
                if (sync.replaying) {
                    sync.blocked = true;
                    Writer fault(Message::lockstepMismatch);
                    fault.string(impl->integrationRun);
                    impl->peers[0]->sendMessage(fault);
                } else
                    impl->fail("帧同步校验失败，请保留日志（第 " +
                                   std::to_string(impl->nextConsume - 1) + " 帧）",
                               true);
                return {};
            }
            if (!frame)
                return {};
            // The host may have closed this input slot with neutral controls.
            // Never re-label a stale button press as input for a later frame.
            if (!sync.replaying && impl->nextInput <= frame->tick)
                impl->nextInput = frame->tick + Lockstep::lead(networkLatency(impl->localSlot));
            impl->activeMask = frame->connected;
        }
        ++impl->nextConsume;
        impl->progress = Clock::now();
        return frame;
    }
    if (impl->consumedLocal == impl->sequences[0])
        return {};
    impl->consumedLocal = impl->sequences[0];
    Frame frame;
    frame.tick = impl->nextConsume++;
    frame.players = impl->playerCount;
    for (unsigned i = 1; i < impl->playerCount; ++i) {
        if (impl->commands[i] == Command::leave) {
            impl->remove(i);
            continue;
        }
        if (impl->peers[i] && Clock::now() - impl->peers[i]->inputAt > InputCadence::holdLimit)
            impl->latest[i] = {};
    }
    frame.connected = impl->activeMask;
    frame.commands = impl->commands;
    impl->commands = {};
    for (unsigned i = 0; i < impl->playerCount; ++i) {
        if (impl->activeMask & (1u << i))
            frame.inputs[i] = impl->latest[i];
        frame.inputRooms[i] = impl->inputRooms[i];
        if (impl->peers[i] && (impl->activeMask & (1u << i)))
            impl->peers[i]->consumeEdges(frame.inputs[i], frame.inputRooms[i]);
        impl->latest[i].triggered = 0;
    }
    frame.assisted = botMask();
    if (supply)
        supply(frame);
    impl->progress = Clock::now();
    return frame;
}
bool Session::ready() {
    if (impl->state != Phase::running)
        return false;
    impl->localReady = true;
    impl->progress = Clock::now();
    if (!impl->hosting) {
        Writer w(Message::ready);
        w.string(impl->integrationRun);
        w.u32(impl->startSettings.firstTick);
        impl->peers[0]->sendMessage(w);
    }
    return true;
}
bool Session::publish(unsigned slot, WorldState state) {
    if (lockstep())
        return false;
    if (!impl->hosting || impl->state != Phase::running || impl->ending || impl->cinematicEpoch ||
        !slot || slot >= impl->playerCount || state.bytes.empty() ||
        state.bytes.size() + state.stable.size() + (state.stable.empty() ? 0 : 4) > maxWorldSize ||
        state.tick >= impl->nextConsume)
        return false;
    if (state.detail.size() > maxWorldDetail)
        state.detail.clear();
    if (auto& p = impl->peers[slot]; p && p->ready) {
        state.queuedAt = Clock::now();
        p->pending = std::move(state);
        // Overlap encoding with capture of the remaining recipients. The last
        // one (and ordinary two-player games) uses the following poll as usual.
        if (slot + 1 < impl->playerCount)
            impl->offerWorld(*p);
    }
    return true;
}
bool Session::captureRequested(unsigned slot) const {
    if (lockstep())
        return false;
    if (!impl->hosting || impl->state != Phase::running || impl->ending || impl->cinematicEpoch ||
        !slot || slot >= impl->playerCount)
        return false;
    const auto& peer = impl->peers[slot];
    return peer && peer->ready && !peer->pending && peer->pipe &&
           peer->pipe->captureRequested.load(std::memory_order_acquire);
}
bool Session::motionRequested(unsigned slot) const {
    if (lockstep() || !impl->hosting || impl->state != Phase::running || impl->ending ||
        impl->cinematicEpoch || impl->encodingStage || !slot || slot >= impl->playerCount)
        return false;
    const auto& peer = impl->peers[slot];
    return peer && peer->ready && peer->pipe && !peer->pending && !peer->sendingStage &&
           !peer->preparingCheckpoint && (!peer->checkpoint || peer->loaded) &&
           peer->pipe->motionRequested.load(std::memory_order_acquire);
}
bool Session::publishMotion(unsigned slot, WorldMotion sample) {
    if (!motionRequested(slot) || sample.tick >= impl->nextConsume || sample.bytes.empty() ||
        sample.bytes.size() > maxWorldMotion)
        return false;
    auto& pipe = *impl->peers[slot]->pipe;
    sample.fence = pipe.generation.load(std::memory_order_acquire).revision;
    sample.queuedAt = Clock::now();
    pipe.motion.publish(std::make_unique<WorldMotion>(std::move(sample)));
    impl->io->signal();
    return true;
}
std::unique_ptr<WorldMotion> Session::takeMotion(const WorldState& applied) {
    if (impl->hosting || !impl->peers[0] || !impl->peers[0]->pipe)
        return {};
    auto sample = impl->peers[0]->pipe->motion.take();
    if (!sample || !impl->localReady || impl->state != Phase::running || impl->ending ||
        impl->cinematicEpoch || lockstep() || applied.epoch != impl->integrationEpoch ||
        !sample->matches(applied, Clock::now()))
        return {};
    return sample;
}
WorldCaptureBudget Session::captureBudget(unsigned slot) const {
    if (!slot || slot >= impl->playerCount || !impl->peers[slot] || !impl->peers[slot]->pipe)
        return {};
    return impl->peers[slot]->pipe->captureBudget.load(std::memory_order_relaxed);
}
bool Session::hasPendingState(std::uint32_t epoch) const {
    return impl->state == Phase::running && impl->localReady && impl->receivedState &&
           impl->receivedState->epoch == epoch;
}
std::optional<WorldState> Session::takeState() {
    if (impl->hosting || !impl->localReady || !impl->receivedState)
        return {};
    auto value = std::move(impl->receivedState);
    impl->receivedState.reset();
    impl->activeMask = value->connected;
    impl->takenWorldEpoch = value->epoch;
    return value;
}
std::unique_ptr<WorldDetail> Session::takeDetail(const WorldState& applied) {
    if (impl->hosting || impl->state != Phase::running || !impl->peers[0] || !impl->peers[0]->pipe)
        return {};
    auto& peer = *impl->peers[0];
    if (auto latest = peer.pipe->detail.take())
        peer.pendingDetail = std::move(latest);
    if (!peer.pendingDetail)
        return {};
    const auto key = std::pair{peer.pendingDetail->fence, peer.pendingDetail->tick};
    const auto current = std::pair{applied.fence, applied.tick};
    if (key < current)
        peer.pendingDetail.reset();
    else if (key == current)
        return std::move(peer.pendingDetail);
    return {};
}
void Session::applied(std::uint32_t tick) {
    if (impl->hosting || impl->state != Phase::running ||
        (impl->verified && tick <= *impl->verified))
        return;
    impl->verified = tick;
    impl->nextConsume = tick + 1;
    Writer w(Message::applied);
    w.u32(impl->takenWorldEpoch);
    w.u32(tick);
    impl->peers[0]->sendMessage(w);
}
void Session::completed(std::uint32_t tick, std::uint64_t digest) {
    if (lockstep()) {
        impl->lockstep->complete(digest);
        if (impl->hosting)
            impl->lockstep->history.complete(tick, digest);
        else if (replaying() && impl->state == Phase::running && !impl->lockstep->blocked &&
                 (digest || (tick + 1) % ReplayCursor::reportPeriod == 0)) {
            Writer ack(Message::lockstepProgress);
            ack.string(impl->integrationRun);
            ack.u32(tick + 1);
            ack.u64(digest);
            impl->peers[0]->sendMessage(ack);
        }
    }
    if (impl->hosting || lockstep()) {
        impl->committed = tick + 1;
        impl->verified = tick;
    }
}
std::array<std::uint32_t, maxPlayers> Session::inputSequences() const {
    return impl->sequences;
}
const std::array<int, maxPlayers>& Session::latency() const {
    return impl->latency;
}
int Session::networkLatency(unsigned slot) const {
    return slot < maxPlayers ? impl->networkLatency[slot].value() : -1;
}
int Session::syncLatency(unsigned slot) const {
    return slot < maxPlayers && impl->state == Phase::running && !impl->ending &&
                   !impl->cinematicEpoch && (impl->activeMask & (1u << slot))
               ? impl->syncLatency[slot].value()
               : -1;
}
void Session::recordSyncLatency(double milliseconds) {
    if (!impl->hosting && impl->state == Phase::running && impl->localReady && !impl->ending &&
        !impl->cinematicEpoch && impl->takenWorldEpoch == impl->integrationEpoch &&
        std::isfinite(milliseconds) && milliseconds >= 0)
        impl->syncLatency[impl->localSlot].record(
            static_cast<int>(std::min<double>(std::round(milliseconds), LatencySample::maximum)));
}
const std::string& Session::identity() const {
    return impl->identity;
}
Phase Session::phase() const {
    return impl->state;
}
unsigned Session::slot() const {
    return impl->localSlot;
}
unsigned Session::players() const {
    return impl->playerCount;
}
unsigned Session::connectedMask() const {
    return impl->activeMask;
}
bool Session::isHost() const {
    return impl->hosting;
}
ModStatus Session::modStatus() const {
    return impl->modAdvisory;
}
const std::optional<ModDifference>& Session::modFailure() const {
    return impl->modFailure;
}
const std::string& Session::error() const {
    return impl->failure;
}
const std::optional<CompatibilityFailure>& Session::compatibilityFailure() const {
    return impl->compatibilityFailure;
}
const Start& Session::settings() const {
    return impl->startSettings;
}
std::optional<std::uint32_t> Session::verifiedTick() const {
    return impl->verified;
}
std::uint16_t Session::port() const {
    return impl->boundPort;
}
TransportResources Session::resources() const {
    TransportResources out;
    out.worldSnapshots = impl->worldSnapshots;
    out.deltaSnapshots = impl->deltaSnapshots;
    out.rawWorldBytes = impl->rawWorldBytes;
    out.wireWorldBytes = impl->wireWorldBytes;
    out.fullWorldBytes = impl->fullWorldBytes;
    out.comparedWorldBytes = impl->comparedWorldBytes;
    out.connections = impl->listener != nullptr;
    const auto observe = [&out](const auto& p) {
        if (!p)
            return;
        ++out.connections;
        out.queuedBytes += p->queuedBytes();
        out.receiveCapacity +=
            p->pipe ? p->pipe->receiveCapacity.load(std::memory_order_acquire) : 0;
        out.cachedWorldBytes += p->cachedBytes();
        out.inFlightBytes += p->inFlightBytes();
        if (p->pipe) {
            const auto& world = p->pipe->world;
            out.inFlightStates += world.flightStates.load();
            out.coalescedInputs += p->coalescedInputs + p->pipe->coalescedInputs.load();
            out.deliveryWindow += p->window();
            out.oldestWorldMs = std::max<std::uint64_t>(out.oldestWorldMs, world.oldestMs.load());
            out.worldBytes += world.worldBytes.load();
            out.worldSnapshots += world.snapshots.load();
            out.deltaSnapshots += world.deltas.load();
            out.rawWorldBytes += world.raw.load();
            out.wireWorldBytes += world.wire.load();
            out.fullWorldBytes += world.full.load();
            out.comparedWorldBytes += world.compared.load();
        }
        if (p->pending)
            out.worldBytes += p->pending->bytes.capacity();
    };
    for (const auto& p : impl->peers)
        observe(p);
    for (const auto& p : impl->incoming)
        observe(p);
    if (impl->receivedState)
        out.worldBytes += impl->receivedState->bytes.capacity();
    return out;
}
} // namespace isaac::lan
