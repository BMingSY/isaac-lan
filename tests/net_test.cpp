#include "net/session.h"
#include "net/lockstep.h"
#include "net/datagram_protocol.h"
#include "net/host_resolution.h"
#include <enet/enet.h>
#include "compat/challenges/catalog.h"
#include "core/room_options.h"
#include "runtime/progression.h"
#include "net/compression.h"
#include "net/peer.h"
#include "net/wire_codec.h"
#include "net/world_shards.h"
#include "test_support.h"
#include "support/combat_records.h"
#include "support/account_datagrams.h"
#include "udp_relay.h"
#include <winsock2.h>
#include <windows.h>
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <functional>
#include <memory>
#include <psapi.h>
#include <random>
#include <source_location>
using namespace isaac::lan;
namespace {
constexpr auto testVersion = "0.6.0";
constexpr std::uint16_t legacyProtocolVersion = 45;
struct TestSession : Session {
    explicit TestSession(std::string version = testVersion) : Session(std::move(version)) {}
    explicit TestSession(isaac::ModManifest manifest)
        : Session(testVersion, nullptr, nullptr, false, std::move(manifest)) {}
};
isaac::ModManifest modList(bool host) {
    auto digest = [](char value) { return std::string(64, value); };
    isaac::ModManifest manifest{digest(host ? 'a' : 'b'), digest('c'), {}};
    for (unsigned i = 0; i < 100; ++i)
        manifest.packages.push_back({digest('1'), {}, "Shared " + std::to_string(i)});
    manifest.packages.push_back({digest(host ? '2' : '3'), "123", "道具提示"});
    manifest.packages.push_back({digest(host ? '4' : '5'), {}, host ? "GoodTrip" : "Map Radar"});
    return manifest;
}
void checkModList(const Session& client) {
    const auto& failure = client.modFailure();
    using Names = std::vector<std::string>;
    require(failure && failure->kind == isaac::ModDifference::Kind::files &&
                failure->missing == Names{"GoodTrip"} && failure->extra == Names{"Map Radar"} &&
                failure->changed == Names{"道具提示"},
            "Missing, extra or changed Mod lost in transit");
}
LobbyAccess testAccess() {
    LobbyAccess access{{0, 1, 2, 3, 7, 23}, {{1001, 3}}, {0, 1, 2, 3, 7, 23}};
    for (const auto& definition : isaac::compat::challenges::definitions)
        access.rules.push_back({definition.id, definition.version});
    std::sort(access.rules.begin(), access.rules.end());
    return access;
}
template <class F>
void until(F f, const std::source_location location = std::source_location::current()) {
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(8);
    while (!f()) {
        if (std::chrono::steady_clock::now() >= deadline)
            throw std::runtime_error("Test timed out at line " + std::to_string(location.line()));
        Sleep(0);
    }
}
struct Group {
    std::array<std::unique_ptr<TestSession>, maxPlayers> peers;
    std::unique_ptr<UdpRelay> relay;
    unsigned count;
    explicit Group(unsigned n, std::uint8_t difficulty = 0, const char* address = "127.0.0.1",
                   RunRules rules = {}, std::array<std::uint16_t, maxPlayers> characters = {},
                   bool relayed = false, std::array<const char*, maxPlayers> addresses = {})
        : count(n) {
        for (unsigned i = 0; i < n; ++i)
            peers[i] = std::make_unique<TestSession>();
        require(peers[0]->host(0, "state-test", "host-mods", testAccess()), "Host failed");
        if (relayed)
            relay = std::make_unique<UdpRelay>(peers[0]->port());
        for (unsigned i = 1; i < n; ++i) {
            require(peers[i]->join(addresses[i] ? addresses[i] : address,
                                   relay ? relay->port : peers[0]->port(), "state-test", {},
                                   "cosmetic-mods", testAccess()),
                    "Join failed");
            // Seat assignment follows accepted connections, not thread start order.
            until([&] {
                poll();
                return peers[i]->phase() == Phase::lobby;
            });
            require(peers[i]->slot() == i, "Connection received the wrong seat");
        }
        until([&] {
            poll();
            return std::all_of(peers.begin(), peers.begin() + n,
                               [&](const auto& peer) { return peer->players() == n; });
        });
        Start start;
        start.seed = "YV039KQF";
        start.difficulty = difficulty;
        start.rules = rules;
        start.characters = characters;
        if (rules.id) {
            require(peers[0]->configureRules(rules), "Rule configuration failed");
            until([&] {
                poll();
                return std::all_of(peers.begin(), peers.begin() + n,
                                   [&](const auto& peer) { return peer->rules() == rules; });
            });
            if (rules.character != RunRules{}.character)
                start.characters.fill(rules.character);
            for (unsigned i = 0; i < n; ++i)
                require(peers[i]->choose({start.characters[i], true}), "Rule choice failed");
            until([&] {
                poll();
                for (unsigned i = 0; i < n; ++i)
                    if (!peers[0]->choices()[i].ready)
                        return false;
                return true;
            });
        }
        require(peers[0]->start(start), "Start failed");
        until([&] {
            poll();
            return std::all_of(peers.begin(), peers.begin() + n,
                               [](const auto& p) { return p->phase() == Phase::running; });
        });
    }
    void poll() {
        for (unsigned i = 0; i < count; ++i)
            if (peers[i]) {
                peers[i]->poll();
                if (peers[i]->phase() == Phase::failed)
                    throw std::runtime_error(peers[i]->error());
            }
    }
    void ready() {
        for (unsigned i = 0; i < count; ++i)
            require(peers[i]->ready(), "Ready failed");
        poll();
    }
    Frame step(unsigned sequence) {
        require(peers[0]->submit(sequence, {}), "Host submit failed");
        std::optional<Frame> frame;
        until([&] {
            poll();
            frame = peers[0]->take();
            return frame.has_value();
        });
        peers[0]->completed(frame->tick);
        return *frame;
    }
    void publish(unsigned tick, std::size_t length = 6507) {
        WorldState state;
        state.tick = tick;
        state.connected = peers[0]->connectedMask();
        const auto consumed = peers[0]->inputSequences();
        state.bytes.resize(length);
        for (std::size_t i = 0; i < length; ++i)
            state.bytes[i] = static_cast<unsigned char>(i + tick);
        for (unsigned slot = 1; slot < count; ++slot) {
            state.inputSequence = consumed[slot];
            require(peers[0]->publish(slot, state), "Publish failed");
        }
    }
};
void greedSettings() {
    for (std::uint8_t difficulty : {2, 3}) {
        Group g(2, difficulty);
        for (unsigned i = 0; i < g.count; ++i)
            require(g.peers[i]->settings().difficulty == difficulty,
                    "Greed lobby start lost its difficulty");
        g.ready();
        g.step(0);
        Stage first{1, 2, 0, 0, false, {}, {}};
        require(g.peers[0]->beginStage(first), "Greed first floor event failed");
        std::optional<Stage> event;
        until([&] {
            g.poll();
            event = g.peers[1]->takeStage();
            return event.has_value();
        });
        require(*event == first, "Greed first floor event changed");
        // The native client is still loading floor 2 when the host prepares
        // floor 7. Polling and reading world views must leave its event intact
        // until runtime can consume it with a ready native roster.
        Stage terminal{2, 7, 0, 0, true, {}, {}};
        terminal.seeds.fill(0x12345678);
        require(g.peers[0]->beginStage(terminal), "Greed consecutive floor event failed");
        g.step(1);
        g.publish(1);
        std::optional<WorldState> world;
        until([&] {
            g.poll();
            return g.peers[1]->hasPendingState(terminal.epoch);
        });
        require(!g.peers[1]->hasPendingState(first.epoch), "Older epoch matched a future view");
        world = g.peers[1]->takeState();
        require(world && world->epoch == terminal.epoch &&
                    !g.peers[1]->hasPendingState(terminal.epoch),
                "Inspecting a queued view consumed or retained it");
        require(g.peers[1]->worldEpoch() == terminal.epoch,
                "Delayed Greed floor event lost its epoch");
        event = g.peers[1]->takeStage();
        require(event && *event == terminal && !g.peers[1]->takeStage(),
                "Delayed Greed floor event was lost or replayed during loading");
        const auto identity = g.peers[1]->identity();
        g.peers[1]->close();
        until([&] {
            g.poll();
            return g.peers[0]->connectedMask() == 1;
        });
        g.step(2);
        g.peers[1] = std::make_unique<TestSession>();
        require(g.peers[1]->join("127.0.0.1", g.peers[0]->port(), "state-test", identity, {},
                                 testAccess()),
                "Greed guest could not rejoin");
        until([&] {
            g.poll();
            return g.peers[1]->phase() == Phase::waiting;
        });
        Start checkpoint = g.peers[0]->settings();
        checkpoint.snapshot.assign(4097, difficulty);
        require(g.peers[0]->checkpoint(checkpoint, 3), "Greed checkpoint failed");
        until([&] {
            g.poll();
            return g.peers[1]->phase() == Phase::running;
        });
        require(g.peers[1]->settings().difficulty == difficulty &&
                    g.peers[1]->settings().snapshot == checkpoint.snapshot,
                "Greed rejoin lost its mode or current-floor checkpoint");
    }
}
void modMismatch() {
    for (bool account : {false, true}) {
        constexpr std::uint64_t owner = 0x110000100000010, member = owner + 1;
        auto bus = std::make_shared<AccountDatagrams::Network>();
        const auto route = [&](auto id) {
            return account ? std::make_shared<AccountDatagrams>(bus, owner, id, id) : nullptr;
        };
        TestSession host(modList(true)), guest(modList(false));
        require(host.host(0, "build", "host", testAccess(), route(owner), {},
                          isaac::SyncMode::lockstep),
                "Cannot host Mod diagnostics");
        require(
            guest.join("127.0.0.1", host.port(), "build", {}, "guest", testAccess(), route(member)),
            "Cannot connect mismatched client");
        const auto reject = [&](TestSession& peer) {
            until([&] {
                host.poll();
                peer.poll();
                return peer.phase() == Phase::failed;
            });
            require(host.phase() == Phase::lobby && host.players() == 1 && !host.modFailure(),
                    "Mod report affected the room");
        };
        reject(guest);
        checkModList(guest);
        require(guest.reconnect() && !guest.modFailure(), "Retry retained a stale Mod list");
        reject(guest);
        checkModList(guest);
        if (!account) {
            auto manifest = modList(true);
            TestSession reordered(manifest);
            require(
                reordered.join("127.0.0.1", host.port(), "build", {}, "reordered", testAccess()),
                "Cannot connect reordered client");
            reject(reordered);
            require(reordered.modFailure() &&
                        reordered.modFailure()->kind == isaac::ModDifference::Kind::order,
                    "Order-only mismatch lost in transit");
            manifest.registrations = std::string(64, 'd');
            TestSession different(manifest);
            require(different.join("127.0.0.1", host.port(), "build", {}, "changed", testAccess()),
                    "Cannot connect with different registrations");
            reject(different);
            require(different.modFailure() &&
                        different.modFailure()->kind == isaac::ModDifference::Kind::registration,
                    "Missing registration incorrectly reported as order");
        }
    }
}
void lockstep() {
    TestSession host, guest, rejected;
    const RunRules external{isaac::externalRuleBase, 1, 0, 0, true, 0, 17};
    auto access = testAccess();
    access.rules.push_back(
        {external.id, external.version, external.contract, isaac::SyncModes::both});
    auto guestAccess = access;
    guestAccess.rules.back().modes = isaac::SyncModes::stateOnly;
    const auto open = host.host(0, "build", "same", access, {}, {}, isaac::SyncMode::lockstep);
    require(open && host.lockstep(), "Lockstep unavailable");
    require(!Lockstep::canSubmit(3, 0, -1) && Lockstep::canSubmit(3, 0, 60) &&
                Lockstep::canSubmit(6, 0, 150) && !Lockstep::canSubmit(7, 0, 150),
            "The input window did not cover the round trip");
    require(!Lockstep::canSubmit(12, 0, 65534) && !Lockstep::canSubmit(7, 3, 10) &&
                Lockstep::canSubmit(7, 5, 10),
            "An improved path discarded in-flight inputs or allowed unbounded lead");
    require(rejected.join("127.0.0.1", host.port(), "build", {}, "different", testAccess()),
            "Mismatch connection failed");
    until([&] {
        host.poll();
        rejected.poll();
        return rejected.phase() == Phase::failed;
    });
    require(host.phase() == Phase::lobby && host.players() == 1, "Mod mismatch consumed a seat");
    require(rejected.modFailure() &&
                rejected.modFailure()->kind == isaac::ModDifference::Kind::unchecked,
            "Unreadable Mod list was reported as a known mismatch");
    require(host.configureRules(external), "Host cannot preselect a dual-mode rule");
    require(guest.join("127.0.0.1", host.port(), "build", {}, "same", guestAccess), "Join failed");
    const auto poll = [&] {
        host.poll();
        guest.poll();
        if (host.phase() == Phase::failed || guest.phase() == Phase::failed)
            throw std::runtime_error(host.error() + guest.error());
    };
    until([&] {
        poll();
        return host.players() == 2 && guest.players() == 2;
    });
    require(guest.lockstep(), "Guest did not adopt host mode");
    require(guest.rules() == external && !host.configureRules(external) &&
                !guest.rulesAvailable(external) && !guest.choose({0, true}) &&
                !host.choose({0, true}),
            "The state-only guest could start the host's lockstep challenge");
    const RunRules challenge{1002, 1, 65535, 0, true};
    require(host.configureRules(challenge) && guest.rulesAvailable(challenge),
            "Lockstep rejected an available challenge");
    require(!host.configureRules(RunRules{1002, 2}), "Unregistered version accepted");
    Start settings;
    settings.rules = challenge;
    settings.seed = "YV039KQF";
    settings.rules.options = isaac::roomOptions::lootRoll | isaac::roomOptions::ordinaryRooms;
    require(host.configureRules(settings.rules) && !guest.configureRules({}),
            "Room rules did not remain host-controlled");
    until([&] {
        poll();
        return guest.rules() == settings.rules;
    });
    require(host.choose({0, true}) && guest.choose({0, true}), "Room rule choices failed");
    until([&] {
        poll();
        return host.choices()[1].ready;
    });
    require(host.start(settings), "Lockstep start failed");
    until([&] {
        poll();
        return guest.phase() == Phase::running;
    });
    require(guest.settings().rules == settings.rules, "Start lost the room rules");
    require(host.ready() && guest.ready(), "Not ready");
    require(!host.captureRequested(1) && !host.publish(1, {}), "Published a world in lockstep");
    const std::string action(maxCommunicationSize, '\0');
    require(!guest.scheduleAction(action) && !host.scheduleAction("") &&
                !host.scheduleAction(action + "x") && host.scheduleAction(action) &&
                !host.scheduleAction("overlap"),
            "Unbounded or unauthorized lockstep action");
    const InputRoom room{0, 84, 0}, guestRoom{0, 87, 1};
    for (unsigned i = 0; i < 3; ++i) {
        InputFrame local;
        local.values[0] = i + 1;
        require(host.submit(i, local, room) && !host.take(), "Simulated without guest input");
    }
    require(!host.inputDue() && !host.submit(3, {}), "Unbounded input lead");
    InputFrame remote;
    remote.triggered = 1;
    remote.pointer = {true, 17, 2};
    for (unsigned i = 0; i < 3; ++i)
        require(guest.submit(i, i == 1 ? remote : InputFrame{}, guestRoom), "Guest input failed");
    for (unsigned i = 0; i < 3; ++i) {
        std::optional<Frame> a, b;
        until([&] {
            poll();
            a = host.take();
            return a.has_value();
        });
        require(a->tick == i && a->inputs[0].values[0] == i + 1 &&
                    a->inputs[1] == (i == 1 ? remote : InputFrame{}),
                "Merged or lost input edges");
        until([&] {
            poll();
            b = guest.take();
            return b.has_value();
        });
        require(a->inputRooms[0] == room && a->inputRooms[1] == guestRoom,
                "Changed a seat's input context");
        require(a->action == (i == 0 ? action : "") && *a == *b && !guest.take(),
                "Frame or action mismatch or replay");
        host.completed(i, 42);
        guest.completed(i, i == 2 ? 43 : 42);
    }
    require(host.submit(3, {}) && guest.submit(3, {}), "Window did not reopen");
    until([&] {
        poll();
        return host.take().has_value();
    });
    until([&] {
        host.poll();
        guest.poll();
        require(!guest.take(), "Simulated beyond mismatch");
        return guest.phase() == Phase::failed;
    });
    require(guest.error().find("第 2 帧") != std::string::npos, "Missing divergence tick");
    until([&] {
        host.poll();
        return host.connectedMask() == 1;
    });
    require(host.phase() == Phase::running && !guest.resumeLockstep() && guest.reconnect(),
            "Desync should isolate and rebuild only the divergent peer");
}
void replayWindow() {
    // Raw packets exceed this budget. Compare exact bytes at block edges,
    // across the hot tail and after jumping between two readers.
    LockstepHistory compressed(128 * 1024);
    auto packet = [](unsigned tick) {
        Writer w(Message::lockstepFrame);
        w.u32(tick);
        w.bytes.resize(300 + tick % 11, 42);
        return w;
    };
    for (unsigned tick = 0; tick < 2048; ++tick) {
        compressed.append(tick, packet(tick));
        compressed.complete(tick, tick * 123ull);
    }
    require(compressed.available(0, 2048), "Compressed baseline was evicted");
    for (unsigned tick : {0u, 127u, 128u, 129u, 2000u, 2047u, 2u, 550u})
        require(compressed.at(tick).bytes == packet(tick).bytes &&
                    compressed.digest(tick) == tick * 123ull,
                "Compressed packet or digest changed");

    LockstepHistory small(512);
    for (unsigned tick = 0; tick < 10; ++tick) {
        small.append(tick, Writer(Message::lockstepFrame, 128));
        small.complete(tick, tick + 1);
    }
    require(!small.available(0, 10) && small.available(9, 10) && small.available(10, 10) &&
                !small.available(11, 10) && small.digest(9) == 10,
            "History eviction lost the live suffix or accepted an incomplete baseline");
    ReplayCursor expired;
    expired.sent = 1;
    expired.acknowledge(1, 1, small);
    require(expired.fallback, "Evicted digest was accepted");

    LockstepHistory history;
    ReplayCursor cursor;
    constexpr auto end = ReplayCursor::window + ReplayCursor::reportPeriod;
    for (unsigned tick = 0; tick < end; ++tick) {
        history.append(tick, Writer(Message::lockstepFrame));
        history.complete(tick, tick == end - 1 || tick == 0 ? 123 : 0);
        if (cursor.canSend(tick + 1))
            ++cursor.sent;
    }
    require(cursor.sent == ReplayCursor::window && !cursor.caughtUp(cursor.sent),
            "A slow guest exceeded replay credit or took control without a digest");
    cursor.acknowledge(1, 123, history);
    require(!cursor.caughtUp(cursor.sent), "An old digest allowed control");
    cursor.acknowledge(ReplayCursor::reportPeriod, 0, history);
    while (cursor.canSend(end))
        ++cursor.sent;
    require(cursor.sent == end && !cursor.caughtUp(end), "An empty digest allowed control");
    cursor.acknowledge(end, 123, history);
    require(cursor.caughtUp(end) && !cursor.caughtUp(end + 1),
            "Handoff ignored untransmitted frames");
}

void lockstepRecoveryCase(const RunRules& rules) {
    const bool transient = rules.transient;
    auto hostAccess = testAccess(), guestAccess = testAccess();
    if (rules.contract) {
        hostAccess.rules.push_back(
            {rules.id, rules.version, rules.contract, isaac::SyncModes::both});
        guestAccess.rules.push_back(
            {rules.id, rules.version, rules.contract, isaac::SyncModes::lockstepOnly});
    }
    TestSession host(modList(true)), survivor;
    auto returning = std::make_unique<TestSession>();
    bool rejectingReplay = false;
    require(host.host(0, "build", "same", hostAccess, {}, {}, isaac::SyncMode::lockstep),
            "Cannot host lockstep");
    auto poll = [&] {
        for (auto* peer : {&host, &survivor, returning.get()}) {
            peer->poll();
            if (peer->phase() == Phase::failed && !(rejectingReplay && peer == returning.get()))
                throw std::runtime_error(peer->error());
        }
    };
    for (auto* peer : {returning.get(), &survivor}) {
        require(peer->join("127.0.0.1", host.port(), "build", {}, "same", guestAccess),
                "Join failed");
        until([&] {
            poll();
            return peer->phase() == Phase::lobby && peer->players() == host.players();
        });
    }
    Start settings;
    settings.seed = "YV039KQF";
    settings.characters = {0, 1, 2};
    if (transient) {
        settings.rules = rules;
        require(host.configureRules(settings.rules), "Transient rules rejected");
        until([&] {
            poll();
            return returning->rules() == settings.rules && survivor.rules() == settings.rules;
        });
        require(host.choose({0, true}) && returning->choose({1, true}) &&
                    survivor.choose({2, true}),
                "Transient character choice failed");
        until([&] {
            poll();
            return host.choices()[1].ready && host.choices()[2].ready;
        });
    } else
        settings.snapshot.assign(12000, 3);
    require(host.start(settings), "Lockstep start failed");
    const auto identity = returning->identity();
    using Clock = std::chrono::steady_clock;
    Lockstep timing;
    const auto start = Clock::now();
    InputFrame bomb;
    bomb.triggered = 1;
    timing.submit(0, 0, {0, {}, {}});
    require(!timing.assemble(2, 0, 3, start), "No jitter allowance");
    require(!timing.assemble(2, 0, 3, start + std::chrono::milliseconds(90)), "Early cutoff");
    const auto neutral = timing.assemble(2, 0, 3, start + std::chrono::milliseconds(150));
    require(neutral && neutral->inputs[1] == InputFrame{} && !timing.submit(1, 1, {0, bomb, {}}),
            "Late bomb replaced confirmed input");
    timing.submit(0, 1, {1, {}, {}});
    require(timing.assemble(2, 1, 3, start + std::chrono::milliseconds(180)) &&
                timing.shouldPark(1, start + std::chrono::seconds(2)),
            "Continuous lag stalled the other player");
    const auto loaded = start + std::chrono::seconds(3);
    require(!timing.shouldPark(1, loaded, false) &&
                !timing.shouldPark(1, loaded + std::chrono::milliseconds(50)),
            "Loading counted as a disconnected seat");
    require(timing.submit(1, 2, {3, bomb, {}}), "Timely input was not accepted after lag");
    timing.submit(0, 2, {2, {}, {}});
    const auto skipped = timing.assemble(2, 2, 3, loaded);
    timing.submit(0, 3, {3, {}, {}});
    const auto timely = timing.assemble(2, 3, 3, loaded);
    require(skipped && skipped->inputs[1] == InputFrame{} && timely && timely->inputs[1] == bomb &&
                !timing.shouldPark(1, loaded + std::chrono::seconds(2)),
            "Closing an input gap duplicated a button edge or left the player parked");

    until([&] {
        poll();
        return survivor.phase() == Phase::running && returning->phase() == Phase::running;
    });
    for (auto* peer : {&host, &survivor, returning.get()})
        require(peer->ready(), "Not ready");
    std::vector<Frame> frames;
    auto complete = [&](Session& peer, const Frame& frame, bool corrupt = false) {
        require(frame == frames.at(frame.tick), "Playback changed frame, command or presence");
        peer.completed(frame.tick, corrupt ? 777 : (frame.tick % 10 == 0 ? frame.tick + 1 : 0));
    };
    auto advance = [&](bool connected) {
        const auto tick = static_cast<std::uint32_t>(frames.size());
        require(host.submit(tick, {}) && survivor.submit(tick, {}), "Healthy player stalled");
        if (connected && returning->inputDue())
            require(returning->submit(returning->inputTick(), bomb), "Live input failed");
        std::optional<Frame> frame;
        until([&] {
            poll();
            frame = host.take();
            return frame.has_value();
        });
        require(frame->tick == tick && (frame->connected & 5) == 5, "Lost a healthy player");
        frames.push_back(*frame);
        complete(host, *frame);
        for (auto* guest : {&survivor, returning.get()}) {
            if (!connected && guest == returning.get())
                continue;
            until([&] {
                poll();
                frame = guest->take();
                return frame.has_value();
            });
            complete(*guest, *frame);
        }
    };
    advance(true);
    const auto run = host.runId();
    for (unsigned pass = 0; pass < 3; ++pass) {
        returning->close();
        until([&] {
            poll();
            return host.connectedMask() == 5;
        });
        require(host.scheduleAction("recorded") && survivor.command(Command::pause),
                "Could not queue controls during loss");
        for (unsigned i = 0; i < 68; ++i) {
            advance(false);
            require(frames.back().connected == 5 && frames.back().inputs[1] == InputFrame{},
                    "Absent seat was active");
        }
        require(host.runId() == run && host.phase() == Phase::running &&
                    survivor.phase() == Phase::running,
                "Drop interrupted survivors");
        if (!pass) {
            for (const auto& id : {newPlayerIdentity(), identity}) {
                TestSession rejected(modList(false));
                require(
                    rejected.join("127.0.0.1", host.port(), "build", id, "different", testAccess()),
                    "Rejection test connection failed");
                until([&] {
                    poll();
                    rejected.poll();
                    return rejected.phase() == Phase::failed;
                });
                require(host.phase() == Phase::running, "Rejected connection broke host");
                if (id == identity)
                    checkModList(rejected);
                else
                    require(!rejected.modFailure(), "Unknown player received the Mod list");
            }
            if (rules.contract) {
                auto changed = guestAccess;
                changed.rules.back().modes = isaac::SyncModes::stateOnly;
                TestSession incompatible;
                require(
                    incompatible.join("127.0.0.1", host.port(), "build", identity, "same", changed),
                    "Cannot test changed rule capabilities");
                until([&] {
                    poll();
                    incompatible.poll();
                    return incompatible.phase() == Phase::failed;
                });
                require(host.connectedMask() == 5 && host.runId() == run,
                        "Incompatible replay reclaimed the seat");
            }
            require(returning->resumeLockstep(), "Cannot keep live simulator");
        } else {
            returning = std::make_unique<TestSession>();
            require(
                returning->join("127.0.0.1", host.port(), "build", identity, "same", guestAccess),
                "Fresh client cannot reclaim the original identity");
        }
        until([&] {
            poll();
            return returning->phase() == Phase::running && returning->replaying();
        });
        require(returning->slot() == 1 && returning->runId() == run &&
                    returning->rules() == settings.rules &&
                    returning->settings().rules == settings.rules &&
                    returning->settings().characters == settings.characters &&
                    !returning->inputDue(),
                "Wrong replay identity, rules or premature control");
        if (pass)
            require(returning->settings().snapshot == settings.snapshot && returning->ready(),
                    "Missing original baseline");
        unsigned replayed = 0;
        rejectingReplay = transient && pass == 2;
        until([&] {
            poll();
            while (auto frame = returning->take()) {
                require(frame->tick == replayed + (pass ? 0 : 1), "Replay cursor changed");
                ++replayed;
                complete(*returning, *frame, pass == 2 && frame->tick == 10);
            }
            return pass == 2 ? returning->phase() == (transient ? Phase::failed : Phase::waiting)
                             : !returning->replaying() &&
                                   returning->verifiedTick() == host.verifiedTick();
        });
        if (pass == 2)
            break;
        for (unsigned i = 0; i < 16; ++i)
            advance(true);
        require(frames.back().connected == 7 && frames.back().inputs[1] == bomb &&
                    host.runId() == run,
                "Did not restore control at the agreed tick");
    }
    if (transient) {
        require(!host.needsLockstepRestore() && host.runId() == run &&
                    survivor.phase() == Phase::running && host.connectedMask() == 5,
                "A failed transient replay interrupted the other players");
        returning->close();
        advance(false);
        return;
    }
    // A repeatable mismatch may only start a common reload at a safe point.
    require(!host.needsLockstepRestore(), "Restore began before the exit completed");
    returning->lockstepAtMenu();
    until([&] {
        poll();
        return host.needsLockstepRestore();
    });
    advance(false);
    host.restoreLockstep();
    until([&] {
        poll();
        return survivor.phase() == Phase::waiting;
    });
    require(!host.saveLockstepCheckpoint(settings.metadata()), "Accepted empty checkpoint");
    settings.snapshot.assign(12000, 7);
    require(host.saveLockstepCheckpoint(settings) && !host.saveLockstepCheckpoint(settings),
            "Did not freeze a single checkpoint");
    host.lockstepAtMenu();
    for (unsigned i = 0; i < 10; ++i) {
        poll();
        require(host.phase() == Phase::waiting, "Resumed before all peers reached the menu");
    }
    survivor.lockstepAtMenu();
    until([&] {
        poll();
        return host.runId() != run && survivor.phase() == Phase::running &&
               returning->phase() == Phase::running;
    });
    for (auto* peer : {&host, &survivor, returning.get()})
        require(peer->settings().snapshot == settings.snapshot && peer->ready(),
                "Shared recovery lost its archive");
    frames.clear();
    advance(true);
    // Stop polling the host until a guest's next input is waiting in its receive queue.
    require(survivor.submit(1, {}), "Cannot queue guest input before save and exit");
    const auto bytes = Lockstep::input(host.runId(), {1, {}, {}}).bytes.size();
    until([&] { return host.resources().receiveCapacity >= bytes; });
    const auto roster = host.connectedMask();
    host.finish();
    until([&] {
        host.poll();
        require(host.connectedMask() == roster, "Late input removed a guest during save and exit");
        return host.phase() == Phase::closed;
    });
}
void lockstepRecovery() {
    replayWindow();
    lockstepRecoveryCase({});
    lockstepRecoveryCase({1002, 1, 65535, 0, true});
    lockstepRecoveryCase({isaac::externalRuleBase, 1, 65535, 0, true, 0, 17});
}
void codec() {
    Writer strings(Message::world);
    const std::string_view binary("a\0b", 3);
    strings.string(binary);
    require(strings.bytes == std::vector<std::uint8_t>(
                                 {static_cast<std::uint8_t>(Message::world), 0, 3, 'a', 0, 'b'}),
            "Borrowed string writer changed protocol bytes");
    Reader borrowed(strings.bytes), owned(strings.bytes);
    borrowed.u8();
    owned.u8();
    require(borrowed.stringView() == binary && owned.string() == binary,
            "Borrowed or owned string reader changed bytes");
    borrowed.finish();
    owned.finish();
    for (const auto seats : {1u, 2u, 4u, maxPlayers}) {
        std::array<std::uint16_t, maxPlayers> characters{};
        for (unsigned i = 0; i < seats; ++i)
            characters[i] = static_cast<std::uint16_t>(300 + i);
        Writer wait(Message::waitFloor);
        writeCharacters(wait, std::span(characters).first(seats), 1);
        require(wait.bytes.size() == 3 + seats * sizeof(std::uint16_t),
                "Waiting roster encoded unused seats");
        auto restored = characters;
        restored.fill(65535);
        Reader roster(std::span(wait.bytes).subspan(1));
        unsigned humans;
        require(readCharacters(roster, restored, humans) == seats && humans == 1 &&
                    restored == characters,
                "Compact roster retained a departed player's character");
        roster.finish();
    }
    for (const auto& invalid : std::vector<std::vector<std::uint8_t>>{
             {0}, {1}, {maxPlayers + 1}, {2, 0, 7}, {1, 0, 0, 0}, {1, 2, 0, 0}, {2, 1, 0, 0}}) {
        rejects(
            [&] {
                std::array<std::uint16_t, maxPlayers> characters{};
                Reader roster(invalid);
                unsigned humans;
                readCharacters(roster, characters, humans);
            },
            "Invalid or truncated character roster was accepted");
    }
    StateCompression compression;
    std::vector<std::uint8_t> plain(512000, 42);
    const auto compact = compression.compress(plain);
    require(compact.size() < plain.size() / 10 && compression.expand(compact) == plain,
            "Independent snapshot compression failed");
    auto corrupt = compact;
    corrupt[1] = 0xff;
    bool tooLarge = false;
    try {
        compression.expand(corrupt);
    } catch (const std::exception&) {
        tooLarge = true;
    }
    require(tooLarge, "Compressed state could allocate an unbounded replica");
    Writer w(Message::world);
    w.u32(0x12345678);
    w.blob(std::vector<std::uint8_t>(409, 0x55));
    for (unsigned length = 1; length < w.bytes.size(); ++length) {
        bool rejected = false;
        try {
            Reader r(std::span(w.bytes).first(length));
            r.u8();
            r.u32();
            r.blob();
            r.finish();
        } catch (const std::exception&) {
            rejected = true;
        }
        require(rejected, "Truncated state packet accepted");
    }
    Reader r(w.bytes);
    r.u8();
    require(r.u32() == 0x12345678 && r.blob().size() == 409, "State codec failed");
    r.finish();
    Reader view(w.bytes);
    view.u8();
    view.u32();
    const auto borrowedBlob = view.blobView();
    require(borrowedBlob.size() == 409 && borrowedBlob.data() == w.bytes.data() + 9,
            "Blob view copied or changed the packet payload");
    view.finish();
    Reader limited(std::span(w.bytes).subspan(5));
    rejects([&] { limited.blobView(408); }, "Borrowed blob bypassed its channel size limit");
    std::puts("PASS bounded state codec rejects truncated packets");
}
void udpLossRecoveryImpl(bool large) {
    Group g(2, 0, "127.0.0.1", {}, {}, true);
    g.ready();
    g.step(0);
    std::mt19937 random(103);
    std::vector<std::uint8_t> data(large ? 100000 : 32000);
    const unsigned changingBytes = large ? 88000 : 2600;
    for (auto& byte : data)
        byte = static_cast<std::uint8_t>(random());
    const auto dependency = [&](unsigned tick) {
        std::vector<std::uint8_t> bytes(data.begin(), data.begin() + 4000);
        // Adjacent revisions while the previous reliable packet is in flight.
        bytes[0] = static_cast<std::uint8_t>(tick / 30);
        bytes[1] = static_cast<std::uint8_t>(tick % 30 == 0);
        return bytes;
    };
    if (large) {
        // Establish the shared baseline before the busy room starts changing
        // ~88 KiB per update. The smaller fixture also covers lossy bootstrap.
        WorldState initial;
        initial.connected = 3;
        initial.bytes = data;
        initial.stable = dependency(0);
        require(g.peers[0]->publish(1, initial), "Large baseline rejected");
        bool applied = false;
        until([&] {
            g.poll();
            if (auto arrived = g.peers[1]->takeState()) {
                require(arrived->bytes == data, "Large baseline changed bytes");
                g.peers[1]->applied(arrived->tick);
                applied = true;
            }
            return applied && g.peers[0]->resources().inFlightStates == 0;
        });
    }
    g.relay->impaired.store(true);
    constexpr auto actionBit = 1u << isaac::input::action::item;
    unsigned actions = 0, received = 0, lastTick = 0, largestGap = 0;
    unsigned largestGapFrom = 0, largestGapTo = 0;
    const auto collect = [&] {
        g.poll();
        if (auto arrived = g.peers[1]->takeState()) {
            require(arrived->tick > lastTick && arrived->bytes.size() == data.size() &&
                        arrived->bytes[0] == (arrived->tick & 255),
                    "UDP duplicate/reordering regressed or corrupted a snapshot");
            require(arrived->stable == dependency(arrived->tick),
                    "Lost/reordered dependency changed an authoritative view");
            for (unsigned i = 1; i < data.size(); ++i)
                require(arrived->bytes[i] ==
                            (data[i] ^ (arrived->tick > 60 && i < changingBytes
                                            ? static_cast<std::uint8_t>(arrived->tick)
                                            : 0)),
                        "Fragmented prefix recovery changed world bytes");
            if (arrived->tick - lastTick > largestGap) {
                largestGap = arrived->tick - lastTick;
                largestGapFrom = lastTick;
                largestGapTo = arrived->tick;
            }
            lastTick = arrived->tick;
            ++received;
            g.peers[1]->applied(arrived->tick);
        }
    };
    const auto publish = [&](unsigned sequence) {
        auto frame = g.step(sequence);
        actions += (frame.inputs[1].triggered & actionBit) != 0;
        WorldState state;
        state.tick = frame.tick;
        state.connected = 3;
        state.inputSequence = g.peers[0]->inputSequences()[1];
        state.bytes = data;
        state.stable = dependency(sequence);
        // A busy room changes enough data to fragment even prefix-compressed
        // frames. Exercise transitions between small and multi-datagram views.
        if (sequence > 60)
            for (unsigned i = 1; i < changingBytes; ++i)
                state.bytes[i] ^= static_cast<std::uint8_t>(sequence);
        state.bytes[0] = sequence;
        require(g.peers[0]->publish(1, state), "Impaired world rejected");
    };
    constexpr unsigned measurementTicks = 180, blackoutTicks = 30;
    const auto finalTick = measurementTicks + (large ? blackoutTicks : 0);
    unsigned measuredReceived = 0, measuredGap = 0;
    for (unsigned sequence = 1; sequence <= finalTick; ++sequence) {
        if (large && sequence == measurementTicks + 1)
            g.relay->stalled.store(true);
        const auto began = std::chrono::steady_clock::now();
        InputFrame input;
        input.values[isaac::input::action::moveRight] = sequence < 150 ? maxInputValue : 0;
        if (sequence <= 120 && sequence % 15 == 0)
            input.triggered = actionBit;
        require(g.peers[1]->submit(sequence - 1, input, InputRoom{0, 84, 0}),
                "Impaired input rejected");
        publish(sequence);
        do {
            collect();
            Sleep(1);
        } while (std::chrono::steady_clock::now() - began < std::chrono::milliseconds(33));
        if (sequence == measurementTicks) {
            measuredReceived = received;
            measuredGap = largestGap;
        }
    }
    std::printf(
        "UDP observed received=%u last=%u largest_gap=%u actions=%u dropped=%u duplicates=%u\n",
        received, lastTick, largestGap, actions, g.relay->dropped.load(),
        g.relay->duplicated.load());
    std::printf("UDP largest gap from=%u to=%u\n", largestGapFrom, largestGapTo);
    const auto delivery = g.peers[0]->resources();
    std::printf("UDP states=%llu delta=%llu raw=%llu wire=%llu\n",
                static_cast<unsigned long long>(delivery.worldSnapshots),
                static_cast<unsigned long long>(delivery.deltaSnapshots),
                static_cast<unsigned long long>(delivery.rawWorldBytes),
                static_cast<unsigned long long>(delivery.wireWorldBytes));
    if (large) {
        require(measuredReceived > 50 && measuredGap <= 15,
                "Large realtime views stalled despite recoverable datagram loss");
        require(g.relay->stalledDrops > 0 && lastTick < finalTick - blackoutTicks / 2,
                "Terminal blackout did not leave an outdated view to recover");
        g.relay->stalled.store(false);
        // Keep impairing the link after the measurement window. The final
        // publication is still allowed to be lost; subsequent views must recover.
        // After measuring normal loss, black out 30 ticks: a full reliable recovery
        // may still be retransmitting when the fixed sampling window ends.
        // Check terminal progress with the bounded wait, not a lastTick cutoff
        // that can fail before this recovery phase has even run.
        const auto beforeRecovery = lastTick;
        const auto recoveryBegan = std::chrono::steady_clock::now();
        unsigned sequence = finalTick;
        until([&] {
            publish(++sequence);
            collect();
            Sleep(33);
            return lastTick > finalTick;
        });
        std::printf("UDP final recovery before=%u after=%u elapsed_ms=%lld\n", beforeRecovery,
                    lastTick,
                    static_cast<long long>(std::chrono::duration_cast<std::chrono::milliseconds>(
                                               std::chrono::steady_clock::now() - recoveryBegan)
                                               .count()));
    } else
        require(received > 75 && lastTick > 165 && largestGap <= 12,
                "Lost fragments or baseline receipts stalled subsequent UDP snapshots");
    require(actions == 8, "Lost or duplicated a reliable one-shot action under UDP loss");
    require(g.relay->dropped > 20 && g.relay->duplicated > 20 && g.relay->maxBytes <= 1200,
            "Fixture did not exercise MTU-sized datagram loss and duplication");
    require(g.peers[0]->resources().inFlightStates <= WorldTransfer::maxInFlightStates,
            "Dropped receipts grew the UDP state cache");
    const Stage stage{1, 2, 0, 0, false, {}, {}};
    require(g.peers[0]->beginStage(stage), "Impaired floor event rejected");
    until([&] {
        g.poll();
        if (auto arrived = g.peers[1]->takeStage()) {
            require(*arrived == stage, "UDP floor recovery changed state");
            return true;
        }
        return false;
    });
    std::printf(
        "UDP received=%u last=%u largest_gap=%u actions=%u dropped=%u duplicates=%u mtu=%u\n",
        received, lastTick, largestGap, actions, g.relay->dropped.load(),
        g.relay->duplicated.load(), g.relay->maxBytes.load());
}
void udpLossRecovery() {
    udpLossRecoveryImpl(false);
}
void udpFragmentedRecovery() {
    // Opaque ~88 KiB changes exercise FEC, sequence-window crossings, paced
    // bursts and receipts while every seventh physical datagram is dropped.
    udpLossRecoveryImpl(true);
}
void loadingExit() {
    Group g(2);
    require(g.peers[0]->ready() && g.peers[0]->submit(0, {}), "Host setup failed");
    require(!g.peers[0]->take(), "Loading guest did not hold the initial frame");
    require(!g.peers[1]->command(Command::saveExit), "Guest could save the host run");
    require(g.peers[0]->command(Command::saveExit), "Host exit rejected while loading");
    const auto frame = g.peers[0]->take();
    require(frame && frame->tick == 0 && frame->commands[0] == Command::saveExit,
            "Initial readiness swallowed the host exit");
    require(!g.peers[0]->take(), "Host exit was consumed twice");
}
void loadingTimeout() {
    Group g(3);
    require(g.peers[0]->ready() && g.peers[0]->submit(0, {}), "Host setup failed");
    require(g.peers[1]->ready() && g.peers[1]->submit(0, {}), "Ready guest setup failed");
    const auto started = std::chrono::steady_clock::now();
    while (g.peers[0]->connectedMask() == 7) {
        // Keep the UDP peer responsive, but never acknowledge engine readiness.
        for (unsigned slot : {2u, 1u, 0u})
            g.peers[slot]->poll();
        require(g.peers[0]->phase() == Phase::running, "Loading timeout killed the host");
        require((g.peers[0]->connectedMask() & 3) == 3 && g.peers[1]->phase() == Phase::running,
                "Waiting for another loader disconnected an already ready guest");
        require(std::chrono::steady_clock::now() - started < std::chrono::seconds(65),
                "Unready peer was never removed");
        Sleep(10);
    }
    require(std::chrono::steady_clock::now() - started >= std::chrono::seconds(59),
            "Loading peer expired before its grace period");
    const auto frame = g.peers[0]->take();
    require(frame && frame->tick == 0 && frame->connected == 3,
            "Host did not resume after removing the unready peer");
}
void latencyHud() {
    Group g(3);
    g.ready();
    g.step(0);
    auto& host = *g.peers[0];
    auto& guest = *g.peers[1];
    auto& other = *g.peers[2];
    require(host.syncLatency(1) == -1 && guest.syncLatency(1) == -1,
            "New session inherited a response measurement");
    guest.recordSyncLatency(123.4);
    other.recordSyncLatency(234.6);
    until([&] {
        g.poll();
        return host.networkLatency(1) >= 0 && guest.networkLatency(1) >= 0 &&
               host.syncLatency(1) == 123 && other.syncLatency(1) == 123 &&
               host.syncLatency(2) == 235 && guest.syncLatency(2) == 235;
    });
    require(host.syncLatency(0) == -1 && host.syncLatency(4) == -1,
            "Host/invalid slot received a guest response");
    guest.recordSyncLatency(321);
    guest.recordSyncLatency(-1);
    guest.recordSyncLatency(std::numeric_limits<double>::quiet_NaN());
    require(guest.syncLatency(1) == 321, "Invalid sample poisoned the local reading");
    // Incoming host reports must not overwrite the guest's fresher local sample.
    g.poll();
    require(guest.syncLatency(1) == 321, "Host echo replaced a local response");
    until([&] {
        g.poll();
        return host.syncLatency(1) == -1 && guest.syncLatency(1) == -1 &&
               other.syncLatency(1) == -1;
    });
    require(host.networkLatency(1) >= 0, "Missing state applications stopped network pings");
    // Without main-thread polling, even the last good RTT must expire for display.
    const auto untilStale = std::chrono::steady_clock::now() + std::chrono::milliseconds(3100);
    while (std::chrono::steady_clock::now() < untilStale)
        Sleep(1);
    require(host.networkLatency(1) == -1 && guest.networkLatency(1) == -1 &&
                host.latency()[1] >= 0 && guest.latency()[1] >= 0,
            "Stale HUD ping remained valid or changed prediction's RTT");
    guest.recordSyncLatency(90);
    guest.poll(); // Queue an old-floor report before the host changes epoch.
    require(host.beginStage({1, 2, 0, 0, false, {}, {}}), "Floor transition failed");
    until([&] {
        g.poll();
        return guest.worldEpoch() == 1 && other.worldEpoch() == 1;
    });
    require(host.syncLatency(1) == -1 && guest.syncLatency(1) == -1 && other.syncLatency(1) == -1,
            "A previous-floor report crossed the epoch boundary");
    g.step(1);
    g.publish(1);
    until([&] {
        g.poll();
        if (auto state = guest.takeState()) {
            guest.applied(state->tick);
            guest.recordSyncLatency(110);
        }
        return host.syncLatency(1) == 110;
    });
    auto settings = host.settings();
    settings.seed = "QWERTY12";
    require(host.restart(settings), "Restart failed");
    until([&] {
        g.poll();
        return guest.runId() == host.runId() && other.runId() == host.runId();
    });
    require(host.syncLatency(1) == -1 && guest.syncLatency(1) == -1,
            "Restart retained the previous run's response");
    guest.close();
    until([&] {
        host.poll();
        other.poll();
        return !(host.connectedMask() & 2);
    });
    require(host.networkLatency(1) == -1 && host.syncLatency(1) == -1,
            "Disconnected guest retained latency readings");
}
void inputsAndStates(unsigned n, const char* address = "127.0.0.1",
                     std::array<const char*, maxPlayers> addresses = {}) {
    Group g(n, 0, address, {}, {}, false, addresses);
    until([&] {
        g.poll();
        return g.peers[0]->latency()[n - 1] >= 0 && g.peers[n - 1]->latency()[n - 1] >= 0;
    });
    for (unsigned slot = 1; slot < n; ++slot)
        require(g.peers[0]->latency()[slot] >= 0, "Peer round-trip measurement missing");
    require(g.peers[0]->modStatus().different == ((1u << n) - 2),
            "Different Mods did not remain an advisory");
    require(g.peers[0]->ready(), "Host ready failed");
    require(g.peers[0]->submit(0, {}), "Initial host sample failed");
    require(!g.peers[0]->take(), "Host started before guests loaded");
    for (unsigned i = 1; i < n; ++i)
        require(g.peers[i]->ready(), "Guest ready failed");
    std::optional<Frame> first;
    until([&] {
        g.poll();
        first = g.peers[0]->take();
        return first.has_value();
    });
    require(first->tick == 0, "Loading manufactured simulation frames");
    g.peers[0]->completed(0);
    InputFrame press;
    press.values[0] = 50000;
    press.triggered = 1u << 12;
    require(g.peers[1]->submit(0, press), "Guest press failed");
    require(g.peers[1]->submit(1, {}), "Guest release failed");
    if (n == maxPlayers) {
        InputFrame last;
        last.values[2] = 54000;
        last.triggered = 1u << 10;
        require(g.peers[n - 1]->submit(0, last) && g.peers[n - 1]->submit(1, last) &&
                    g.peers[n - 1]->submit(2, last),
                "Last seat could not publish its input");
    }
    until([&] {
        g.poll();
        return g.peers[0]->inputSequences()[1] == 1 &&
               (n != maxPlayers || g.peers[0]->inputSequences()[n - 1] == 2);
    });
    const auto frame = g.step(1);
    require(frame.inputs[1].values[0] == 0 && frame.inputs[1].triggered == (1u << 12),
            "Latest input lost short button edge or retained stale movement");
    if (n == maxPlayers)
        require(frame.inputs[n - 1].values[2] == 54000 &&
                    frame.inputs[n - 1].triggered == (1u << 10) && frame.inputs[3].values[2] == 0 &&
                    frame.inputs[3].triggered == 0,
                "Upper seat input crossed owners");
    require(g.step(2).inputs[1].triggered == 0, "Button edge repeated");
    for (unsigned t = 3; t < 180; ++t) {
        require(g.step(t).tick == t, "Host stalled waiting for a guest input");
        g.publish(t);
        g.poll();
    }
    std::array<std::uint32_t, maxPlayers> last{};
    until([&] {
        g.poll();
        bool done = true;
        for (unsigned i = 1; i < n; ++i) {
            if (auto state = g.peers[i]->takeState()) {
                require(state->connected == (1u << n) - 1 &&
                            state->inputSequence == g.peers[0]->inputSequences()[i],
                        "Snapshot acknowledged another seat's input");
                for (std::size_t b = 0; b < state->bytes.size(); ++b)
                    require(state->bytes[b] == static_cast<unsigned char>(b + state->tick),
                            "State chunks corrupted");
                last[i] = state->tick;
                g.peers[i]->applied(state->tick);
            }
            done = done && last[i] == 179;
        }
        return done;
    });
    g.poll();
    require(g.peers[1]->verifiedTick() == 179, "State acknowledgement missing");
    g.peers[0]->finish();
    until([&] {
        g.poll();
        return g.peers[1]->phase() == Phase::closed;
    });
    std::printf("PASS %u players: host never waits for remote ticks; latest states coalesce; edges "
                "arrive once; shared finish\n",
                n);
}
void renderInputs() {
    Group g(3);
    g.ready();
    // Sequence zero is also the host's initial observation before any sample.
    require(g.peers[2]->submit(0, {}), "Initial slow guest sample rejected");
    for (unsigned tick = 0; tick < 60; ++tick) {
        InputFrame input;
        input.values[tick % 2] = 65535;
        input.triggered = tick % 3 == 0 ? 1u << 8 : 0;
        input.pointer = {true, 120.25f + tick, 456.5f};
        require(g.peers[1]->submit(tick * 2, input), "Render press rejected");
        require(g.peers[1]->submit(tick * 2 + 1, {}), "Render release rejected");
        require(g.peers[2]->submit(tick + 1, input), "30 Hz guest input rejected");
        until([&] {
            g.poll();
            return g.peers[0]->inputSequences()[1] == tick * 2 + 1 &&
                   g.peers[0]->inputSequences()[2] == tick + 1;
        });
        const auto frame = g.step(tick);
        require(frame.tick == tick, "Render input accelerated simulation");
        require(frame.inputs[1].values == InputFrame{}.values &&
                    frame.inputs[1].triggered == input.triggered && !frame.inputs[1].pointer.active,
                "Two render samples lost a release or replayed a button edge");
        require(frame.inputs[2] == input, "Mixed input rates changed the slower guest's input");
        require(!g.peers[0]->take(), "A render sample advanced simulation twice");
        g.publish(tick);
        for (unsigned slot = 1; slot < 3; ++slot) {
            std::optional<WorldState> state;
            until([&] {
                g.poll();
                state = g.peers[slot]->takeState();
                return state.has_value();
            });
            require(state->tick == tick &&
                        state->inputSequence == (slot == 1 ? tick * 2 + 1 : tick + 1),
                    "Prediction confirmation confused mixed input rates with simulation ticks");
            g.peers[slot]->applied(tick);
        }
    }
    std::puts(
        "PASS mixed 30/60 Hz guest samples coalesce into 30 Hz host steps with one-shot edges and "
        "acknowledgements");
}
void inputBlackout() {
    // 60 Hz input, 250 ms blackout starting at the press. Drop one more
    // realtime packet after recovery and delay the reliable copy by 2 s.
    constexpr unsigned blackoutSamples = 15, recoveryDeadline = 21, delayed = 130;
    Peer sender;
    InputEvents receiver;
    const InputRoom room{0, 84, 0};
    InputFrame tap;
    tap.triggered = 1u << isaac::input::action::item;
    tap.values[isaac::input::action::item] = maxInputValue;
    unsigned copies = 0, arrived = 0, actions = 0;
    bool dropped = false;
    for (unsigned n = 0; n <= delayed; ++n) {
        sender.submitInput({n, n == 0 ? tap : InputFrame{}, room});
        Reader reader(sender.unsentTail(Message::input).subspan(1));
        const auto current = readInput(reader);
        require(current.sequence == n && !current.input.triggered &&
                    (n == 0 || current.input.values == InputFrame{}.values),
                "Repeating a press prolonged the held input");
        const auto count = reader.u8();
        require(count <= 1, "Repeated the same press in a single packet");
        if (count) {
            const auto event = readInputEvent(reader);
            ++copies;
            if (n >= blackoutSamples) {
                if (dropped) {
                    receiver.receive(event);
                    receiver.receive(event);
                }
                dropped = true;
            }
        }
        reader.finish();
        if (n == delayed) {
            const auto& reliable = sender.outgoing.front();
            Reader edges(std::span<const std::uint8_t>(reliable).subspan(1));
            receiver.receive(readInputEvent(edges));
            edges.finish();
        }
        if (const auto used = receiver.consume(n, room, true)) {
            require(used == tap.triggered, "Recovered press changed");
            ++actions;
            arrived = n;
        }
    }
    require(actions == 1 && arrived <= recoveryDeadline, "Tap lost across a 250 ms blackout");
    require(copies <= 13, "Blackout protection increased the realtime byte budget");
}
void inputBackpressure() {
    inputBlackout();
    Group group(2);
    group.ready();
    group.step(0);
    InputFrame press;
    press.values[0] = 50000;
    press.triggered = 1u << 6;
    const InputRoom source{0, 84, 0};
    // Producer burst while the game does not poll. The background socket still
    // progresses; both handoff and socket queues must remain bounded.
    require(group.peers[1]->submit(0, press, source), "Press rejected");
    for (unsigned sequence = 1; sequence <= 10000; ++sequence)
        require(group.peers[1]->submit(sequence, {}, source), "Release sample rejected");
    require(group.peers[1]->resources().queuedBytes <= 16384,
            "Blocked input queue kept stale samples");
    until([&] {
        group.poll();
        return group.peers[0]->inputSequences()[1] == 10000;
    });
    const auto applied = group.step(1);
    require(applied.inputs[1].values == InputFrame{}.values && applied.inputs[1].triggered == 0,
            "Expired input event survived a 10000-sample backlog");
    require(group.peers[1]->submit(10001, press, source) &&
                group.peers[1]->submit(10002, {}, source),
            "Fresh press/release rejected");
    until([&] {
        group.poll();
        return group.peers[0]->inputSequences()[1] == 10002;
    });
    require(group.step(2).inputs[1].triggered == press.triggered,
            "Fresh reliable input event lost");
    require(group.step(3).inputs[1].triggered == 0, "Reliable input event repeated");

    Peer stalled;
    stalled.submitInput({0, press, source});
    for (unsigned sequence = 1; sequence <= 10000; ++sequence)
        stalled.submitInput({sequence, {}, source});
    require(stalled.outgoing.size() == 2 && stalled.queued < 256,
            "Unsent input retained obsolete directions");
    Peer peer;
    peer.submitInput({0, press, source});
    const auto first = peer.outgoing.front();
    peer.submitInput({1, {}, source});
    peer.submitInput({2, {}, source});
    require(peer.outgoing.size() == 2 && peer.outgoing.front() == first,
            "Coalescing changed a reliable button event");
    Writer pause(Message::control);
    pause.u8(static_cast<unsigned>(Command::pause));
    peer.sendMessage(pause);
    peer.submitInput({3, press, source});
    require(peer.outgoing.size() == 5, "Input replacement crossed an ordered control boundary");
    auto destination = source;
    destination.index = 85;
    peer.submitInput({4, {}, destination});
    Reader reader(peer.unsentTail(Message::input).subspan(1));
    const auto last = readInput(reader);
    const auto repeated = reader.u8();
    require(repeated <= maxRepeatedInputEvents, "Held sample exceeded event bound");
    for (unsigned i = 0; i < repeated; ++i)
        readInputEvent(reader);
    reader.finish();
    require(last.sequence == 4 && last.room == destination && last.input.triggered == 0,
            "Old-room button edges crossed the destination boundary");
    std::size_t remaining = 0;
    for (const auto& message : peer.outgoing)
        remaining += message.size();
    require(peer.queued == remaining, "Replacement corrupted queued-byte accounting");
}
void accountTransport() {
    constexpr std::uint64_t owner = 0x110000100000010, guestId = owner + 1, stranger = owner + 2;
    auto bus = std::make_shared<AccountDatagrams::Network>();
    auto route = [&](auto source, auto claimed) {
        return std::make_shared<AccountDatagrams>(bus, owner, source, claimed);
    };
    TestSession host, guest;
    require(host.host(0, "steam-test", {}, testAccess(), route(owner, owner)),
            "Account host failed");
    const auto join = [&](TestSession& peer, auto source, auto claimed) {
        return peer.join({}, 0, "steam-test", {}, {}, testAccess(), route(source, claimed));
    };
    auto wait = [&](TestSession& peer, auto done) {
        until([&] {
            host.poll();
            peer.poll();
            return done();
        });
    };
    auto hasSeat = [&](std::uint64_t id) {
        const auto seats = host.accountSeats();
        return std::ranges::find(seats, accountIdentity(id)) != seats.end();
    };
    auto reject = [&](auto source, auto claimed) {
        TestSession other;
        require(join(other, source, claimed), "Could not initiate account handshake");
        wait(other,
             [&] { return other.phase() == Phase::failed || other.phase() == Phase::closed; });
        require(!hasSeat(source), "An unauthorized account received a seat");
    };
    reject(stranger, guestId);
    require(join(guest, guestId, guestId), "Account join failed");
    wait(guest, [&] { return guest.phase() == Phase::lobby && host.players() == 2; });
    require(guest.slot() == 1 && guest.identity() == accountIdentity(guestId) && hasSeat(guestId),
            "Authenticated account did not own P2");
    Start start;
    start.seed = "YV039KQF";
    require(host.start(start), "Account room could not start");
    wait(guest, [&] { return guest.phase() == Phase::running; });
    require(guest.ready() && host.ready(), "Account players could not ready");
    InputFrame held;
    held.values[isaac::input::action::moveRight] = maxInputValue;
    require(guest.submit(0, held) && guest.submit(1, held) && host.submit(0, {}),
            "Account input submission failed");
    wait(guest, [&] { return host.inputSequences()[1] == 1; });
    std::optional<Frame> frame;
    wait(guest, [&] {
        frame = host.take();
        return frame.has_value();
    });
    require(frame->inputs[1].values[isaac::input::action::moveRight] == maxInputValue,
            "Host received different input");
    host.completed(frame->tick);
    WorldState state;
    state.tick = frame->tick;
    state.connected = host.connectedMask();
    state.bytes.resize(8192, 0xab);
    require(host.publish(1, state), "Account state publication failed");
    wait(guest, [&] {
        auto applied = guest.takeState();
        return applied && applied->bytes == state.bytes;
    });
    guest.close();
    wait(guest, [&] { return host.connectedMask() == 1; });
    reject(stranger, stranger);
    reject(stranger, guestId);
    require(guest.reconnect(), "Authenticated client could not reconnect");
    wait(guest, [&] { return guest.phase() == Phase::waiting; });
    require(guest.slot() == 1 && hasSeat(guestId), "Account rejoin lost its original seat");
    auto restore = [&](TestSession& returning) {
        Start checkpoint = host.settings();
        checkpoint.snapshot = {2, 3, 5, 7};
        require(host.checkpoint(checkpoint, frame->tick + 1), "Account rejoin checkpoint failed");
        wait(returning, [&] { return returning.phase() == Phase::running; });
        require(returning.settings().snapshot == checkpoint.snapshot && returning.slot() == 1 &&
                    returning.ready(),
                "Returning account did not restore its checkpoint and seat");
        wait(returning, [&] { return host.connectedMask() == 3; });
    };
    restore(guest);
    require(guest.command(Command::leave), "Guest pause-menu exit failed");
    wait(guest, [&] { return host.connectedMask() == 1; });
    TestSession returning;
    require(join(returning, guestId, guestId), "Fresh Steam session after voluntary exit failed");
    wait(returning, [&] { return returning.phase() == Phase::waiting; });
    restore(returning);
}
void resumeByIdentity(bool steam) {
    constexpr unsigned count = 4;
    std::array<TestSession, count> players;
    auto bus = std::make_shared<AccountDatagrams::Network>();
    auto route = [&](unsigned i) -> std::shared_ptr<DatagramRoute> {
        if (!steam)
            return {};
        return std::make_shared<AccountDatagrams>(bus, 100, 100 + i, 100 + i);
    };
    auto& host = players[0];
    PlayerRoster saved{steam ? IdentitySource::steamAccount : IdentitySource::localFile, {}};
    std::array<LobbyAccess, count> access;
    for (unsigned i = 0; i < count; ++i) {
        saved.players.push_back(accountIdentity(100 + i));
        // All may choose Isaac in the lobby. Only the original owner has the saved character.
        access[i].characters = {0};
        access[i].unlockedCharacters = {0, static_cast<std::uint16_t>(i + 1)};
    }
    require(host.host(0, "resume", {}, access[0], route(0), saved.players[0]), "Host failed");
    auto poll = [&] {
        for (auto& p : players)
            p.poll();
    };
    unsigned joined = 1;
    for (unsigned i : {3u, 1u, 2u}) {
        ++joined;
        require(players[i].join("127.0.0.1", host.port(), "resume", saved.players[i], {}, access[i],
                                route(i)),
                "Join failed");
        until([&] {
            poll();
            return host.players() == joined && players[i].players() == joined;
        });
        require(players[i].slot() == joined - 1, "Fixture join order");
    }
    for (auto& p : players)
        require(p.choose({0, true}), "Choose failed");
    until([&] {
        poll();
        return std::ranges::all_of(std::span(host.choices()).first(count),
                                   [](const auto& c) { return c.ready; });
    });
    using Result = Session::StartResult;
    const auto initial = host.playerRoster();
    Start settings;
    settings.seed = "YV039KQF";
    settings.characters = {1, 2, 3, 4};
    settings.snapshot = {1, 4, 9};
    settings.progress.emplace().earned.achievements[7] = 1u << 2;
    auto different = saved;
    different.players[2] = accountIdentity(250);
    require(host.tryStart(settings, different) == Result::originalParty,
            "Outsider could claim a saved character");
    different = saved;
    std::swap(different.players[0], different.players[1]);
    require(host.tryStart(settings, different) == Result::originalHost,
            "Another host could claim the saved game");
    different = saved;
    different.source = steam ? IdentitySource::localFile : IdentitySource::steamAccount;
    require(host.tryStart(settings, different) ==
                (steam ? Result::directRequired : Result::steamRequired),
            "Another transport could claim the saved game");
    auto unavailable = settings;
    std::swap(unavailable.characters[2], unavailable.characters[3]);
    require(host.tryStart(unavailable, saved) == Result::characterUnavailable &&
                host.phase() == Phase::lobby && host.playerRoster() == initial &&
                players[3].slot() == 1,
            "Refused resume changed the lobby seats");
    require(host.start(settings, saved), "Original party could not resume");
    until([&] {
        poll();
        return std::ranges::all_of(players,
                                   [](const auto& p) { return p.phase() == Phase::running; });
    });
    require(host.playerRoster() == saved, "Host did not restore seat ownership");
    for (unsigned i = 0; i < count; ++i) {
        auto& p = players[i];
        const auto& run = p.settings();
        require(p.slot() == i && run.characters[p.slot()] == i + 1 &&
                    run.snapshot == settings.snapshot && run.progress == settings.progress &&
                    p.ready(),
                "Resume changed personal character, rewards, or native snapshot");
        const auto personal = mergeProgress({}, {}, *run.progress, {1u << p.slot(), 0, {}, {}});
        require(personal.achievements[7] == (i == 2), "Saved award went to the wrong player");
    }
    require(players[2].sendIntegration(0, "restored"), "Restored guest could not send an action");
    until([&] {
        poll();
        if (auto msg = host.takeIntegration()) {
            require(msg->sender == 2 && msg->bytes == "restored", "Action routed to wrong seat");
            return true;
        }
        return false;
    });
}
void floorRejoin() {
    Group g(2, 0, "127.0.0.1", {}, {1, 23});
    g.ready();
    g.step(0);
    InputFrame held;
    held.values[isaac::input::action::moveRight] = maxInputValue;
    held.pointer = {true, 321.5f, 278.25f};
    for (unsigned sequence = 0; sequence < 64; ++sequence)
        require(g.peers[1]->submit(sequence, held), "Previous connection input failed");
    until([&] {
        g.poll();
        return g.peers[0]->inputSequences()[1] == 63;
    });
    const auto identity = g.peers[1]->identity();
    g.peers[1]->close();
    until([&] {
        g.poll();
        return g.peers[0]->connectedMask() == 1;
    });
    require(g.step(1).connected == 1, "Departure did not remove guest from active roster");
    g.peers[1] = std::make_unique<TestSession>();
    require(g.peers[1]->join("127.0.0.1", g.peers[0]->port(), "state-test", identity, "other-mods",
                             testAccess()),
            "Returning connection failed");
    until([&] {
        g.poll();
        return g.peers[1]->phase() == Phase::waiting;
    });
    require(g.peers[1]->settings().characters == g.peers[0]->settings().characters,
            "Fresh rejoin showed default characters while waiting for its checkpoint");
    require(g.peers[1]->choices()[0].character == 0 && g.peers[1]->choices()[1].character == 0,
            "Run roster overwrote independent lobby choices");
    Start checkpoint = g.peers[0]->settings();
    checkpoint.snapshot.resize(65537, 0x47);
    require(g.peers[0]->checkpoint(checkpoint, 2), "Floor checkpoint failed");
    for (unsigned i = 2; i < 30; ++i)
        require(g.step(i).connected == 1, "Loading guest entered combat early");
    until([&] {
        g.poll();
        return g.peers[1]->phase() == Phase::running;
    });
    require(g.peers[1]->settings().snapshot == checkpoint.snapshot, "Floor checkpoint corrupt");
    require(g.peers[1]->settings().characters == checkpoint.characters,
            "Restoring the checkpoint changed the reconnect roster");
    require(g.peers[1]->ready(), "Restored engine ready failed");
    until([&] {
        g.poll();
        return g.peers[0]->connectedMask() == 3;
    });
    const auto rejoined = g.step(30);
    require(rejoined.connected == 3 && rejoined.inputs[1] == InputFrame{},
            "Ready guest was not restored with neutral input");
    g.publish(30);
    std::optional<WorldState> value;
    until([&] {
        g.poll();
        value = g.peers[1]->takeState();
        return value.has_value();
    });
    require(value->tick == 30, "Returning client replayed history instead of current state");
    require(value->inputSequence == 0,
            "First rejoin view acknowledged input from the previous connection");
    g.peers[1]->applied(value->tick);
    require(g.peers[1]->submit(0, {}) && g.peers[1]->submit(1, held),
            "Rejoined input stream did not restart");
    until([&] {
        g.poll();
        return g.peers[0]->inputSequences()[1] == 1;
    });
    require(g.step(31).inputs[1] == held, "New connection input did not move its actor");
    g.publish(31);
    until([&] {
        g.poll();
        value = g.peers[1]->takeState();
        return value.has_value();
    });
    require(value->inputSequence == 1, "Rejoin input acknowledgements did not advance");
    g.peers[1]->applied(value->tick);
    g.poll();
    std::puts("PASS rejoin loads current checkpoint then latest state; host continues during "
              "loading; no input-history replay");
}
void endingEvents() {
    // Exercise the catalog's actual terminal IDs: a rule must never encode
    // explicit completion as the protocol's game-over event.
    for (const auto& definition : isaac::compat::challenges::definitions) {
        const RunRules rules{
            definition.id,        definition.version,
            definition.character, definition.difficulty,
            definition.transient, definition.friendlyFire ? isaac::roomOptions::friendlyFire : 0};
        Group group(4, definition.difficulty, "127.0.0.1", rules, {0, 1, 2, 3});
        group.ready();
        group.step(0);
        require(group.peers[0]->beginEnding(definition.ending, {}, true),
                "Catalog challenge completion was rejected");
        for (unsigned slot = 1; slot < group.count; ++slot) {
            std::optional<Ending> event;
            until([&] {
                group.poll();
                event = group.peers[slot]->takeEnding();
                return event.has_value();
            });
            require(event == Ending{definition.ending, {}, true},
                    "Catalog challenge completion did not reach a peer");
            if (definition.character == RunRules{}.character)
                require(group.peers[slot]->settings().characters[slot] == slot,
                        "Unrestricted challenge replaced a player's character");
        }
    }
    for (unsigned count = 2; count <= 4; ++count)
        for (unsigned scenario = 0; scenario < 6; ++scenario) {
            const RunRules rules = scenario == 1 || scenario == 2 || scenario == 4
                                       ? RunRules{1001, 2, 23, 0, true}
                                       : RunRules{};
            const bool completed = scenario == 2;
            const unsigned id = scenario >= 3 ? ending::gameOver : 6;
            Group group(count, 0, "127.0.0.1", rules);
            group.ready();
            group.step(0);
            if (!scenario)
                require(!group.peers[0]->beginEnding(6, {}, true),
                        "Ordinary run declared explicit rule completion");
            require(!group.peers[1]->beginEnding(id), "Replica published a terminal event");
            if (id == ending::gameOver)
                require(!group.peers[0]->beginEnding(id, {}, true),
                        "Game over was accepted as challenge completion");
            require(group.peers[0]->beginEnding(id, {}, completed), "Terminal event rejected");
            require(group.peers[0]->beginEnding(id, {}, completed), "Terminal replay rejected");
            require(!group.peers[0]->beginEnding(id, {}, !completed),
                    "Same ending ID changed native ending into explicit completion");
            for (unsigned slot = 1; slot < count; ++slot) {
                std::optional<Ending> event;
                until([&] {
                    group.poll();
                    event = group.peers[slot]->takeEnding();
                    return event.has_value();
                });
                require(event == Ending{id, {}, completed},
                        "Native ending and explicit completion were conflated on a replica");
                require(!group.peers[slot]->takeEnding(), "Terminal event was applied twice");
            }
        }
    for (const auto id : {8u, ending::gameOver}) {
        Group g(4);
        g.ready();
        g.step(0);
        g.publish(0, 40000);
        require(!g.peers[1]->beginEnding(id), "Client could choose the shared ending");
        for (auto invalid : {0u, 15u, 255u})
            require(!g.peers[0]->beginEnding(invalid), "Invalid ending was accepted");
        Progress progress;
        progress.achievements[7] = 1;
        progress.counters[21] = 5;
        progress.earned.achievements[7] = 1u << 3;
        progress.earned.counters[97] = (1u << 1) | (1u << 3);
        require(g.peers[0]->beginEnding(id, progress), "Ending broadcast failed");
        require(g.peers[0]->beginEnding(id), "Duplicate native ending was not idempotent");
        require(!g.peers[0]->beginEnding(13), "A terminal event changed its ending");
        require(!g.peers[0]->beginStage({1, 2, 0, 0, false, {}, {}}),
                "A floor change followed the terminal event");
        WorldState obsolete;
        obsolete.tick = 0;
        obsolete.bytes = {1};
        require(!g.peers[0]->publish(1, obsolete), "World publication continued after the ending");
        // The engine closes immediately after its native exit callback. Every
        // replica must retain the ending even if finish and EOF arrive together.
        g.peers[0]->finish();
        until([&] {
            g.poll();
            return g.peers[1]->phase() == Phase::closed && g.peers[2]->phase() == Phase::closed &&
                   g.peers[3]->phase() == Phase::closed;
        });
        for (unsigned slot = 1; slot < 4; ++slot) {
            require(g.peers[slot]->takeEnding() == Ending{id, progress},
                    "Finish/EOF lost the native ending or its earned progress");
            require(!g.peers[slot]->takeEnding(), "A replica received the ending twice");
            require(!g.peers[slot]->takeState(), "Old world state survived the terminal event");
        }
    }
    std::puts(
        "PASS authoritative ending survives immediate finish/EOF and plays once on all peers");
}
void returnLobby() {
    for (unsigned count : {2u, 4u}) {
        Group g(count);
        g.ready();
        g.step(0);
        require(!g.peers[0]->returnToLobby() && !g.peers[1]->returnToLobby(),
                "Live game returned to selection");
        const auto port = g.peers[0]->port();
        std::array<std::string, maxPlayers> identities;
        for (unsigned slot = 0; slot < count; ++slot)
            identities[slot] = g.peers[slot]->identity();
        for (bool hostFirst : {true, false, true}) {
            // Every new run reuses its first floor epoch. Previous-run chunk
            // assembly and reference history must not survive that boundary.
            g.publish(0);
            for (unsigned slot = 1; slot < count; ++slot)
                until([&] {
                    g.poll();
                    if (auto world = g.peers[slot]->takeState()) {
                        g.peers[slot]->applied(world->tick);
                        return true;
                    }
                    return false;
                });
            Stage floor{1, 2, 0, 0, false, {}, {}};
            require(g.peers[0]->beginStage(floor), "Next run floor transition failed");
            g.step(1);
            g.publish(1);
            for (unsigned slot = 1; slot < count; ++slot)
                until([&] {
                    g.poll();
                    if (auto world = g.peers[slot]->takeState()) {
                        require(world->epoch == floor.epoch && world->tick == 1,
                                "Next run reused an old floor view");
                        g.peers[slot]->applied(world->tick);
                        return true;
                    }
                    return false;
                });
            const auto oldRun = g.peers[0]->runId();
            require(g.peers[0]->beginEnding(ending::firstCinematic), "Ending failed");
            for (unsigned slot = 1; slot < count; ++slot) {
                until([&] {
                    g.poll();
                    return g.peers[slot]->takeEnding().has_value();
                });
            }
            const auto first = hostFirst ? 0u : count - 1;
            require(g.peers[first]->returnToLobby() && g.peers[first]->returnToLobby(),
                    "Local return was not idempotent");
            for (unsigned attempt = 0; attempt < 30; ++attempt)
                g.poll();
            require(g.peers[first]->phase() == Phase::returning &&
                        g.peers[hostFirst ? count - 1 : 0]->phase() == Phase::running,
                    "First finisher interrupted a teammate's ending");
            auto settings = g.peers[0]->settings();
            require(!g.peers[0]->start(settings), "New game started over an unfinished ending");
            for (unsigned slot = 0; slot < count; ++slot)
                if (slot != first)
                    require(g.peers[slot]->returnToLobby(), "Remaining return failed");
            until([&] {
                g.poll();
                return std::all_of(g.peers.begin(), g.peers.begin() + count,
                                   [](const auto& peer) { return peer->phase() == Phase::lobby; });
            });
            for (unsigned slot = 0; slot < count; ++slot) {
                const auto& peer = g.peers[slot];
                require(peer->identity() == identities[slot] && peer->slot() == slot &&
                            peer->players() == count && !peer->takeEnding() && !peer->takeState() &&
                            !peer->takeRestart(),
                        "Lobby retained old gameplay or changed identities");
                require(!peer->choices()[slot].ready, "Lobby kept previous ready state");
                require(peer->choose({static_cast<std::uint16_t>(slot), false}),
                        "Lobby cannot change characters");
            }
            require(g.peers[0]->port() == port && !g.peers[0]->start(settings),
                    "Room replaced or unready roster started");
            for (unsigned slot = 0; slot < count; ++slot)
                require(g.peers[slot]->choose({static_cast<std::uint16_t>(slot), true}),
                        "New selection failed");
            until([&] {
                g.poll();
                for (unsigned slot = 0; slot < count; ++slot)
                    if (!g.peers[0]->choices()[slot].ready)
                        return false;
                return true;
            });
            for (unsigned slot = 0; slot < count; ++slot)
                settings.characters[slot] = static_cast<std::uint16_t>(slot);
            settings.seed = hostFirst ? "QWERTY12" : "YV039KQF";
            require(g.peers[0]->start(settings), "Next lobby start failed");
            until([&] {
                g.poll();
                return std::all_of(g.peers.begin(), g.peers.begin() + count, [](const auto& peer) {
                    return peer->phase() == Phase::running;
                });
            });
            for (unsigned slot = 0; slot < count; ++slot)
                require(g.peers[slot]->runId() != oldRun &&
                            g.peers[slot]->runId() == g.peers[0]->runId() &&
                            g.peers[slot]->settings().characters == settings.characters,
                        "Next run reused old state or ignored new selection");
            g.ready();
            require(g.step(0).tick == 0, "Next run did not reset simulation");
        }
        require(g.peers[0]->beginEnding(ending::gameOver), "Game over failed");
        until([&] {
            g.poll();
            return g.peers[1]->takeEnding().has_value();
        });
        require(!g.peers[0]->returnToLobby() && !g.peers[1]->returnToLobby(),
                "Death result replaced restart voting with lobby return");
    }
    Group g(4);
    g.ready();
    g.step(0);
    require(g.peers[0]->beginEnding(ending::lastCinematic), "Ending failed");
    for (unsigned slot = 1; slot < 4; ++slot)
        until([&] {
            g.poll();
            return g.peers[slot]->takeEnding().has_value();
        });
    const auto identity = g.peers[3]->identity();
    for (unsigned slot : {0u, 2u, 3u})
        require(g.peers[slot]->returnToLobby(), "Return with disconnected peer failed");
    g.peers[1]->close();
    until([&] {
        g.poll();
        return g.peers[3]->phase() == Phase::lobby;
    });
    require(g.peers[0]->players() == 3 && g.peers[3]->slot() == 2 &&
                g.peers[3]->identity() == identity && g.peers[0]->connectedMask() == 7,
            "Departed seat blocked or corrupted the new lobby");
    std::puts("PASS completed runs return to selection together, retaining room and identities");
}
void restartRuns() {
    for (unsigned count : {2u, 4u}) {
        Group g(count, 1, "127.0.0.1", {}, {0, 1, 2, 3});
        g.ready();
        g.step(0);
        const auto identities = [&] {
            std::array<std::string, maxPlayers> values;
            for (unsigned slot = 0; slot < count; ++slot)
                values[slot] = g.peers[slot]->identity();
            return values;
        }();
        for (bool ended : {false, true, false}) {
            g.publish(0, 12000);
            g.poll();
            // Leave previous-run input and receipt traffic in flight.
            for (unsigned slot = 1; slot < count; ++slot) {
                if (auto world = g.peers[slot]->takeState())
                    g.peers[slot]->applied(world->tick);
                require(g.peers[slot]->submit(0, {}), "Old input not queued");
            }
            if (ended)
                require(g.peers[0]->beginEnding(ending::gameOver), "Game over failed");
            const auto oldRun = g.peers[0]->runId();
            const auto oldEpoch = g.peers[0]->worldEpoch();
            auto settings = g.peers[0]->settings();
            settings.seed = settings.seed == "YV039KQF" ? "QWERTY12" : "YV039KQF";
            require(!g.peers[1]->restart(settings), "Guest initiated authoritative reset");
            require(g.peers[0]->restart(settings), "Host restart failed");
            require(!g.peers[0]->restart(settings), "Repeated restart accepted before readiness");
            until([&] {
                g.poll();
                for (unsigned slot = 1; slot < count; ++slot)
                    if (g.peers[slot]->runId() == oldRun)
                        return false;
                return true;
            });
            for (unsigned slot = 0; slot < count; ++slot) {
                auto& peer = *g.peers[slot];
                require(peer.takeRestart() && !peer.takeRestart(), "Reset was not one-shot");
                require(peer.identity() == identities[slot] && peer.slot() == slot &&
                            peer.players() == count && peer.connectedMask() == (1u << count) - 1,
                        "Restart changed the room membership");
                require(peer.settings().seed == settings.seed && peer.settings().difficulty == 1 &&
                            peer.settings().characters == settings.characters &&
                            peer.worldEpoch() > oldEpoch && !peer.takeEnding() && !peer.takeState(),
                        "New run retained old state or lost settings");
            }
            require(!g.peers[0]->take(), "New run simulated before readiness");
            require(!g.peers[0]->sendLifecycle(1, "initial vote state") &&
                        !g.peers[1]->sendLifecycle(0, "consent"),
                    "Lifecycle delivery reported success before local readiness");
            require(g.peers[0]->ready(), "Host could not load the fresh run");
            require(!g.peers[0]->sendLifecycle(1, "initial vote state"),
                    "Initial vote state would be lost while guest loads");
            g.ready();
            require(g.step(0).tick == 0, "New run did not reset simulation ticks");
            require(g.peers[1]->sendLifecycle(0, "consent"), "Lifecycle channel failed");
            std::optional<IntegrationMessage> vote;
            until([&] {
                g.poll();
                vote = g.peers[0]->takeLifecycle();
                return vote.has_value();
            });
            require(vote->sender == 1 && vote->bytes == "consent", "Vote sender was not preserved");
        }
    }
    {
        Group g(3);
        g.ready();
        g.step(0);
        const auto identity = g.peers[1]->identity();
        g.peers[1]->close();
        g.peers[1].reset();
        until([&] {
            g.poll();
            return g.peers[0]->connectedMask() == 5;
        });
        auto settings = g.peers[0]->settings();
        settings.seed = "QWERTY12";
        require(g.peers[0]->restart(settings), "A disconnected seat prevented restart");
        until([&] {
            g.poll();
            return g.peers[2]->runId() == g.peers[0]->runId();
        });
        require(g.peers[2]->slot() == 2 && g.peers[2]->connectedMask() == 5,
                "Restart compacted or revived an absent seat");
        require(g.peers[0]->ready() && g.peers[2]->ready(), "Survivors could not load new run");
        g.step(0);
        g.peers[1] = std::make_unique<TestSession>();
        require(g.peers[1]->join("127.0.0.1", g.peers[0]->port(), "state-test", identity, {},
                                 testAccess()),
                "Returning seat could not reconnect after restart");
        until([&] {
            g.poll();
            return g.peers[1]->phase() == Phase::waiting;
        });
        require(g.peers[1]->slot() == 1, "Restart lost a returning player's identity");
        require(!g.peers[0]->restart(settings), "Restart interrupted checkpoint admission");
    }
    std::puts(
        "PASS repeated new-run barriers preserve seats, reject stale state, and clear endings");
}
void endingLiveness() {
    Group g(4);
    g.ready();
    g.step(0);
    g.publish(0);
    for (unsigned slot = 1; slot < g.count; ++slot)
        until([&] {
            g.poll();
            if (const auto state = g.peers[slot]->takeState()) {
                g.peers[slot]->applied(state->tick);
                return true;
            }
            return false;
        });
    require(g.peers[0]->beginEnding(ending::gameOver), "Game-over event rejected");
    // Outlive both gameplay watchdogs (15 s inputs, 20 s snapshots). Terminal
    // screens exchange only transport heartbeats until the user dismisses them.
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(22);
    while (std::chrono::steady_clock::now() < deadline) {
        g.poll();
        require(g.peers[0]->connectedMask() == 15, "Game-over screen lost a healthy peer");
        Sleep(5);
    }
    for (unsigned slot = 1; slot < g.count; ++slot) {
        require(g.peers[slot]->takeEnding() == Ending{ending::gameOver, {}},
                "Waiting on game over lost its event");
        require(g.peers[slot]->phase() == Phase::running,
                "Terminal heartbeat did not preserve the connection");
    }
}
void cinematicEvents() {
    Group g(4);
    g.ready();
    const auto frame = g.step(0);
    g.publish(frame.tick, 300000);
    Stage movie;
    movie.epoch = 1;
    movie.level = 13;
    movie.type = 1;
    movie.animation = 1;
    movie.cinematic = 25;
    require(!g.peers[1]->beginStage(movie), "Client initiated the shared cinematic");
    for (const auto field : {0, 1, 2, 3, 4, 5}) {
        auto invalid = movie;
        switch (field) {
        case 0:
            invalid.cinematic = 24;
            break;
        case 1:
            invalid.level = 12;
            break;
        case 2:
            invalid.type = 0;
            break;
        case 3:
            invalid.animation = 2;
            break;
        case 4:
            invalid.same = true;
            break;
        case 5:
            invalid.rewind = {1};
            break;
        }
        require(!g.peers[0]->beginStage(invalid), "Invalid native cinematic accepted");
    }
    require(g.peers[0]->beginStage(movie), "Native cinematic broadcast failed");
    for (unsigned slot = 1; slot < g.count; ++slot) {
        std::optional<Stage> received;
        until([&] {
            g.poll();
            received = g.peers[slot]->takeStage();
            return received.has_value();
        });
        require(*received == movie && g.peers[slot]->cinematicActive(),
                "Replica lost the native cinematic or its barrier");
        require(!g.peers[slot]->takeState(), "Old world crossed the cinematic boundary");
    }
    require(!g.peers[0]->beginStage(movie), "Overlapping cinematic accepted");
    require(!g.peers[0]->take(), "Simulation advanced during a shared cinematic");
    WorldState obsolete;
    obsolete.tick = frame.tick;
    obsolete.bytes = {1};
    require(!g.peers[0]->publish(1, obsolete), "World advanced during a shared cinematic");
    // Native videos stop input and world frames. Reliable heartbeats must keep
    // the connection alive beyond both normal simulation timeout deadlines.
    const auto wait = std::chrono::steady_clock::now() + std::chrono::seconds(21);
    while (std::chrono::steady_clock::now() < wait) {
        g.poll();
        Sleep(10);
    }
    require(g.peers[0]->cinematicReady(), "Host could not finish its native movie");
    require(g.peers[1]->cinematicReady() && g.peers[1]->cinematicReady(),
            "Local cinematic readiness was not idempotent");
    require(g.peers[2]->cinematicReady(), "Third player readiness failed");
    g.poll();
    require(g.peers[0]->cinematicActive(), "Faster peers skipped the slow player's movie");
    require(g.peers[3]->cinematicReady(), "Last player readiness failed");
    until([&] {
        g.poll();
        return std::all_of(g.peers.begin(), g.peers.begin() + g.count,
                           [](const auto& p) { return !p->cinematicActive(); });
    });
    require(!g.peers[0]->cinematicReady(), "Readiness accepted outside a cinematic");
    const auto resumed = g.step(1);
    g.publish(resumed.tick);
    until([&] {
        g.poll();
        return g.peers[1]->takeState().has_value();
    });
    std::puts(
        "PASS native shared cinematic preserves heartbeat, ordering and all-player readiness");
}
void stageEvents() {
    Group g(2, 0, "127.0.0.1", {}, {1, 23});
    g.ready();
    g.step(0);
    g.publish(0, 40000);
    // Supersede a view that may be only partly queued, then publish the new
    // floor. The event must survive state coalescing and preserve native args.
    Stage stage{1, 1, 0, 0, false, {}, {}};
    for (unsigned i = 0; i < stage.seeds.size(); ++i)
        stage.seeds[i] = 0x12340000 + i;
    stage.stateFlags = {0x10000, (1u << (44 - 32)) | (1u << (48 - 32))};
    stage.sourceRoom = -8;
    stage.departureAnimations = {"UseItem", "LightTravel"};
    {
        auto invalid = stage;
        invalid.departureAnimations = {std::string(Stage::maxDepartureAnimationLength + 1, 'x')};
        require(!g.peers[0]->beginStage(invalid), "Oversized departure animation accepted");
        const auto message = stageMessage(invalid);
        Reader reader(std::span(message.bytes).subspan(1));
        rejects([&] { readStageChunk(reader); }, "Oversized departure animation decoded");
        invalid.departureAnimations.assign(Stage::maxDepartureAnimations + 1, "Trapdoor");
        require(!g.peers[0]->beginStage(invalid), "Too many departure animations accepted");
        const auto crowded = stageMessage(invalid);
        Reader crowdedReader(std::span(crowded.bytes).subspan(1));
        rejects([&] { readStageChunk(crowdedReader); }, "Too many departure animations decoded");
    }
    for (int invalidRoom : {-21, 169}) {
        auto invalid = stage;
        invalid.sourceRoom = invalidRoom;
        require(!g.peers[0]->beginStage(invalid), "Invalid floor source room accepted");
    }
    require(g.peers[0]->beginStage(stage), "Stage broadcast failed");
    std::optional<Stage> received;
    until([&] {
        g.poll();
        received = g.peers[1]->takeStage();
        return received.has_value();
    });
    require(received->stateFlags == stage.stateFlags,
            "Native floor event lost alternate-route and ascent flags");
    require(*received == stage, "Native floor event changed arguments");
    require(!g.peers[1]->takeState(), "Old floor view survived its begin event");
    g.step(1);
    g.publish(1);
    std::optional<WorldState> world;
    until([&] {
        g.poll();
        world = g.peers[1]->takeState();
        return world.has_value();
    });
    require(world->tick == 1, "Floor event damaged subsequent world transfer");
    const auto identity = g.peers[1]->identity();
    auto checkpoint = g.peers[0]->settings();
    checkpoint.characters = {7, 2};
    checkpoint.snapshot = {1};
    require(g.peers[0]->checkpoint(checkpoint, 2), "Updated roster checkpoint failed");
    g.peers[1]->abort("isolated connection loss");
    require(!g.peers[1]->transportLost(), "A local abort was reported as a transport failure");
    until([&] {
        g.peers[0]->poll();
        return g.peers[0]->connectedMask() == 1;
    });
    require(g.peers[1]->reconnect(), "Automatic return connection failed");
    until([&] {
        g.poll();
        return g.peers[1]->phase() == Phase::waiting;
    });
    require(g.peers[1]->identity() == identity, "Automatic return lost player identity");
    require(g.peers[1]->settings().characters == checkpoint.characters,
            "Automatic return lost the current roster or reused the original characters");
    require(g.peers[0]->beginStage({2, 2, 0, 0, false, {}, {}}), "Second stage broadcast failed");
    g.poll();
    require(!g.peers[1]->takeStage() && g.peers[1]->phase() == Phase::waiting,
            "Waiting player entered an online floor animation");
    g.peers[1]->close();
    until([&] {
        g.peers[0]->poll();
        return g.peers[0]->connectedMask() == 1;
    });
    require(g.peers[1]->reconnect(), "Manual return after closing failed");
    require(!g.peers[1]->reconnect(), "Repeated click replaced an in-flight connection");
    require(!g.peers[0]->reconnect(), "Host reconnected to itself");
    until([&] {
        g.poll();
        return g.peers[1]->phase() == Phase::waiting;
    });
    require(g.peers[1]->identity() == identity && g.peers[1]->slot() == 1,
            "Manual return lost player identity or seat");
    std::puts("PASS native floor begin precedes new state; automatic return retains identity until "
              "a checkpoint is supplied");
}
void rejoinDuringBarrier() {
    enum class Timing { waiting, loading, playing, first, ending, deathWaiting, deathLoading };
    for (auto timing : {Timing::waiting, Timing::loading, Timing::playing, Timing::first,
                        Timing::ending, Timing::deathWaiting, Timing::deathLoading}) {
        Group g(3);
        g.ready();
        g.step(0);
        auto& host = *g.peers[0];
        auto& guest = *g.peers[1];
        auto& online = *g.peers[2];
        guest.close();
        until([&] {
            g.poll();
            return host.connectedMask() == 5;
        });
        g.step(1);
        require(guest.reconnect(), "Reconnecting seat rejected");
        until([&] {
            g.poll();
            return guest.phase() == Phase::waiting;
        });
        auto load = [&] {
            Start saved = host.settings();
            saved.snapshot.resize(4096, 0x41);
            require(host.checkpoint(saved, 2), "Rejoin checkpoint failed");
            until([&] {
                g.poll();
                return guest.phase() == Phase::running;
            });
        };
        if (timing != Timing::waiting && timing != Timing::deathWaiting)
            load();
        const bool death = timing == Timing::deathWaiting || timing == Timing::deathLoading;
        if (timing == Timing::ending || death) {
            // Queue readiness without polling the host. The ending is committed first.
            if (timing != Timing::deathWaiting)
                require(guest.ready(), "Late guest ready rejected");
            require(host.beginEnding(death ? ending::gameOver : ending::firstCinematic),
                    "Could not send ending");
            until([&] {
                g.poll();
                return guest.phase() == Phase::closed;
            });
            require(host.connectedMask() == 5 && !guest.takeEnding(),
                    "Late loader joined an ending it could not receive");
            until([&] {
                g.poll();
                return online.takeEnding().has_value();
            });
            if (death) {
                auto fresh = host.settings().metadata();
                fresh.seed = "QWERTY12";
                require(host.restart(fresh), "Missing seat blocked game-over restart");
                until([&] {
                    g.poll();
                    return online.takeRestart();
                });
                require(host.ready() && online.ready(), "Active players could not start");
                g.step(0);
                require(guest.reconnect(), "Restart lost the disconnected player's identity");
                until([&] {
                    g.poll();
                    return guest.phase() == Phase::waiting && host.checkpointNeeded();
                });
                continue;
            }
            require(online.returnToLobby() && host.returnToLobby(), "Ending return failed");
            until([&] {
                host.poll();
                online.poll();
                guest.poll();
                return host.phase() == Phase::lobby && online.phase() == Phase::lobby;
            });
            require(host.players() == 2 && online.slot() == 1, "A nonparticipant blocked return");
            continue;
        }
        Stage movie;
        movie.epoch = 1;
        movie.level = 13;
        movie.type = 1;
        movie.animation = 1;
        movie.cinematic = 25;
        require(host.beginStage(movie), "Cinematic start failed");
        until([&] {
            g.poll();
            return online.takeStage() == movie;
        });
        if (timing == Timing::waiting) {
            Start saved = host.settings();
            saved.snapshot.resize(4096, 0x41);
            require(!host.checkpointNeeded() && !host.checkpoint(saved, 2),
                    "Started rejoin from an unfinished cinematic");
        }
        auto play = [&] {
            require(guest.ready(), "Local engine readiness failed");
            until([&] {
                g.poll();
                return guest.takeStage() == movie;
            });
            require(guest.cinematicActive() && host.connectedMask() == 5,
                    "Loading seat admitted before its movie");
        };
        if (timing == Timing::playing || timing == Timing::first)
            play();
        if (timing == Timing::first) {
            require(guest.cinematicReady(), "Early movie completion rejected");
            until([&] {
                g.poll();
                return host.connectedMask() == 7;
            });
            require(guest.cinematicActive(), "Guest resumed before the party");
        }
        require(host.cinematicReady() && online.cinematicReady(), "Online party failed movie");
        until([&] {
            g.poll();
            return !host.cinematicActive() && !online.cinematicActive();
        });
        if (timing != Timing::first) {
            require(host.connectedMask() == 5, "Guest admitted before local movie");
        }
        if (timing == Timing::waiting) {
            require(!guest.takeStage() && guest.phase() == Phase::waiting,
                    "Unloaded guest received movie");
            load();
            require(guest.ready(), "Guest could not return after party resumed");
        } else if (timing != Timing::first) {
            if (timing == Timing::loading)
                play();
            require(guest.cinematicActive(), "Unfinished local movie released");
            require(guest.cinematicReady(), "Late movie completion rejected");
        }
        until([&] {
            g.poll();
            return !guest.cinematicActive() && host.connectedMask() == 7;
        });
        const auto step = g.step(2);
        g.publish(step.tick);
        until([&] {
            g.poll();
            return guest.takeState().has_value();
        });
    }
}

void stageDuringRejoin() {
    rejoinDuringBarrier();
    Group g(2);
    g.ready();
    g.step(0);
    const auto identity = g.peers[1]->identity();
    g.peers[1]->close();
    until([&] {
        g.poll();
        return g.peers[0]->connectedMask() == 1;
    });
    g.step(1);
    g.peers[1] = std::make_unique<TestSession>();
    require(
        g.peers[1]->join("127.0.0.1", g.peers[0]->port(), "state-test", identity, {}, testAccess()),
        "Returning connection failed");
    until([&] {
        g.poll();
        return g.peers[1]->phase() == Phase::waiting;
    });
    Start saved = g.peers[0]->settings();
    saved.snapshot.resize(65537, 0x47);
    require(g.peers[0]->checkpoint(saved, 2), "Current-floor checkpoint failed");
    until([&] {
        g.poll();
        return g.peers[1]->phase() == Phase::running;
    });
    require(g.peers[0]->beginStage({1, 1, 0, 0, false, {}, {}}),
            "First loading floor event failed");
    Stage last{2, 2, 0, 0, false, {}, {}};
    last.stateFlags[1] = 1u << (44 - 32);
    last.sourceRoom = -8;
    last.departureAnimations = {"Trapdoor"};
    require(g.peers[0]->beginStage(last), "Second loading floor event failed");
    g.poll();
    require(!g.peers[1]->takeStage(), "Native event reached an unprepared engine");
    require(g.peers[1]->ready(), "Returning readiness failed");
    std::optional<Stage> received;
    until([&] {
        g.poll();
        received = g.peers[1]->takeStage();
        return received.has_value();
    });
    require(*received == last, "Slow loader missed the latest floor event");
    std::puts(
        "PASS host floor changes during guest loading are delivered before the first live view");
}
void rewindTransaction() {
    Group g(2);
    g.ready();
    g.step(0);
    g.publish(0, 40000);
    Stage value{1, 1, 0, 12, false, {}, {}};
    value.stateFlags[1] = 1u << (44 - 32);
    value.sourceRoom = -9;
    value.rewind.resize(300001);
    unsigned random = 17;
    for (auto& b : value.rewind) {
        random = random * 1664525 + 1013904223;
        b = random >> 24;
    }
    require(g.peers[0]->beginStage(value), "Rewind transfer failed");
    g.step(1);
    g.publish(1);
    std::optional<Stage> received;
    until([&] {
        g.poll();
        received = g.peers[1]->takeStage();
        return received.has_value();
    });
    require(*received == value, "Chunked native rewind checkpoint changed");
    std::optional<WorldState> world;
    until([&] {
        g.poll();
        world = g.peers[1]->takeState();
        return world.has_value();
    });
    require(world->tick == 1, "Rewind did not precede its new world state");
    std::puts("PASS large native rewind is reliable and precedes subsequent world views");
}
void progression() {
    Progress local, shared, current;
    local.achievements[7] = 1;
    shared.achievements[9] = 1;
    current = shared;
    current.achievements[11] = 1;
    local.counters[0] = 12;
    shared.counters[0] = 1000;
    current.counters[0] = 1003;
    const auto merged = mergeProgress(local, shared, current);
    require(merged.achievements[7] && !merged.achievements[9] && merged.achievements[11] &&
                merged.counters[0] == 15,
            "Local progression isolation failed");
    std::puts("PASS local progression remains isolated");
}
void rKeyTransaction() {
    for (unsigned restart : {1u, 2u}) {
        Group g(2);
        g.ready();
        g.step(0);
        Stage value;
        value.epoch = 1;
        value.level = 1;
        value.restart = restart;
        for (unsigned i = 0; i < value.seeds.size(); ++i)
            value.seeds[i] = 0x12345600 + i;
        require(g.peers[0]->beginStage(value), "R Key event failed");
        g.step(1);
        g.publish(1);
        std::optional<Stage> event;
        until([&] {
            g.poll();
            event = g.peers[1]->takeStage();
            return event.has_value();
        });
        require(*event == value, "Native R Key mode or pre-restart Seeds changed");
        std::optional<WorldState> world;
        until([&] {
            g.poll();
            world = g.peers[1]->takeState();
            return world.has_value();
        });
        require(world->tick == 1, "R Key event did not precede its new floor state");
        auto invalid = value;
        invalid.restart = 3;
        require(!g.peers[0]->beginStage(invalid), "Unbounded native restart kind was accepted");
        invalid = value;
        invalid.same = true;
        require(!g.peers[0]->beginStage(invalid), "Native restart mixed with same-floor animation");
    }
    std::puts("PASS native restart kinds preserve pre-restart seeds and precede world state");
}
void roomCommands() {
    Group g(2);
    g.ready();
    g.step(0);
    RoomRequest request{1, 0, 0, 0, 84, 71, true};
    require(!g.peers[0]->requestRoom(request), "Host submitted a remote player command");
    require(g.peers[1]->requestRoom(request), "Guest native room command failed");
    std::optional<RoomRequest> received;
    until([&] {
        g.poll();
        received = g.peers[0]->takeRoomRequests()[1];
        return received.has_value();
    });
    require(*received == request, "Native room command changed source or animation");
    require(!g.peers[0]->takeRoomRequests()[1], "Room command repeated after consumption");
    std::puts("PASS native Mod room requests retain source and owner; commands consume once");
}
void inputRooms() {
    Group g(2);
    g.ready();
    g.step(0);
    const InputRoom source{3, 84, 1}, destination{3, 71, 1};
    InputFrame press;
    press.values[2] = 65535;
    press.triggered = 1u << 6;
    require(g.peers[1]->submit(0, press, source), "Source room input failed");
    require(g.peers[1]->submit(1, {}, source), "Source release failed");
    until([&] {
        g.poll();
        return g.peers[0]->inputSequences()[1] == 1;
    });
    auto frame = g.step(1);
    require(frame.inputRooms[1] == source && frame.inputs[1].triggered == press.triggered,
            "Source input lost room identity or short press");
    require(g.peers[1]->submit(2, press, source), "Queued source press failed");
    require(g.peers[1]->submit(3, {}, destination), "Destination input failed");
    until([&] {
        g.poll();
        return g.peers[0]->inputSequences()[1] == 3;
    });
    frame = g.step(2);
    require(frame.inputRooms[1] == destination && frame.inputs[1].triggered == 0,
            "Source room edge leaked into the destination");
    press.triggered |= menuActionMask;
    require(g.peers[1]->submit(4, press, source), "Source menu press failed");
    auto intro = destination;
    intro.introSerial = 19;
    intro.introActive = true;
    require(g.peers[1]->submit(5, {}, intro), "Intro room input failed");
    until([&] {
        g.poll();
        return g.peers[0]->inputSequences()[1] == 5;
    });
    frame = g.step(3);
    require(frame.inputRooms[1] == intro && frame.inputs[1].triggered == menuActionMask,
            "Room transfer swallowed a menu edge or lost intro acknowledgement");
    require(g.peers[1]->submit(6, press, intro), "Intro gameplay input failed");
    intro.introActive = false;
    require(g.peers[1]->submit(7, {}, intro), "Intro completion input failed");
    until([&] {
        g.poll();
        return g.peers[0]->inputSequences()[1] == 7;
    });
    frame = g.step(4);
    require(frame.inputRooms[1] == intro && frame.inputs[1].triggered == press.triggered,
            "Intro completion discarded input from the same room");
    std::puts("PASS input room identity and edges stay within room boundaries");
}
void compressionLimits() {
    StateCompression compression;
    rejects([&] { compression.compress({}); }, "Empty state accepted");
    rejects([&] { compression.compress(std::vector<std::uint8_t>(maxWorldSize + 1)); },
            "Oversized state accepted");
    for (const auto& plain :
         {std::vector<std::uint8_t>{0xff}, std::vector<std::uint8_t>(maxWorldSize, 42)}) {
        require(compression.expand(compression.compress(plain)) == plain,
                "Compression boundary round trip failed");
        require(compression.expand(compression.compress(plain, plain), plain) == plain,
                "Prefix compression raw fallback or maximum size failed");
    }
    std::vector<int> ids(600);
    for (unsigned i = 0; i < ids.size(); ++i)
        ids[i] = i + 1;
    const auto base = isaac::tests::records::frame(ids, 1);
    std::reverse(ids.begin(), ids.end());
    const auto current = isaac::tests::records::frame(ids, 23);
    const auto delta = compression.compressWorld(current, base);
    require(delta.size() <= compression.compress(current, base).size() &&
                compression.expandWorld(delta, base) == current,
            "World delta lost records or exceeded the ordinary encoding");
    require(delta.front() == StateCompression::recordsPrefix,
            "Dense reordered entities did not use the acknowledged identity baseline");
    const auto full = compression.compressWorld(current);
    require(compression.expandWorld(full) == current,
            "Independent combat recovery changed the view");
    rejects([&] { compression.expandWorld(delta); }, "A combat delta used an absent baseline");
    rejects([&] { compression.expand(delta, base); }, "Record frame entered an ordinary channel");
    auto nested = delta;
    nested[StateCompression::headerSize] = StateCompression::recordsPrefix;
    rejects([&] { compression.expandWorld(nested, base); }, "Recursive record envelope accepted");
    const auto otherLayout = isaac::tests::records::frame(ids, 23, true);
    require(compression.compressWorld(otherLayout, base) ==
                    compression.compress(otherLayout, base) &&
                compression.compressWorld(current, otherLayout) ==
                    compression.compress(current, otherLayout),
            "Unknown creation-field layout interrupted the opaque world transfer");
    auto tiny = isaac::tests::records::frame({7}, 1);
    require(compression.compressWorld(tiny) == compression.compress(tiny),
            "Small combat frames gained a record header");
    const auto initial = isaac::tests::records::burst(0);
    const auto moving = isaac::tests::records::burst(4);
    const auto ordinary = compression.compress(moving, initial);
    const auto predicted = compression.compressWorld(moving, initial);
    require(ordinary.size() <= 1024 && predicted.size() < ordinary.size() &&
                compression.expandWorld(predicted, initial) == moving,
            "Sub-datagram motion did not use its acknowledged baseline");
    RecordPreference preferred, other;
    isaac::core::record_delta::RowCache rows;
    const auto dense = [](std::vector<std::uint8_t> frame) {
        // Keep a large, identical private prefix to exercise the sampled path.
        constexpr unsigned prefix = 65536;
        frame[9] = 1;
        frame[11] = 0;
        frame.insert(frame.begin() + 12, prefix - 1, 0);
        return frame;
    };
    const auto start = dense(initial), next = dense(moving);
    const auto expected = compression.compressWorld(next, start);
    bool skipped = false, resampled = false;
    for (unsigned i = 0; i < 48; ++i) {
        if (preferred.prefer(next.size(), start.size()))
            skipped = true;
        else if (skipped)
            resampled = true;
        const auto encoded = compression.compressWorld(next, start, &preferred, &rows);
        require(encoded == expected && compression.expandWorld(encoded, start) == next,
                "Sampled motion lost a byte or changed its envelope");
    }
    require(skipped && resampled && !other.prefer(next.size(), start.size()) && rows.reused(),
            "Per-peer sampling did not warm up, resample or isolate a new peer");
    StateCompression receiver;
    const auto constrained =
        compression.compressWorld(next, start, &other, &rows, isaac::compression::Effort::compact);
    require(constrained.front() == StateCompression::recordsPrefix &&
                receiver.expandWorld(constrained, start) == next &&
                compression.compressWorld(next, start, &preferred, &rows) == expected,
            "Bandwidth-limited record compression changed the view or another peer");
    auto invalidLayout = next;
    invalidLayout.pop_back();
    require(compression.compressWorld(invalidLayout, start, &preferred, &rows) ==
                    compression.compress(invalidLayout, start) &&
                !preferred.prefer(next.size(), start.size()),
            "Malformed shape did not restore ordinary compression");
    Writer raw(Message::world);
    raw.bytes.clear();
    raw.u8(0);
    raw.u32(3);
    raw.u8(0);
    raw.u8(0x80);
    raw.u8(0xff);
    require(compression.expand(raw.bytes) == std::vector<std::uint8_t>({0, 0x80, 0xff}),
            "Plain mode failed");
    for (std::size_t size = 0; size < raw.bytes.size(); ++size)
        rejects([&] { compression.expand(std::span(raw.bytes).first(size)); },
                "Truncated plain state accepted");
    auto invalid = raw.bytes;
    invalid.push_back(0);
    rejects([&] { compression.expand(invalid); }, "Trailing plain state data accepted");
    invalid = raw.bytes;
    invalid[0] = 255;
    rejects([&] { compression.expand(invalid); }, "Unknown compression mode accepted");
    invalid = raw.bytes;
    std::fill(invalid.begin() + 1, invalid.begin() + 5, 0);
    rejects([&] { compression.expand(invalid); }, "Zero-length state accepted");
    invalid = raw.bytes;
    invalid[0] = 1;
    rejects([&] { compression.expand(invalid); }, "Invalid compressed payload accepted");
    const auto compressed = compression.compress(std::vector<std::uint8_t>(10000, 42));
    invalid = compressed;
    invalid.pop_back();
    rejects([&] { compression.expand(invalid); }, "Truncated compressed payload accepted");
    invalid = compressed;
    invalid[4] ^= 1;
    rejects([&] { compression.expand(invalid); }, "Incorrect expanded size accepted");
}
void modAdvisory() {
    for (bool knownHost : {true, false}) {
        TestSession host, same, other, unknownGuest;
        require(host.host(0, "test", knownHost ? "base" : "", testAccess()), "Host failed");
        auto observe = [&](unsigned players, ModStatus expected, TestSession& peer) {
            until([&] {
                host.poll();
                same.poll();
                peer.poll();
                return host.players() == players && same.phase() == Phase::lobby &&
                       same.players() == players && host.modStatus() == expected &&
                       same.modStatus() == expected &&
                       (players != 3 ||
                        (peer.phase() == Phase::lobby && peer.modStatus() == expected));
            });
        };
        const std::uint8_t unknown = knownHost ? 0 : 1;
        require(same.join("127.0.0.1", host.port(), "test", {}, "base", testAccess()),
                "Join failed");
        observe(2, {0, unknown}, other);
        require(other.join("127.0.0.1", host.port(), "test", {}, "other", testAccess()),
                "Join failed");
        observe(3, {4, unknown}, other);
        other.close();
        observe(2, {0, unknown}, other);
        require(unknownGuest.join("127.0.0.1", host.port(), "test", {}, {}, testAccess()),
                "Rejoin failed");
        observe(3, {0, static_cast<std::uint8_t>(unknown | 4)}, unknownGuest);
        same.close();
        until([&] {
            host.poll();
            unknownGuest.poll();
            return unknownGuest.slot() == 1 &&
                   unknownGuest.modStatus() == ModStatus{0, static_cast<std::uint8_t>(unknown | 2)};
        });
        unknownGuest.close();
        until([&] {
            host.poll();
            return host.players() == 1 && host.modStatus() == ModStatus{};
        });
    }
}
void lobby() {
    TestSession host, guest;
    require(!host.ready() && !host.submit(0, {}) && !host.command(Command::pause),
            "Idle session accepted gameplay");
    require(host.host(0, "test", "mods", testAccess()), "Host failed");
    Start start;
    start.seed = "YV039KQF";
    require(host.choose({0, false}) && !host.start(start), "Unready host started a solo run");
    require(guest.join("127.0.0.1", host.port(), "test", {}, "mods", testAccess()), "Join failed");
    auto poll = [&] {
        host.poll();
        guest.poll();
    };
    until([&] {
        poll();
        return host.players() == 2 && guest.phase() == Phase::lobby;
    });
    require(host.modStatus() == ModStatus{} && guest.modStatus() == ModStatus{},
            "Identical Mods reported different");
    require(!guest.start(start), "Guest started session");
    require(host.choose({1, true}) && guest.choose({2, false}), "Choice failed");
    until([&] {
        poll();
        return host.choices()[1].character == 2;
    });
    start.characters = {1, 2, 0, 0};
    require(!host.start(start), "Unready guest started");
    require(guest.choose({2, true}), "Guest ready choice failed");
    until([&] {
        poll();
        return host.choices()[1].ready && guest.choices()[0].ready;
    });
    start.seed = "short";
    require(!host.start(start), "Invalid seed accepted");
    start.seed = "YV039KQF";
    start.difficulty = 4;
    require(!host.start(start), "Invalid difficulty accepted");
    start.difficulty = 0;
    start.characters[1] = 3;
    require(!host.start(start), "Mismatched character accepted");
    start.characters[1] = 2;
    require(host.start(start), "Ready lobby did not start");
    until([&] {
        poll();
        return guest.phase() == Phase::running;
    });
    require(guest.settings().characters == start.characters && guest.settings().seed == start.seed,
            "Start settings changed");
    require(!host.choose({}) && !guest.choose({}), "Running session changed lobby choice");
}
void runRules() {
    const RunRules rules{1001, 2, 23, 0, true, 1};
    const RunRules external{isaac::externalRuleBase, 1, 0, 0, true, 0, 17};
    auto hostAccess = testAccess(), guestAccess = testAccess();
    auto common = external;
    common.contract += 2;
    common.options = isaac::roomOptions::lootRoll;
    hostAccess.rules.push_back({external.id, external.version, external.contract});
    guestAccess.rules.push_back({external.id, external.version, external.contract + 1});
    auto framesOnly = common;
    ++framesOnly.contract;
    hostAccess.rules.push_back({common.id, common.version, common.contract});
    guestAccess.rules.push_back(
        {common.id, common.version, common.contract, isaac::SyncModes::both});
    hostAccess.rules.push_back(
        {framesOnly.id, framesOnly.version, framesOnly.contract, isaac::SyncModes::both});
    guestAccess.rules.push_back(
        {framesOnly.id, framesOnly.version, framesOnly.contract, isaac::SyncModes::lockstepOnly});
    TestSession host, guest;
    require(host.host(0, "test", {}, hostAccess), "Host failed");
    require(guest.join("127.0.0.1", host.port(), "test", {}, {}, guestAccess), "Join failed");
    auto poll = [&] {
        host.poll();
        guest.poll();
    };
    until([&] {
        poll();
        return host.players() == 2 && guest.phase() == Phase::lobby;
    });
    require(!host.configureRules(external) && !guest.rulesAvailable(external),
            "Different external namespaces qualified for the same challenge");
    require(!host.configureRules(framesOnly) && !guest.rulesAvailable(framesOnly),
            "A lockstep-only guest qualified in state sync");
    require(host.configureRules(common),
            "Shared challenge rejected with different local catalogues");
    until([&] {
        poll();
        return guest.rules() == common;
    });
    require(guest.rulesAvailable(common) && guest.rules().options == isaac::roomOptions::lootRoll,
            "Guest lost shared declaration or host room options");
    require(!guest.configureRules(rules), "Guest changed run rules");
    require(host.configureRules(rules), "Host configuration failed");
    until([&] {
        poll();
        return guest.rules() == rules;
    });
    require(host.choices()[0].character == 23 && guest.choices()[1].character == 23,
            "Lobby did not publish locked characters");
    require(!guest.choose({0, true}) && !host.choose({0, true}), "Character lock bypassed");
    require(guest.choose({23, true}) && host.choose({23, true}), "Ready failed");
    guest.poll(); // Old ready packet is now on the wire, before the host changes rules.
    auto revised = rules;
    revised.version = 3;
    require(host.configureRules(revised), "Revision failed");
    until([&] {
        poll();
        return guest.rules() == revised;
    });
    for (int i = 0; i < 10; ++i)
        poll();
    require(!host.choices()[0].ready && !host.choices()[1].ready,
            "Old ready packet accepted after rules changed");
    Start value;
    value.seed = "YV039KQF";
    value.rules = revised;
    value.characters.fill(23);
    require(!host.start(value), "Unready rule revision started");
    require(host.choose({23, true}) && guest.choose({23, true}), "Revised ready failed");
    until([&] {
        poll();
        return host.choices()[1].ready;
    });
    value.difficulty = 1;
    require(!host.start(value), "Locked difficulty bypassed");
    value.difficulty = 0;
    value.rules = rules;
    require(!host.start(value), "Stale start rules accepted");
    require(host.configureRules({}), "Cannot leave challenge mode");
    until([&] {
        poll();
        return guest.rules().id == 0;
    });
    require(guest.choose({7, false}), "Normal character selection was not restored");
    for (unsigned n = 2; n <= 4; ++n) {
        Group g(n, 0, "127.0.0.1", rules);
        g.ready();
        g.step(0);
        const unsigned slot = n - 1;
        const auto identity = g.peers[slot]->identity();
        g.peers[slot]->close();
        const auto mask = ((1u << n) - 1) & ~(1u << slot);
        until([&] {
            g.poll();
            return g.peers[0]->connectedMask() == mask;
        });
        require(g.step(1).connected == mask, "Disconnected seat remained active");
        g.peers[slot] = std::make_unique<TestSession>();
        require(g.peers[slot]->join("127.0.0.1", g.peers[0]->port(), "state-test", identity, {},
                                    testAccess()),
                "Challenge rejoin failed");
        until([&] {
            g.poll();
            return g.peers[slot]->phase() == Phase::waiting;
        });
        auto checkpoint = g.peers[0]->settings();
        checkpoint.snapshot.resize(6507, 42);
        auto wrong = checkpoint;
        wrong.rules = {};
        require(!g.peers[0]->checkpoint(wrong, 2), "Rejoin changed live run rules");
        require(g.peers[0]->checkpoint(checkpoint, 2), "Challenge checkpoint rejected");
        until([&] {
            g.poll();
            return g.peers[slot]->phase() == Phase::running;
        });
        require(g.peers[slot]->rules() == rules && g.peers[slot]->settings().rules == rules &&
                    g.peers[slot]->slot() == slot &&
                    g.peers[slot]->settings().snapshot == checkpoint.snapshot,
                "Rejoin lost challenge identity, roster or snapshot");
        require(g.peers[slot]->ready(), "Rejoined engine rejected");
        until([&] {
            g.poll();
            return g.peers[0]->connectedMask() == (1u << n) - 1;
        });
    }
}
struct WirePeer {
    ENetHost* endpoint = nullptr;
    ENetPeer* peer = nullptr;
    bool legacy = false;
    std::vector<std::vector<std::uint8_t>> received;
    explicit WirePeer(bool listen = false) {
        require(enet_initialize() == 0, "Wire fixture initialization failed");
        ENetAddress address{};
        endpoint = enet_host_create(listen ? &address : nullptr, 1, datagram::channelCount, 0, 0);
        require(endpoint != nullptr, "Wire fixture endpoint failed");
        endpoint->checksum = enet_crc32;
        endpoint->mtu = datagram::mtu - sizeof(enet_uint32);
    }
    ~WirePeer() {
        enet_host_destroy(endpoint);
        enet_deinitialize();
    }
    void connect(std::uint16_t port, std::uint32_t connectData = compatibilityConnectData) {
        ENetAddress address{};
        address.host = htonl(INADDR_LOOPBACK);
        address.port = port;
        peer = enet_host_connect(endpoint, &address, datagram::channelCount, connectData);
        require(peer != nullptr, "Wire fixture connect failed");
    }
    void poll() {
        ENetEvent event{};
        while (enet_host_service(endpoint, &event, 0) > 0) {
            if (event.type == ENET_EVENT_TYPE_CONNECT) {
                peer = event.peer;
                if (legacy && event.data != legacyProtocolVersion)
                    enet_peer_disconnect_now(event.peer, 0);
            } else if (event.type == ENET_EVENT_TYPE_RECEIVE) {
                received.emplace_back(event.packet->data,
                                      event.packet->data + event.packet->dataLength);
                enet_packet_destroy(event.packet);
            }
        }
    }
    void sendPacket(std::span<const std::uint8_t> bytes,
                    enet_uint8 channel = datagram::reliableChannel) {
        auto* packet = enet_packet_create(bytes.data(), bytes.size(), ENET_PACKET_FLAG_RELIABLE);
        require(packet && enet_peer_send(peer, channel, packet) == 0, "Wire fixture send failed");
        enet_host_flush(endpoint);
    }
    void identify(const BuildIdentity& build) {
        sendPacket(compatibilityPacket(build));
    }
    void send(const Writer& message) {
        Writer envelope(static_cast<Message>(datagram::Envelope::message));
        envelope.u32(0);
        envelope.bytes.insert(envelope.bytes.end(), message.bytes.begin(), message.bytes.end());
        sendPacket(envelope.bytes);
    }
};
void datagramRetry() {
    const auto connect = [](WirePeer& receiver, WirePeer& sender) {
        sender.connect(receiver.endpoint->address.port);
        until([&] {
            sender.poll();
            receiver.poll();
            return receiver.peer && receiver.peer->state == ENET_PEER_STATE_CONNECTED &&
                   sender.peer->state == ENET_PEER_STATE_CONNECTED;
        });
    };
    // Reproduce a ping whose exponential retry lands on successive outages.
    // Age just this sent command; ENet still decides whether to retry or close.
    const auto survives = [&](enet_uint32 ackAge, enet_uint32 retryMs, unsigned attempts) {
        WirePeer receiver(true), sender;
        connect(receiver, sender);
        auto& peer = *sender.peer;
        enet_peer_ping(&peer);
        enet_host_flush(sender.endpoint);
        require(!enet_list_empty(&peer.sentReliableCommands), "No pending ping");
        auto& ping =
            *reinterpret_cast<ENetOutgoingCommand*>(enet_list_front(&peer.sentReliableCommands));
        require((ping.command.header.command & ENET_PROTOCOL_COMMAND_MASK) ==
                    ENET_PROTOCOL_COMMAND_PING,
                "Unexpected reliable traffic before ping");
        const auto now = enet_time_get();
        ping.sendAttempts = attempts;
        ping.roundTripTimeout = retryMs;
        ping.sentTime = now - retryMs - 1;
        peer.nextTimeout = now - 1;
        peer.lastReceiveTime = now;
        refreshPeerTimeout(peer);
        peer.lastReceiveTime = now - ackAge;
        peer.earliestTimeout = 0;
        refreshPeerTimeout(peer);
        sender.poll();
        if (peer.state != ENET_PEER_STATE_CONNECTED)
            return false;
        require(ping.sendAttempts == attempts + 1, "The pending ping was never retried");
        return true;
    };
    constexpr enet_uint32 fresh = 250, silent = 6000, lostPing = 8000;
    constexpr unsigned retries = 7;
    require(!survives(silent, lostPing, retries), "A silent link gained an extra retry");
    require(!survives(fresh, 2 * lostPing, retries + 1), "Fresh ACKs masked a stuck transfer");
    require(survives(fresh, lostPing, retries), "One lost ping closed a live connection");

    // A small dependency at the front of the ordered channel can back off
    // for six seconds even after later reliable datagrams are acknowledged.
    // Leave it in ENet's own queue and exercise its real retry and de-duplication.
    enum class Pending { control, recovery, fragments, behindPing, pingOnly };
    const auto retried = [&](enet_uint32 age, enet_uint32 ackAge, enet_uint32 rtt,
                             unsigned attempts, Pending kind = Pending::control) {
        WirePeer receiver(true), sender;
        connect(receiver, sender);
        auto& peer = *sender.peer;
        until([&] {
            receiver.poll();
            sender.poll();
            return enet_list_empty(&peer.sentReliableCommands);
        });
        const bool ping = kind == Pending::behindPing || kind == Pending::pingOnly;
        if (ping)
            enet_peer_ping(&peer);
        const auto channel =
            kind == Pending::recovery ? datagram::recoveryChannel : datagram::reliableChannel;
        const std::vector<std::uint8_t> payload(kind == Pending::fragments ? 2 * datagram::mtu : 42,
                                                9);
        if (kind == Pending::pingOnly)
            enet_host_flush(sender.endpoint);
        else
            sender.sendPacket(payload, channel);
        require(!enet_list_empty(&peer.sentReliableCommands), "No pending reliable control");
        auto& head =
            *reinterpret_cast<ENetOutgoingCommand*>(enet_list_front(&peer.sentReliableCommands));
        require(ping ? (head.command.header.command & ENET_PROTOCOL_COMMAND_MASK) ==
                           ENET_PROTOCOL_COMMAND_PING
                     : head.command.header.channelID == channel && head.packet,
                "Unexpected reliable head");
        const auto now = enet_time_get();
        head.sendAttempts = attempts;
        head.roundTripTimeout = 6000;
        head.sentTime = now - age;
        peer.nextTimeout = head.sentTime + head.roundTripTimeout;
        peer.roundTripTime = rtt;
        peer.roundTripTimeVariance = 100;
        peer.lastReceiveTime = now - ackAge;
        auto& blocked =
            *reinterpret_cast<ENetOutgoingCommand*>(enet_list_back(&peer.sentReliableCommands));
        if (kind == Pending::behindPing) {
            require(&head != &blocked && blocked.packet, "No pending packet behind ping");
            blocked.sentTime = head.sentTime;
            blocked.roundTripTimeout = 500;
        }
        refreshPeerTimeout(peer);
        sender.poll();
        const bool advanced = kind == Pending::behindPing ? blocked.sendAttempts == 2
                                                          : head.sendAttempts == attempts + 1;
        until([&] {
            receiver.poll();
            sender.poll();
            return enet_list_empty(&peer.sentReliableCommands);
        });
        require(kind == Pending::pingOnly
                    ? receiver.received.empty()
                    : receiver.received.size() == 1 && receiver.received.front() == payload,
                "Reliable recovery repeated or altered the control");
        return advanced;
    };
    require(!retried(800, silent, 80, 5) && !retried(800, 900, 80, 5),
            "An old ACK advanced a silent channel");
    require(!retried(100, 10, 80, 5) && !retried(800, 10, 750, 5),
            "Reliable recovery raced the delivery window");
    require(!retried(800, fresh, 80, 1) && !retried(800, fresh, 80, retries),
            "An initial or exhausted attempt bypassed normal backoff");
    require(!retried(800, fresh, 80, 5, Pending::recovery) &&
                !retried(800, fresh, 80, 5, Pending::fragments),
            "Bulk traffic borrowed the small control retry");
    require(retried(800, fresh, 80, 6),
            "A lost control blocked the ordered channel despite newer ACKs");
    require(!retried(800, fresh, 80, 4, Pending::pingOnly) &&
                retried(800, fresh, 80, 4, Pending::behindPing),
            "A backed-off heartbeat masked a later expired reliable timer");
}
void simultaneousJoins() {
    NetworkIo io;
    const BuildIdentity build{testVersion, "simultaneous-joins"};
    const auto listener = io.listenDatagram(0, build);
    ENetAddress address{};
    address.host = htonl(INADDR_LOOPBACK);
    address.port = listener->port;
    std::array<std::shared_ptr<ConnectionPipe>, maxPlayers - 1> guests;
    for (auto& guest : guests)
        guest = io.connectDatagram(address, build);

    // All guests can finish their transport handshake between two host game frames.
    until([&] {
        return std::all_of(guests.begin(), guests.end(), [](const auto& guest) {
            return guest->state != ConnectionPipe::connecting;
        });
    });
    for (const auto& guest : guests) {
        require(guest->state == ConnectionPipe::connected, "A concurrent guest was disconnected");
        require(listener->accepted.pop().has_value(), "A concurrent guest was missing at accept");
    }
    require(listener->accepted.empty(), "A concurrent guest was accepted twice");
}
void receiveIsolation() {
    auto io = std::make_shared<NetworkIo>();
    const BuildIdentity build{testVersion, "receive-isolation"};
    auto listener = io->listenDatagram(0, build);
    ENetAddress address{};
    address.host = htonl(INADDR_LOOPBACK);
    address.port = listener->port;
    std::array<std::unique_ptr<Socket>, 2> senders;
    std::array<std::shared_ptr<ConnectionPipe>, 2> receivers;
    for (unsigned i = 0; i < senders.size(); ++i) {
        senders[i] = std::make_unique<Socket>(io, io->connectDatagram(address, build));
        until([&] {
            if (auto pipe = listener->accepted.pop())
                receivers[i] = std::move(*pipe);
            return receivers[i] && receivers[i]->state.load() == ConnectionPipe::connected &&
                   senders[i]->pipe->state.load() == ConnectionPipe::connected;
        });
    }
    // Leave one game-thread consumer stalled while its peer fills reliable
    // capacity. Both receiving connections share the same ENet endpoint.
    for (unsigned i = 0; i < 200; ++i) {
        Writer message(Message::communication);
        message.u32(i);
        senders[0]->sendMessage(message);
    }
    Writer healthy(Message::communication);
    healthy.u32(12345);
    senders[1]->sendMessage(healthy);
    until([&] {
        senders[0]->flush();
        if (auto packet = receivers[1]->incoming.pop()) {
            Reader reader(packet->bytes);
            require(reader.u8() == static_cast<unsigned>(Message::communication) &&
                        reader.u32() == 12345,
                    "Healthy connection received the wrong control message");
            reader.finish();
            return true;
        }
        return false;
    });
    until([&] {
        senders[0]->flush();
        return receivers[0]->state.load() == ConnectionPipe::failed;
    });
    require(receivers[1]->state.load() == ConnectionPipe::connected,
            "One overflowing consumer disconnected another player");
    require(receivers[0]->error == "Connection receive queue limit exceeded",
            "Overflow did not report the connection-local receive limit");
    listener->closing.store(true);
    io->signal();
}
void savedLobby() {
    using Mode = isaac::SyncMode;
    using Result = Session::StartResult;
    struct Case {
        Mode target;
        bool early;
        bool mismatch;
    };
    for (auto [target, early, mismatch] :
         {Case{Mode::state, true, false}, Case{Mode::state, false, false},
          Case{Mode::lockstep, false, false}, Case{Mode::lockstep, false, true}}) {
        const auto initial = target == Mode::state ? Mode::lockstep : Mode::state;
        TestSession host, guest;
        require(host.host(0, "save", "same", testAccess(), {}, {}, initial), "Host failed");
        auto saved = host.playerRoster();
        saved.players.emplace_back(32, 'a');
        saved.bots = 1;
        Start settings;
        settings.seed = "YV039KQF";
        settings.snapshot = {5, 6, 7};
        settings.characters = {1, 2, 3};
        settings.rules.options = isaac::roomOptions::lootRoll;
        const Session::SavedLobby lobby{target, 3};
        if (early) {
            const std::array<std::uint16_t, 2> others{1, 2};
            require(host.configureBots(others), "Initial bot setup failed");
            require(host.tryStart(settings, saved, lobby) == Result::waitingForParty &&
                        !host.lockstep() && host.rules() == settings.rules && host.players() == 2 &&
                        host.botCount() == 1 && host.choices()[1].character == 3,
                    "Continue did not restore the saved room while waiting for its guest");
        }
        require(guest.join("127.0.0.1", host.port(), "save", saved.players[1],
                           mismatch ? "different" : "same", testAccess()),
                "Join failed");
        auto poll = [&] {
            host.poll();
            guest.poll();
            if (host.phase() == Phase::failed || guest.phase() == Phase::failed)
                throw std::runtime_error(host.error() + guest.error());
        };
        until([&] {
            poll();
            return guest.phase() == Phase::lobby && guest.players() == (early ? 3 : 2);
        });
        const auto before = host.playerRoster();
        const auto rules = host.rules();
        const bool mode = host.lockstep();
        auto wrong = saved;
        std::swap(wrong.players[0], wrong.players[1]);
        require(host.tryStart(settings, wrong, lobby) == Result::originalHost &&
                    host.playerRoster() == before && host.rules() == rules &&
                    host.lockstep() == mode,
                "Refused save changed room settings");
        if (mismatch) {
            require(host.tryStart(settings, saved, lobby) == Result::modsRequired &&
                        host.playerRoster() == before && host.rules() == rules && !host.lockstep(),
                    "Lockstep restore bypassed the Mod check or changed the lobby");
            continue;
        }
        auto unavailable = settings;
        unavailable.characters[2] = 99;
        require(host.tryStart(unavailable, saved, lobby) == Result::characterUnavailable &&
                    host.playerRoster() == before && host.rules() == rules &&
                    host.lockstep() == mode,
                "Unavailable bot changed room settings");
        require(host.choose({0, true}), "Host choice failed");
        if (early)
            require(host.tryStart(settings, saved, lobby) == Result::waitingForParty &&
                        host.phase() == Phase::lobby,
                    "Saved lobby started with an unready guest");
        require(guest.choose({0, true}), "Guest choice failed");
        until([&] {
            poll();
            return host.choices()[1].ready;
        });
        require(host.tryStart(settings, saved, lobby) == Result::started, "Continue failed");
        until([&] {
            poll();
            return guest.phase() == Phase::running && host.phase() == Phase::running;
        });
        require(host.playerRoster() == saved && guest.slot() == 1 &&
                    host.lockstep() == (target == Mode::lockstep) &&
                    guest.lockstep() == host.lockstep() &&
                    guest.settings().snapshot == settings.snapshot &&
                    guest.rules() == settings.rules && guest.botMask() == 4 &&
                    guest.settings().characters[2] == 3,
                "Guest lost its seat or received the wrong saved configuration");
    }
}
void lobbyBots() {
    const std::array<std::uint16_t, 2> bots{1, 2};
    const std::array<std::uint16_t, maxPlayers - 1> full{};
    for (auto mode : {isaac::SyncMode::state, isaac::SyncMode::lockstep}) {
        TestSession host;
        require(host.host(0, "solo", "same", testAccess(), {}, {}, mode), "Solo host failed");
        Start settings;
        settings.seed = "YV039KQF";
        require(host.choose({0, true}) && host.start(settings) && host.ready() &&
                    host.submit(0, {}),
                "A single ready host could not start");
        auto solo = host.take();
        require(solo && solo->players == 1 && solo->connected == 1 && !solo->assisted &&
                    host.playerRoster().valid(1),
                "Solo frame waited for a missing peer");
        require(!host.configureBots(bots), "Added a bot during a run");
        TestSession team;
        require(team.host(0, "team", "same", testAccess(), {}, {}, mode) &&
                    team.configureBots(full) && team.players() == maxPlayers &&
                    team.choose({0, true}) && team.start(settings) && team.ready() &&
                    team.submit(0, {}),
                "A full team of bots blocked the host");
        const auto all = team.take();
        require(all && all->players == maxPlayers && all->connected == 1 &&
                    all->assisted == (allPlayersMask & ~1u) && team.partyMask() == allPlayersMask &&
                    team.playerRoster().valid(maxPlayers),
                "Bot team did not simulate all seats");
    }
    TestSession host, guest;
    require(host.host(0, "bots", "same", testAccess(), {}, {}, isaac::SyncMode::lockstep),
            "Bot lobby creation failed");
    const std::array<std::uint16_t, 1> invalid{99};
    require(!host.configureBots(invalid) && host.configureBots(bots) && host.players() == 3 &&
                host.botMask() == 6 && host.choices()[2].ready && host.configureBots({}) &&
                host.players() == 1 && !host.choices()[2].ready && host.configureBots(bots),
            "Invalid bot selection or removal");
    require(guest.join("127.0.0.1", host.port(), "bots", {}, "same", testAccess()), "Join failed");
    auto poll = [&] {
        host.poll();
        guest.poll();
        if (host.phase() == Phase::failed || guest.phase() == Phase::failed)
            throw std::runtime_error(host.error() + guest.error());
    };
    until([&] {
        poll();
        return guest.players() == 4 && guest.phase() == Phase::lobby;
    });
    require(!host.configureBots(full) && !guest.configureBots({}) && guest.botCount() == 2 &&
                guest.botMask() == 12 && guest.connectedMask() == 3 && !guest.choices()[1].ready &&
                guest.choices()[2].character == 1 && guest.choices()[3].ready &&
                guest.choices()[3].character == 2,
            "Human joins inherited a bot seat or changed its character");
    require(host.choose({0, true}) && guest.choose({0, true}), "Human choice failed");
    until([&] {
        poll();
        return host.choices()[1].ready;
    });
    const auto roster = host.playerRoster();
    require(roster.valid(4) && roster.players.size() == 2 && roster.bots == 2,
            "Bots received reconnect credentials");
    Start settings;
    settings.seed = "YV039KQF";
    settings.characters = {0, 0, 1, 2};
    auto wrong = roster;
    wrong.players.emplace_back(32, 'c');
    --wrong.bots;
    settings.snapshot = {1};
    require(host.tryStart(settings, wrong) == Session::StartResult::originalParty,
            "A bot was allowed to replace a saved human");
    settings.snapshot.clear();
    require(host.start(settings), "Could not start with bots");
    until([&] {
        poll();
        return guest.phase() == Phase::running;
    });
    require(host.ready() && guest.ready() && host.submit(0, {}) && guest.submit(0, {}),
            "Human readiness with bots failed");
    std::optional<Frame> local, remote;
    until([&] {
        poll();
        local = host.take(true, [](Frame& frame) { frame.inputs[3].values[0] = 42; });
        return local.has_value();
    });
    until([&] {
        poll();
        remote = guest.take();
        return remote.has_value();
    });
    require(remote->players == 4 && remote->connected == 3 && remote->assisted == 12 &&
                remote->inputs[3].values[0] == 42,
            "Missing bot input in confirmed frame");
}
void roomOptions() {
    TestSession host, guest;
    require(host.host(0, "test", {}, testAccess()), "Host failed");
    require(guest.join("127.0.0.1", host.port(), "test", {}, {}, testAccess()), "Join failed");
    auto poll = [&] {
        host.poll();
        guest.poll();
    };
    until([&] {
        poll();
        return host.players() == 2 && guest.phase() == Phase::lobby;
    });
    require(host.publishChoicePreview(0, 0x1000001) && guest.publishChoicePreview(0, 0x1000002),
            "Initial personal preview failed");
    until([&] {
        poll();
        return guest.choices()[0].preview == 0x1000001 && host.choices()[1].preview == 0x1000002;
    });
    require(host.choose({0, true, 0x1000001}) && guest.choose({0, true, 0x1000002}),
            "Ready failed");
    until([&] {
        poll();
        return host.choices()[1].ready;
    });
    require(guest.publishChoicePreview(0, 0x1000022), "Preview refresh failed");
    until([&] {
        poll();
        return host.choices()[1].preview == 0x1000022;
    });
    require(host.choices()[1].ready && host.choices()[0].preview == 0x1000001,
            "Preview changed readiness or another peer's card");
    RunRules enabled;
    enabled.options = isaac::roomOptions::known;
    require(!guest.configureRules(enabled) && host.configureRules(enabled),
            "Room option authority incorrect");
    until([&] {
        poll();
        return guest.rules() == enabled;
    });
    require(!host.choices()[0].ready && !host.choices()[1].ready &&
                guest.choices()[0].preview == 0x1000001,
            "Option change lost marks or retained readiness");
    require(guest.choose({1, false, 0x1000010}), "Character selection failed");
    // An old-character refresh can already be in flight when a new choice arrives.
    require(guest.publishChoicePreview(0, 0x1000002), "Old local character was not published");
    until([&] {
        poll();
        return guest.choices()[1].character == 1;
    });
    require(host.choices()[1].preview == 0x1000010, "Stale preview replaced the new character");
    require(host.choose({0, true, 0x1000001}) && guest.choose({1, true, 0x1000010}),
            "New rule readiness failed");
    until([&] {
        poll();
        return host.choices()[1].ready;
    });
    Start start;
    start.seed = "YV039KQF";
    start.characters[1] = 1;
    require(!host.start(start), "Stale room options started");
    start.rules = enabled;
    // Cosmetic metadata arriving after Start must be harmless.
    require(guest.publishChoicePreview(1, 0x1000020), "Late preview enqueue failed");
    require(host.start(start), "Configured normal run did not start");
    until([&] {
        poll();
        return guest.phase() == Phase::running;
    });
    require(host.phase() == Phase::running && guest.settings().rules == enabled,
            "Late metadata interrupted start or dropped room options");
}

void wireRules(Writer& writer, const RunRules& rules) {
    writer.u16(rules.id);
    writer.u16(rules.version);
    writer.u16(rules.character);
    writer.u8(rules.difficulty);
    writer.u8(rules.transient);
    writer.u64(rules.options);
}
void accessWireValidation() {
    const LobbyAccess basic{{0}, {}, {0}};
    // Bypass Session::choose to exercise the authority's untrusted wire boundary.
    {
        TestSession host;
        require(host.host(0, "wire-access", {}, testAccess()), "Wire host failed");
        WirePeer remote;
        remote.connect(host.port());
        until([&] {
            host.poll();
            remote.poll();
            return remote.peer->state == ENET_PEER_STATE_CONNECTED;
        });
        Writer hello(Message::hello);
        remote.identify({testVersion, "wire-access"});
        hello.u16(protocolVersion);
        hello.string("wire-access");
        hello.string(std::string(32, 'a'));
        hello.string("");
        hello.access(basic);
        remote.send(hello);
        until([&] {
            host.poll();
            remote.poll();
            return host.players() == 2;
        });
        const auto choose = [&](std::uint16_t character) {
            Writer choice(Message::choice);
            choice.u32(0);
            choice.choice({character, true}, basic);
            remote.send(choice);
            Writer marker(Message::integration);
            const std::array<std::uint8_t, 1> bytes{1};
            marker.blob(bytes);
            remote.send(marker);
            until([&] {
                host.poll();
                remote.poll();
                return host.takeIntegration().has_value();
            });
        };
        choose(23);
        require(host.choices()[1] == Choice{}, "Raw choice bypassed local character access");
        choose(0);
        require(host.choices()[1] == Choice{0, true}, "Raw allowed choice rejected");
    }
    // A host cannot replace this peer's declaration or force an inaccessible start.
    for (unsigned scenario = 0; scenario < 6; ++scenario) {
        TestSession guest;
        WirePeer remote(true);
        const LobbyAccess local = scenario == 5 ? LobbyAccess{{0, 1}, {}, {0, 1}} : basic;
        require(
            guest.join("127.0.0.1", remote.endpoint->address.port, "wire-access", {}, {}, local),
            "Wire guest failed");
        until([&] {
            guest.poll();
            remote.poll();
            return remote.peer != nullptr;
        });
        Writer welcome(Message::welcome);
        remote.identify({testVersion, "wire-access"});
        welcome.u8(1);
        remote.send(welcome);
        const RunRules rules = scenario == 1 ? RunRules{1001, 2, 23, 0, true} : RunRules{};
        Writer lobby(Message::lobby);
        lobby.u8(2);
        lobby.u8(1);
        lobby.u8(2);
        lobby.u32(0);
        wireRules(lobby, rules);
        const std::array<LobbyAccess, 2> access{testAccess(), scenario == 2 ? testAccess() : local};
        for (const auto& value : access)
            lobby.access(value);
        for (unsigned i = 0; i < access.size(); ++i)
            lobby.choice(i == 1 && scenario == 5 ? Choice{0, true, 0, {0}} : Choice{}, access[i]);
        remote.send(lobby);
        if (scenario != 2) {
            Writer start(Message::start);
            wireRules(start, rules);
            start.string("YV039KQF");
            start.u8(0);
            start.u8(access.size());
            start.u8(access.size());
            for (unsigned i = 0; i < access.size(); ++i)
                start.u16(i == 1 ? (scenario < 3 ? 23 : scenario == 5 ? 1 : 0) : 0);
            start.progress(std::nullopt);
            start.string(std::string(32, 'b'));
            start.u32(0);
            start.u32(0);
            start.u8(3);
            start.u32(0);
            start.u64(snapshotHash({}));
            remote.send(start);
            if (scenario == 3 || scenario == 4) {
                Writer ending(Message::ending);
                ending.u8(6);
                ending.u8(scenario == 3 ? 1 : 2);
                ending.progress(Progress{});
                remote.send(ending);
            }
        }
        until([&] {
            guest.poll();
            remote.poll();
            return guest.phase() == Phase::failed;
        });
        require(guest.error().find(scenario == 5   ? "outside the selected candidates"
                                   : scenario >= 3 ? "Invalid authoritative ending"
                                   : scenario == 2 ? "changed local"
                                                   : "unavailable") != std::string::npos,
                "Client rejected forged access for an unrelated reason");
    }
}
void deferredChoice() {
    const auto access = testAccess();
    const Choice hostChoice{0, true, 0, {0, 1}}, guestChoice{3, true, 0, {3, 7}};
    require(access.allowsChoice(hostChoice) && hostChoice.accepts(1) && !hostChoice.accepts(3),
            "Deferred subset did not constrain launch");
    Writer encoded(Message::choice);
    encoded.choice(hostChoice, access);
    Reader decoded(encoded.bytes);
    decoded.u8();
    require(decoded.choice(access) == hostChoice, "Deferred choice round trip changed state");
    decoded.finish();
    for (std::size_t length = 1; length < encoded.bytes.size(); ++length)
        rejects(
            [&] {
                Reader truncated(std::span(encoded.bytes).first(length));
                truncated.u8();
                truncated.choice(access);
            },
            "Truncated deferred choice accepted");
    for (const auto& invalid : std::vector<Choice>{{0, true, 0, {0, 0}},
                                                   {0, true, 0, {1, 0}},
                                                   {0, true, 0, {0, 4096}},
                                                   {0, true, 0, {1}},
                                                   {0, true, 1, {0}}}) {
        require(!access.allowsChoice(invalid), "Invalid deferred subset accepted");
        rejects([&] { Writer(Message::choice).choice(invalid, access); },
                "Invalid deferred subset encoded");
    }
    for (auto mask : {0u, 0x40u, 0x41u, 2u}) {
        Writer invalid(Message::choice);
        invalid.u16(0);
        invalid.u8(1);
        invalid.u32(0);
        invalid.u8(1);
        invalid.u8(mask);
        rejects(
            [&] {
                Reader r(invalid.bytes);
                r.u8();
                r.choice(access);
            },
            "Empty, reserved or anchorless candidate mask accepted");
    }
    LobbyAccess maximum;
    for (unsigned i = 0; i < 256; ++i)
        maximum.characters.push_back(i);
    maximum.unlockedCharacters = maximum.characters;
    for (unsigned i = 1; i <= isaac::maxLobbyRules; ++i)
        maximum.rules.push_back({isaac::externalRuleBase, 1, 0x123456789abcdefULL + i});
    Writer roster(Message::lobby);
    for (unsigned i = 0; i < maxPlayers; ++i)
        roster.access(maximum);
    for (unsigned i = 0; i < maxPlayers; ++i)
        roster.choice({0, true, 0, maximum.characters}, maximum);
    require(roster.bytes.size() + 64 <= maxLobbyMessageSize,
            "Deferred roster exceeds message bound");
    Reader full(roster.bytes);
    full.u8();
    for (unsigned i = 0; i < maxPlayers; ++i)
        require(full.access() == maximum, "Maximum access changed");
    for (unsigned i = 0; i < maxPlayers; ++i)
        require(full.choice(maximum).candidates == maximum.characters, "Maximum subset changed");
    full.finish();

    TestSession host, guest;
    require(host.host(0, "deferred-choice", {}, access), "Deferred host failed");
    require(guest.join("127.0.0.1", host.port(), "deferred-choice", {}, {}, access),
            "Deferred guest failed");
    const auto poll = [&] {
        host.poll();
        guest.poll();
        require(host.phase() != Phase::failed && guest.phase() != Phase::failed,
                "Deferred session failed");
    };
    until([&] {
        poll();
        return host.players() == 2 && guest.phase() == Phase::lobby;
    });
    require(host.choose(hostChoice) && guest.choose(guestChoice) && guest.choose(guestChoice),
            "Repeated deferred readiness failed");
    // A concrete preview queued before the lobby acknowledgement cannot expose a role.
    require(guest.publishChoicePreview(0, 0x1000001), "Old preview enqueue failed");
    until([&] {
        poll();
        return guest.choices()[0] == hostChoice && guest.choices()[1] == guestChoice;
    });
    require(!host.publishChoicePreview(0, 0x1000001) && !guest.publishChoicePreview(3, 0x1000001),
            "Deferred choice accepted a personal preview");
    RunRules options;
    options.options = isaac::roomOptions::known;
    require(host.configureRules(options), "Deferred room rules failed");
    until([&] {
        poll();
        return guest.rules() == options;
    });
    require(!host.choices()[0].ready && !host.choices()[1].ready &&
                guest.choices()[0].candidates == hostChoice.candidates &&
                guest.choices()[1].candidates == guestChoice.candidates,
            "Rule change resolved a deferred choice or retained readiness");
    const RunRules fixed{1001, 3, 23, 0, true};
    require(host.configureRules(fixed), "Fixed rule change failed");
    until([&] {
        poll();
        return guest.rules() == fixed;
    });
    require(host.choices()[0].candidates.empty() && guest.choices()[1].candidates.empty() &&
                guest.choices()[1].character == 23 && !host.choose(hostChoice) &&
                !guest.choose(guestChoice),
            "Fixed challenge retained deferred selection");
    require(host.configureRules({}), "Normal rule restore failed");
    until([&] {
        poll();
        return guest.rules() == RunRules{};
    });
    require(host.choose(hostChoice) && guest.choose(guestChoice), "Deferred readiness failed");
    until([&] {
        poll();
        return host.choices()[1] == guestChoice;
    });
    Start start;
    start.seed = "YV039KQF";
    start.characters[0] = 1;
    start.characters[1] = 2;
    require(!host.start(start), "Launch ignored the deferred subset");
    start.characters[1] = 7;
    require(host.start(start), "Resolved launch failed");
    until([&] {
        poll();
        return guest.phase() == Phase::running;
    });
    require(guest.settings().characters == start.characters && host.choices()[0] == hostChoice &&
                guest.choices()[1] == guestChoice,
            "Launch exposed the roster in lobby choices or changed its result");
    require(host.ready() && guest.ready() && host.submit(0, {}), "Deferred engine setup failed");
    until([&] {
        poll();
        if (const auto frame = host.take()) {
            host.completed(frame->tick);
            return true;
        }
        return false;
    });
    require(host.beginEnding(ending::firstCinematic), "Deferred ending failed");
    until([&] {
        poll();
        return guest.takeEnding().has_value();
    });
    require(host.returnToLobby() && guest.returnToLobby(), "Deferred return failed");
    until([&] {
        poll();
        return host.phase() == Phase::lobby && guest.phase() == Phase::lobby;
    });
    require(!guest.choices()[0].ready && !guest.choices()[1].ready &&
                guest.choices()[0].candidates == hostChoice.candidates &&
                guest.choices()[1].candidates == guestChoice.candidates,
            "Return revealed the previous result or retained readiness");
}

void lobbyAccess() {
    accessWireValidation();
    LobbyAccess declared{{0}, {{isaac::externalRuleBase, 1, 17, isaac::SyncModes::both}}, {0}};
    Writer supported(Message::hello);
    supported.access(declared);
    for (auto bad : {0u, 4u, 255u}) {
        supported.bytes.back() = bad;
        rejects(
            [&] {
                Reader r(supported.bytes);
                r.u8();
                r.access();
            },
            "Invalid rule capability received");
    }
    declared.rules.push_back({isaac::externalRuleBase, 1, 17, isaac::SyncModes::stateOnly});
    require(!declared.valid(), "A rule cannot be declared twice with different modes");
    const RunRules rules{1001, 2, 23, 0, true};
    const LobbyAccess basic{{0}, {}, {0}};
    require(LobbyAccess{}.valid() && !LobbyAccess{}.allowsCharacter(0) &&
                !LobbyAccess{}.allowsRules(rules, isaac::SyncMode::state),
            "Empty profile declaration granted access");
    LobbyAccess maximum;
    for (unsigned i = 0; i < 256; ++i)
        maximum.characters.push_back(i);
    maximum.unlockedCharacters = maximum.characters;
    for (unsigned i = 1; i <= isaac::maxLobbyRules; ++i)
        maximum.rules.push_back({isaac::externalRuleBase, 1, 0x123456789abcdefULL + i});
    Writer encoded(Message::lobby);
    for (unsigned i = 0; i < maxPlayers; ++i)
        encoded.access(maximum);
    require(encoded.bytes.size() + 64 <= maxLobbyMessageSize,
            "Access roster exceeds message bound");
    Reader roundtrip(encoded.bytes);
    roundtrip.u8();
    for (unsigned i = 0; i < maxPlayers; ++i)
        require(roundtrip.access() == maximum, "Access round trip changed IDs");
    roundtrip.finish();
    Writer single(Message::hello);
    single.access(testAccess());
    for (std::size_t length = 1; length < single.bytes.size(); ++length)
        rejects(
            [&] {
                Reader shortRead(std::span(single.bytes).first(length));
                shortRead.u8();
                shortRead.access();
            },
            "Truncated access declaration accepted");
    const std::vector<LobbyAccess> invalidAccess{
        {{0, 0}, {}, {0}},
        {{1, 0}, {}, {0, 1}},
        {{65535}, {}, {65535}},
        {{0}, {{0, 1}}, {0}},
        {{0}, {{1, 0}}, {0}},
        {{0}, {{2, 1}, {1, 1}}, {0}},
        {{0}, {{1, 1}, {1, 1}}, {0}},
        {{0}, {}, {}},
        {{0}, {}, {0, 0}},
    };
    for (const auto& invalid : invalidAccess) {
        require(!invalid.valid(), "Invalid access IDs accepted");
        rejects([&] { single.access(invalid); }, "Invalid access encoded");
        TestSession rejected;
        require(!rejected.host(0, "access-test", {}, invalid), "Host accepted invalid access");
    }
    maximum.characters.push_back(256);
    require(!maximum.valid(), "Oversized character list accepted");
    maximum.characters.pop_back();
    maximum.rules.push_back({65, 1});
    require(!maximum.valid(), "Oversized rule list accepted");
    for (const auto& bytes : std::vector<std::vector<std::uint8_t>>{{1, 1},
                                                                    {0, 0, 65},
                                                                    {0, 2, 0, 0, 0, 0, 0, 0},
                                                                    {0, 0, 1, 0, 0, 0, 1},
                                                                    {0, 1, 0, 0, 2, 0}})
        rejects(
            [&] {
                Reader invalid(bytes);
                invalid.access();
            },
            "Malformed access wire data accepted");

    struct Lobby {
        std::vector<std::unique_ptr<TestSession>> peers;
        explicit Lobby(const std::vector<LobbyAccess>& profiles) {
            peers.push_back(std::make_unique<TestSession>());
            require(peers[0]->host(0, "access-test", {}, profiles[0]), "Access host failed");
            for (std::size_t i = 1; i < profiles.size(); ++i)
                add(profiles[i]);
        }
        void poll() {
            for (auto& peer : peers)
                if (peer) {
                    peer->poll();
                    require(peer->phase() != Phase::failed, peer->error().c_str());
                }
        }
        void add(const LobbyAccess& profile) {
            peers.push_back(std::make_unique<TestSession>());
            require(
                peers.back()->join("127.0.0.1", peers[0]->port(), "access-test", {}, {}, profile),
                "Access guest failed");
            until([&] {
                poll();
                return std::all_of(peers.begin(), peers.end(), [&](const auto& peer) {
                    return peer->players() == peers.size();
                });
            });
        }
        void chooseAll(std::uint16_t character) {
            for (auto& peer : peers)
                require(peer->choose({character, true}), "Allowed choice rejected");
            until([&] {
                poll();
                for (unsigned i = 0; i < peers.size(); ++i)
                    if (!peers[0]->choices()[i].ready)
                        return false;
                return true;
            });
        }
    };
    // No participant may borrow the host's access, including saved-seat Resume.
    for (unsigned n = 2; n <= 4; ++n) {
        for (unsigned locked = 0; locked < n; ++locked) {
            std::vector<LobbyAccess> profiles(n, testAccess());
            profiles[locked] = basic;
            Lobby lobby(profiles);
            for (unsigned i = 0; i < n; ++i) {
                require(lobby.peers[i]->localAccess() == profiles[i], "Local access changed");
                require(!lobby.peers[i]->rulesAvailable(rules), "Shared unlock leaked to a peer");
                for (unsigned j = 0; j < n; ++j)
                    require(lobby.peers[i]->access()[j] == profiles[j], "Roster access mismatch");
            }
            require(!lobby.peers[0]->configureRules(rules), "Locked participant entered rules");
            require(!lobby.peers[locked]->choose({23, false}) &&
                        !lobby.peers[locked]->choose({23, true}),
                    "Locked local character could be selected or readied");
            lobby.chooseAll(0);
            Start start;
            start.seed = "YV039KQF";
            start.characters[locked] = 23;
            require(!lobby.peers[0]->start(start), "Host started a locked character");
            start.snapshot.resize(123, 42);
            require(!lobby.peers[0]->start(start), "Resume bypassed saved character access");
            start.characters[locked] = 0;
            require(lobby.peers[0]->start(start), "Allowed ordinary Resume rejected");
            until([&] {
                lobby.poll();
                return std::all_of(lobby.peers.begin(), lobby.peers.end(), [](const auto& peer) {
                    return peer->phase() == Phase::running;
                });
            });
        }
        // A permitted forced character is insufficient without its rule key.
        auto missingRule = testAccess();
        missingRule.rules.clear();
        std::vector<LobbyAccess> profiles(n, testAccess());
        profiles.back() = missingRule;
        Lobby noRule(profiles);
        require(!noRule.peers[0]->configureRules(rules), "Missing rule key ignored");
    }
    // Empty declarations are fail-closed even through a direct start call.
    {
        Lobby empty({{}, {}});
        Start start;
        start.seed = "YV039KQF";
        require(!empty.peers[0]->choose({0, true}) && !empty.peers[0]->start(start),
                "Missing profile declaration granted an implicit default character");
    }
    // A consumed new-run resource must not lock an already unlocked saved actor.
    {
        const LobbyAccess noResource{{0}, {}, {0, 9}};
        Lobby lobby({basic, noResource});
        lobby.chooseAll(0);
        Start start;
        start.seed = "YV039KQF";
        start.characters[1] = 9;
        require(!lobby.peers[1]->choose({9, true}) && !lobby.peers[0]->start(start),
                "Unavailable new-run character was selected");
        start.snapshot.resize(123, 42);
        require(lobby.peers[0]->start(start), "Resume consumed new-run availability again");
        until([&] {
            lobby.poll();
            return lobby.peers[1]->phase() == Phase::running;
        });
        require(lobby.peers[0]->ready() && lobby.peers[1]->ready(), "Resume ready failed");
        until([&] {
            lobby.poll();
            return lobby.peers[0]->connectedMask() == 3;
        });
        const auto identity = lobby.peers[1]->identity();
        lobby.peers[1]->close();
        lobby.peers[1].reset();
        until([&] {
            lobby.poll();
            return lobby.peers[0]->connectedMask() == 1;
        });
        lobby.peers[1] = std::make_unique<TestSession>();
        require(lobby.peers[1]->join("127.0.0.1", lobby.peers[0]->port(), "access-test", identity,
                                     {}, noResource),
                "Unlocked rejoin failed");
        until([&] {
            lobby.poll();
            return lobby.peers[1]->phase() == Phase::waiting;
        });
        require(lobby.peers[0]->checkpoint(start, 0), "Unlocked rejoin checkpoint failed");
        until([&] {
            lobby.poll();
            return lobby.peers[1]->phase() == Phase::running;
        });
        require(lobby.peers[1]->settings().characters[1] == 9,
                "Rejoin replaced an unlocked saved actor");
    }
    // An ineligible late arrival can enter the lobby, but invalidates readiness.
    for (unsigned n = 2; n <= 4; ++n) {
        Lobby lobby(std::vector<LobbyAccess>(n - 1, testAccess()));
        require(lobby.peers[0]->configureRules(rules), "Eligible rule setup failed");
        until([&] {
            lobby.poll();
            return std::all_of(lobby.peers.begin(), lobby.peers.end(),
                               [&](const auto& peer) { return peer->rules() == rules; });
        });
        lobby.chooseAll(23);
        lobby.add(basic);
        for (unsigned i = 0; i < n; ++i) {
            require(!lobby.peers[0]->choices()[i].ready, "Late locked arrival retained readiness");
            require(!lobby.peers[i]->choose({23, true}), "Locked lobby accepted ready");
        }
        Start start;
        start.seed = "YV039KQF";
        start.rules = rules;
        start.characters.fill(23);
        require(!lobby.peers[0]->start(start), "Late locked arrival started rules");
        require(lobby.peers[0]->configureRules({}), "Cannot return to ordinary rules");
        until([&] {
            lobby.poll();
            return std::all_of(lobby.peers.begin(), lobby.peers.end(),
                               [](const auto& peer) { return peer->rules().id == 0; });
        });
        require(lobby.peers[0]->choices()[n - 1].character == 0 &&
                    lobby.peers.back()->choices()[n - 1].character == 0,
                "Returning to ordinary rules retained a locked character");
        lobby.chooseAll(0);
    }
    // Compaction must carry the profile with its identity, and erase departed data.
    {
        const LobbyAccess other{{0, 7}, {}, {0, 7}};
        Lobby lobby({testAccess(), basic, other, testAccess()});
        lobby.peers[1]->close();
        lobby.peers[1].reset();
        until([&] {
            lobby.poll();
            return lobby.peers[0]->players() == 3 && lobby.peers[2]->slot() == 1 &&
                   lobby.peers[3]->slot() == 2;
        });
        require(lobby.peers[0]->access()[1] == other &&
                    lobby.peers[0]->access()[2] == testAccess() &&
                    lobby.peers[0]->access()[3] == LobbyAccess{},
                "Lobby compaction moved or retained the wrong profile");
        require(lobby.peers[2]->localAccess() == other && lobby.peers[2]->choose({7, true}),
                "Compacted peer lost its local choice access");
        require(!lobby.peers[2]->choose({23, true}), "Compacted peer inherited departed access");
    }
    // A new connection with the original identity must still qualify for its
    // saved character and rules; an unchanged Session reconnect preserves access.
    for (unsigned n = 2; n <= 4; ++n) {
        Group group(n, 0, "127.0.0.1", rules);
        group.ready();
        group.step(0);
        const auto slot = n - 1;
        const auto identity = group.peers[slot]->identity();
        group.peers[slot]->close();
        group.peers[slot].reset();
        const auto departedMask = ((1u << n) - 1) & ~(1u << slot);
        until([&] {
            group.poll();
            return group.peers[0]->connectedMask() == departedMask;
        });
        require(group.step(1).connected == departedMask,
                "Access rejoin fixture did not disconnect");
        for (unsigned missing = 0; missing < 2; ++missing) {
            auto denied = testAccess();
            if (missing)
                denied.rules.clear();
            else {
                denied.characters.pop_back();
                denied.unlockedCharacters.pop_back();
            }
            TestSession rejected;
            require(rejected.join("127.0.0.1", group.peers[0]->port(), "state-test", identity, {},
                                  denied),
                    "Denied rejoin did not connect");
            until([&] {
                group.poll();
                rejected.poll();
                return rejected.phase() == Phase::failed;
            });
            require(rejected.error().find("unavailable") != std::string::npos,
                    "Rejoin failed for an unrelated reason");
        }
        group.peers[slot] = std::make_unique<TestSession>();
        require(group.peers[slot]->join("127.0.0.1", group.peers[0]->port(), "state-test", identity,
                                        {}, testAccess()),
                "Eligible rejoin failed");
        until([&] {
            group.poll();
            return group.peers[slot]->phase() == Phase::waiting;
        });
        auto checkpoint = group.peers[0]->settings();
        checkpoint.snapshot.resize(123, 42);
        require(group.peers[0]->checkpoint(checkpoint, 2), "Eligible rejoin checkpoint failed");
        until([&] {
            group.poll();
            return group.peers[slot]->phase() == Phase::running;
        });
        require(group.peers[slot]->localAccess() == testAccess(), "Rejoin changed local access");
        require(group.peers[slot]->ready(), "Eligible rejoined engine rejected");
        until([&] {
            group.poll();
            return group.peers[0]->connectedMask() == (1u << n) - 1;
        });
        group.peers[slot]->abort("fixture disconnect");
        until([&] {
            group.peers[0]->poll();
            return group.peers[0]->connectedMask() != (1u << n) - 1;
        });
        require(group.peers[slot]->reconnect(), "Reconnect failed");
        until([&] {
            group.poll();
            return group.peers[slot]->phase() == Phase::waiting;
        });
        require(group.peers[slot]->localAccess() == testAccess(), "Reconnect lost local access");
    }
}
void handshake() {
    TestSession host, rejected;
    require(host.host(0, "supported", {}, testAccess()), "Host failed");
    require(rejected.join("127.0.0.1", host.port(), "incompatible", {}, {}, testAccess()),
            "Connection failed");
    until([&] {
        host.poll();
        rejected.poll();
        return rejected.phase() == Phase::failed;
    });
    require(host.phase() == Phase::lobby && host.players() == 1 && !rejected.error().empty(),
            "Rejected handshake damaged host");
    require(rejected.compatibilityFailure() &&
                rejected.compatibilityFailure()->issue == CompatibilityIssue::fingerprint &&
                rejected.compatibilityFailure()->localVersion == testVersion &&
                rejected.compatibilityFailure()->remoteVersion == testVersion,
            "Same-version DLL mismatch lost its specific failure");
    TestSession guest;
    require(guest.join("127.0.0.1", host.port(), "supported", {}, {}, testAccess()),
            "Valid join after rejection failed");
    until([&] {
        host.poll();
        guest.poll();
        return host.players() == 2 && guest.phase() == Phase::lobby;
    });
    for (const char* address : {"not a host", "[::1]:29506", "host:29506", "fe80::1%eth0"}) {
        TestSession badAddress;
        require(!badAddress.join(address, host.port(), "supported", {}, {}, testAccess()),
                "Invalid host address accepted");
    }
    TestSession badIdentity;
    require(!badIdentity.join("127.0.0.1", host.port(), "supported", "not-an-identity", {},
                              testAccess()),
            "Invalid identity accepted");
}
void requireCompatibilityFailure(Session& guest, CompatibilityIssue issue, std::string_view local,
                                 std::string_view remote) {
    const auto& failure = guest.compatibilityFailure();
    require(guest.phase() == Phase::failed && failure && failure->issue == issue &&
                failure->localVersion == local && failure->remoteVersion == remote,
            "Compatibility failure lost its reason or versions");
    require(!guest.takeState().has_value(), "Rejected connection exposed world state");
}
void compatibilityVersions() {
    static std::vector<std::string> logs;
    for (const auto& versions : {std::pair{"0.6.0", "0.5.1"}, std::pair{"0.5.1", "0.6.0"},
                                 std::pair{"0.6.0", "0.6.0-rc.1"}}) {
        logs.clear();
        Session host(versions.first, [](const std::string& message) { logs.push_back(message); });
        TestSession existing(versions.first), rejected(versions.second), accepted(versions.first);
        require(host.host(0, "same-dll", "host-mods", testAccess()), "Host failed");
        require(
            existing.join("127.0.0.1", host.port(), "same-dll", {}, "different-mods", testAccess()),
            "Existing peer join failed");
        until([&] {
            host.poll();
            existing.poll();
            return existing.phase() == Phase::lobby && host.players() == 2;
        });
        require(rejected.join("127.0.0.1", host.port(), "same-dll", {}, {}, testAccess()),
                "Rejected peer connection failed");
        until([&] {
            host.poll();
            existing.poll();
            rejected.poll();
            return rejected.phase() == Phase::failed;
        });
        requireCompatibilityFailure(rejected, CompatibilityIssue::version, versions.second,
                                    versions.first);
        until([&] {
            host.poll();
            return std::any_of(logs.begin(), logs.end(), [&](const auto& log) {
                return log.find("network_peer_removed") != std::string::npos &&
                       log.find(versions.first) != std::string::npos &&
                       log.find(versions.second) != std::string::npos;
            });
        });
        require(host.phase() == Phase::lobby && host.players() == 2 &&
                    existing.phase() == Phase::lobby && !existing.compatibilityFailure(),
                "Version rejection disrupted the room or existing peer");
        require(rejected.reconnect() && !rejected.compatibilityFailure(),
                "Retry did not clear the prior compatibility failure");
        until([&] {
            host.poll();
            existing.poll();
            rejected.poll();
            return rejected.phase() == Phase::failed;
        });
        requireCompatibilityFailure(rejected, CompatibilityIssue::version, versions.second,
                                    versions.first);
        require(accepted.join("127.0.0.1", host.port(), "same-dll", {}, {}, testAccess()),
                "Matching version join failed");
        until([&] {
            host.poll();
            existing.poll();
            accepted.poll();
            return host.players() == 3 && accepted.phase() == Phase::lobby;
        });
        require(accepted.slot() == 2 && host.modStatus() == ModStatus{2, 4},
                "Rejected peer kept its seat or third-party mods became mandatory");
    }
}
void compatibilityRejoin() {
    Group group(2);
    group.ready();
    group.step(0);
    const auto identity = group.peers[1]->identity();
    group.peers[1]->close();
    until([&] {
        group.peers[0]->poll();
        return group.peers[0]->connectedMask() == 1;
    });
    for (const bool changedVersion : {true, false}) {
        TestSession rejected(changedVersion ? "0.6.1" : testVersion);
        require(rejected.join("127.0.0.1", group.peers[0]->port(),
                              changedVersion ? "state-test" : "different-dll", identity, {},
                              testAccess()),
                "Rejoin connection failed");
        until([&] {
            group.peers[0]->poll();
            rejected.poll();
            return rejected.phase() == Phase::failed;
        });
        requireCompatibilityFailure(rejected,
                                    changedVersion ? CompatibilityIssue::version
                                                   : CompatibilityIssue::fingerprint,
                                    changedVersion ? "0.6.1" : testVersion, testVersion);
        require(group.peers[0]->phase() == Phase::running && group.peers[0]->connectedMask() == 1 &&
                    group.peers[0]->players() == 2 && !group.peers[0]->checkpointNeeded(),
                "Rejected rejoin changed the running room or requested a checkpoint");
    }
    require(group.step(1).connected == 1, "Rejected rejoin interrupted host simulation");
    require(group.peers[1]->reconnect(), "Matching reconnect failed");
    until([&] {
        group.poll();
        return group.peers[1]->phase() == Phase::waiting;
    });
    require(!group.peers[1]->compatibilityFailure(),
            "Reconnect retained a stale compatibility failure");
    auto checkpoint = group.peers[0]->settings();
    checkpoint.snapshot.resize(123, 42);
    require(group.peers[0]->checkpoint(checkpoint, 2), "Rejoin checkpoint failed");
    until([&] {
        group.poll();
        return group.peers[1]->phase() == Phase::running;
    });
    require(group.peers[1]->slot() == 1 && group.peers[1]->identity() == identity,
            "Rejected rejoin displaced the original seat");
}
void compatibilityWire() {
    enum class Scenario { protocol, version, legacy, silent, gameplay, malformed };
    for (const auto scenario : {Scenario::protocol, Scenario::version, Scenario::legacy,
                                Scenario::silent, Scenario::gameplay, Scenario::malformed}) {
        TestSession guest;
        WirePeer remote(true);
        remote.legacy = scenario == Scenario::legacy;
        require(guest.join("127.0.0.1", remote.endpoint->address.port, "wire-compatibility", {}, {},
                           testAccess()),
                "Wire join failed");
        until([&] {
            guest.poll();
            remote.poll();
            return remote.peer != nullptr;
        });
        if (scenario == Scenario::protocol || scenario == Scenario::version)
            remote.identify({scenario == Scenario::version ? "0.7.0" : testVersion,
                             "wire-compatibility", protocolVersion + 1});
        else if (scenario == Scenario::gameplay) {
            Writer start(Message::start);
            remote.send(start); // Must be rejected before any gameplay decoder runs.
        } else if (scenario == Scenario::malformed) {
            auto packet = compatibilityPacket({testVersion, "wire-compatibility"});
            packet.push_back(0);
            remote.sendPacket(packet);
        }
        until([&] {
            guest.poll();
            remote.poll();
            return guest.phase() == Phase::failed;
        });
        requireCompatibilityFailure(guest,
                                    scenario == Scenario::protocol ? CompatibilityIssue::protocol
                                    : scenario == Scenario::version
                                        ? CompatibilityIssue::version
                                        : CompatibilityIssue::unavailable,
                                    testVersion,
                                    scenario == Scenario::protocol  ? testVersion
                                    : scenario == Scenario::version ? "0.7.0"
                                                                    : "");
    }
    // A legacy guest bypassing the new connect marker still cannot enter a room.
    TestSession host;
    require(host.host(0, "wire-compatibility", {}, testAccess()), "Legacy fixture host failed");
    WirePeer legacy;
    legacy.connect(host.port(), legacyProtocolVersion);
    until([&] {
        host.poll();
        legacy.poll();
        return legacy.peer->state == ENET_PEER_STATE_CONNECTED;
    });
    Writer hello(Message::hello);
    hello.u16(legacyProtocolVersion);
    hello.string("wire-compatibility");
    hello.string(std::string(32, 'a'));
    hello.string("");
    hello.access(testAccess());
    legacy.send(hello);
    until([&] {
        host.poll();
        legacy.poll();
        return legacy.peer->state == ENET_PEER_STATE_DISCONNECTED;
    });
    require(host.phase() == Phase::lobby && host.players() == 1 && !legacy.received.empty(),
            "Legacy guest bypassed preflight or did not receive host metadata");
    require(readCompatibility(legacy.received.front()).version == testVersion,
            "Host metadata was lost while rejecting a legacy connection");
    TestSession valid;
    require(valid.join("127.0.0.1", host.port(), "wire-compatibility", {}, {}, testAccess()),
            "Join after legacy rejection failed");
    until([&] {
        host.poll();
        valid.poll();
        return valid.phase() == Phase::lobby && host.players() == 2;
    });
}
void addressRejoin(Group& g) {
    g.ready();
    g.step(0);
    const auto identity = g.peers[1]->identity();
    g.peers[1]->abort("address reconnection test");
    until([&] {
        g.peers[0]->poll();
        return g.peers[0]->connectedMask() == 1;
    });
    require(g.peers[1]->reconnect(), "Host address reconnect failed");
    until([&] {
        g.poll();
        return g.peers[1]->phase() == Phase::waiting;
    });
    require(g.peers[1]->identity() == identity, "Host address reconnect changed identity");
}
void hostNames() {
    Group g(2, 0, "localhost");
    addressRejoin(g);
    TestSession missing;
    require(missing.join("isaac-lan-does-not-exist.invalid", g.peers[0]->port(), "state-test", {},
                         {}, testAccess()),
            "Valid host name syntax rejected");
    until([&] {
        missing.poll();
        return missing.phase() == Phase::failed;
    });
    require(missing.error().find("resolve") != std::string::npos,
            "DNS failure lost its explanation");
    TestSession cancelled;
    require(cancelled.join("localhost", g.peers[0]->port(), "state-test", {}, {}, testAccess()),
            "DNS cancellation setup failed");
    cancelled.close();
    cancelled.poll();
    require(cancelled.phase() == Phase::closed && cancelled.resources().connections == 0,
            "A cancelled DNS request reopened the session");
}
void ipv6Addresses() {
    WirePeer winsock;
    constexpr std::uint16_t resolutionPort = 29506;
    ENetAddress loopback{};
    require(!enet_address_set_host_ip(&loopback, "127.0.0.1") &&
                datagramHeaderBytes(loopback) == ipv4HeaderBytes &&
                datagramHeaderBytes(accountAddress(1)) == ipv6HeaderBytes,
            "Unexpected datagram accounting for IPv4 or platform routes");
    for (const char* host : {"::1", "2001:db8::abcd", "fe80::1%7", "::ffff:127.0.0.1"}) {
        ENetAddress address{};
        address.port = resolutionPort;
        require(!enet_address_set_host_ip(&address, host) && address.family == ENET_ADDRESS_IPV6 &&
                    address.port == resolutionPort,
                "IPv6 literal parsing lost its family or port");
        const bool mapped = std::string_view(host).starts_with("::ffff:");
        require(datagramHeaderBytes(address) ==
                    (mapped ? datagramHeaderBytes(loopback) : ipv6HeaderBytes),
                "A dual-stack listener charged a different IP header than the client");
        char formatted[128]{};
        ENetAddress restored{};
        require(!enet_address_get_host_ip(&address, formatted, sizeof(formatted)) &&
                    !enet_address_set_host_ip(&restored, formatted) &&
                    enet_address_equal_host(&address, &restored),
                "IPv6 formatting lost address bits or scope");
        auto different = address;
        different.host6[0] ^= 1;
        require(!enet_address_equal_host(&address, &different), "IPv6 prefix was ignored");
        different = address;
        different.host6[15] ^= 1;
        require(!enet_address_equal_host(&address, &different), "IPv6 suffix was ignored");
        different = address;
        ++different.scopeID;
        require(!enet_address_equal_host(&address, &different), "IPv6 interface was ignored");
        address.host = ENET_HOST_BROADCAST;
        require(!enet_address_is_broadcast(&address), "IPv6 bypassed peer source validation");
    }
    ENetAddress invalid{};
    for (const char* host : {"2001:::1", "::ffff:999.0.0.1", "host.example"})
        require(enet_address_set_host_ip(&invalid, host) != 0,
                (std::string("Invalid literal was accepted: ") + host).c_str());
    for (const char* host : {"::1", "localhost"}) {
        const auto result = resolveHost(host, resolutionPort);
        until([&] { return result->ready.load(std::memory_order_acquire); });
        require(!result->error && !result->addresses.empty() &&
                    result->addresses.front().family == ENET_ADDRESS_IPV6,
                "Host resolution did not retain/prefer IPv6");
        for (const auto& address : result->addresses)
            require(address.port == resolutionPort, "DNS resolution lost the requested port");
        if (std::string_view(host) == "localhost")
            require(result->addresses.size() >= 2 &&
                        result->addresses[1].family == ENET_ADDRESS_IPV4,
                    "Dual-stack resolution did not retain the IPv4 fallback");
        else
            require(result->addresses.size() == 1, "IPv6-only resolution fabricated IPv4");
    }
}
void ipv6Rejoin() {
    Group g(2, 0, "[::1]");
    addressRejoin(g);
}
void hostFallback() {
    // The relay binds only IPv4, while localhost resolves to IPv6 first.
    Group g(2, 0, "localhost", {}, {}, true);
    g.ready();
    g.step(0);
    g.publish(0);
    std::optional<WorldState> received;
    until([&] {
        g.poll();
        received = g.peers[1]->takeState();
        return received.has_value();
    });
    require(received->bytes.size() == 6507, "IPv4 fallback lost fragmented world state");
    for (std::size_t i = 0; i < received->bytes.size(); ++i)
        require(received->bytes[i] == static_cast<unsigned char>(i),
                "IPv4 fallback corrupted world state");
}
void commands() {
    Group g(2);
    g.ready();
    g.step(0);
    require(!g.peers[1]->command(Command::saveExit) && !g.peers[0]->command(Command::leave) &&
                !g.peers[0]->command(Command::none),
            "Unauthorized command accepted");
    for (Command command : {Command::pause, Command::resume}) {
        require(g.peers[1]->command(command), "Guest command failed");
        // Poll until the command is consumed, rather than assuming one socket
        // poll is enough on every Windows runner.
        unsigned sequence = g.peers[0]->inputSequences()[0] + 1;
        Frame frame;
        until([&] {
            g.poll();
            frame = g.step(sequence++);
            return frame.commands[1] == command;
        });
        require(g.step(sequence).commands[1] == Command::none, "Guest command repeated");
    }
    require(g.peers[0]->command(Command::saveExit), "Host save command failed");
    auto sequence = g.peers[0]->inputSequences()[0] + 1;
    require(g.step(sequence).commands[0] == Command::saveExit, "Host save command missing");
    require(g.step(sequence + 1).commands[0] == Command::none, "Host save command repeated");
    require(g.peers[1]->command(Command::leave), "Guest departure failed");
    until([&] {
        g.peers[0]->poll();
        return g.peers[0]->connectedMask() == 1;
    });
    require(g.step(sequence + 2).connected == 1, "Departed guest stayed active");
}
void publicationLimits() {
    Group g(2);
    g.ready();
    g.step(0);
    require(!g.peers[0]->submit(0, {}) && !g.peers[0]->submit(2, {}),
            "Duplicate or skipped input sequence accepted");
    WorldState state;
    state.bytes = {42};
    require(!g.peers[0]->publish(0, state) && !g.peers[0]->publish(2, state) &&
                !g.peers[1]->publish(1, state),
            "Invalid publication owner or slot accepted");
    state.tick = 1;
    require(!g.peers[0]->publish(1, state), "Future world tick accepted");
    state.tick = 0;
    state.bytes.clear();
    require(!g.peers[0]->publish(1, state), "Empty world state accepted");
    state.bytes.resize(maxWorldSize + 1);
    require(!g.peers[0]->publish(1, state), "Oversized world state accepted");
    state.bytes = {42};
    require(g.peers[0]->publish(1, state), "Valid world state rejected after invalid attempts");
    std::optional<WorldState> received;
    until([&] {
        g.poll();
        received = g.peers[1]->takeState();
        return received.has_value();
    });
    require(received->bytes == state.bytes && received->tick == 0, "Valid publication damaged");
}
void communication() {
    Group g(3);
    g.ready();
    g.step(0);
    require(!g.peers[1]->sendCommunication(2, "spoof") &&
                !g.peers[1]->sendCommunication(0, std::string(maxCommunicationSize + 1, 'x')),
            "Invalid communication destination or size accepted");
    require(g.peers[1]->sendCommunication(0, "chat") && g.peers[1]->sendIntegration(0, "action"),
            "Independent messages rejected");
    std::optional<IntegrationMessage> message, action;
    until([&] {
        g.poll();
        if (!message)
            message = g.peers[0]->takeCommunication();
        if (!action)
            action = g.peers[0]->takeIntegration();
        return message && action;
    });
    require(message->sender == 1 && message->bytes == "chat" && action->bytes == "action",
            "Communication leaked into Mod action traffic or lost sender");
    require(g.peers[0]->sendCommunication(1, "private"), "Private result rejected");
    message.reset();
    until([&] {
        g.poll();
        message = g.peers[1]->takeCommunication();
        return message.has_value();
    });
    require(message->sender == 0 && message->bytes == "private" && !g.peers[2]->takeCommunication(),
            "Private result leaked to another player");
    require(g.peers[0]->sendCommunication(1, "before-floor"), "Pre-floor chat rejected");
    Stage stage;
    stage.epoch = 1;
    stage.level = 2;
    require(g.peers[0]->beginStage(stage), "Floor failed");
    require(g.peers[0]->sendCommunication(1, "during-floor"), "Loading dropped chat");
    std::vector<std::string> received;
    until([&] {
        g.poll();
        while (auto next = g.peers[1]->takeCommunication())
            received.push_back(next->bytes);
        return received.size() == 2 && g.peers[1]->worldEpoch() == 1;
    });
    require(received == std::vector<std::string>{"before-floor", "during-floor"},
            "World transition merged or cleared communication");
    for (unsigned i = 0; i < maxIntegrationQueue; ++i)
        require(g.peers[0]->sendCommunication(0, "local"), "Local communication filled early");
    require(!g.peers[0]->sendCommunication(0, "overflow"), "Unbounded local communication queue");
    require(g.peers[0]->sendIntegration(0, "still-available"), "Chat exhausted action queue");
    std::puts("PASS communication routing, bounded independent queues and floor survival");
}
void integrations() {
    Group g(3);
    require(g.peers[0]->runId().size() == 32 && g.peers[0]->runId() == g.peers[1]->runId() &&
                g.peers[0]->runId() == g.peers[2]->runId(),
            "Run identity differs between peers");
    g.ready();
    g.step(0);
    require(!g.peers[1]->sendIntegration(2, "forged-peer") && !g.peers[1]->sendIntegration(0, {}) &&
                !g.peers[1]->sendIntegration(0, std::string(maxIntegrationSize + 1, 'x')),
            "Invalid integration destination or limit accepted");
    for (unsigned i = 0; i < 8; ++i)
        require(g.peers[1]->sendIntegration(0, std::string("request-") + std::to_string(i)),
                "Action send failed");
    require(g.peers[2]->sendIntegration(0, "other-owner"), "Second owner action failed");
    unsigned received = 0;
    until([&] {
        g.poll();
        while (auto packet = g.peers[0]->takeIntegration()) {
            if (packet->sender == 1)
                require(packet->bytes == std::string("request-") + std::to_string(received++),
                        "Reliable requests were merged or reordered");
            else
                require(packet->sender == 2 && packet->bytes == "other-owner",
                        "Sender identity not transport-assigned");
        }
        return received == 8;
    });
    require(g.peers[0]->sendIntegration(1, "result"), "Host result failed");
    std::optional<IntegrationMessage> result;
    until([&] {
        g.poll();
        result = g.peers[1]->takeIntegration();
        return result.has_value();
    });
    require(result->sender == 0 && result->bytes == "result" && !g.peers[2]->takeIntegration(),
            "Result leaked to a different recipient");
    for (unsigned i = 0; i < maxIntegrationQueue; ++i)
        require(g.peers[0]->sendIntegration(0, "local"), "Local action queue filled prematurely");
    require(!g.peers[0]->sendIntegration(0, "overflow"), "Local action queue was unbounded");
    for (unsigned i = 0; i < maxIntegrationQueue; ++i)
        require(g.peers[0]->takeIntegration().has_value(), "Local action lost");
    Stage stage;
    stage.epoch = 3;
    stage.level = 2;
    require(g.peers[0]->beginStage(stage), "Epoch event failed");
    until([&] {
        g.poll();
        return g.peers[1]->worldEpoch() == 3 && g.peers[2]->worldEpoch() == 3;
    });
    require(g.peers[0]->worldEpoch() == 3, "Authority epoch not retained");
    const auto runId = g.peers[0]->runId();
    const auto identity = g.peers[2]->identity();
    g.peers[2]->close();
    until([&] {
        g.peers[0]->poll();
        return g.peers[0]->connectedMask() == 3;
    });
    g.peers[2] = std::make_unique<TestSession>();
    require(
        g.peers[2]->join("127.0.0.1", g.peers[0]->port(), "state-test", identity, {}, testAccess()),
        "Integration rejoin failed");
    until([&] {
        g.poll();
        return g.peers[2]->phase() == Phase::waiting;
    });
    Start checkpoint = g.peers[0]->settings();
    checkpoint.snapshot = {1, 2, 3};
    require(g.peers[0]->checkpoint(checkpoint, 1), "Integration checkpoint failed");
    until([&] {
        g.poll();
        return g.peers[2]->phase() == Phase::running;
    });
    require(g.peers[2]->runId() == runId && g.peers[2]->worldEpoch() == 3,
            "Rejoin lost run identity or world epoch");
}
void hostDisconnect() {
    Group g(2);
    g.ready();
    g.step(0);
    g.peers[0]->close();
    until([&] {
        g.peers[1]->poll();
        return g.peers[1]->phase() == Phase::failed;
    });
    require(g.peers[1]->transportLost(), "Lost host transport did not permit a retry");
    require(!g.peers[1]->error().empty() && !g.peers[1]->take(),
            "Host departure did not end guest simulation");
}
void wireCompression() {
    StateCompression codec(maxLobbyMessageSize);
    std::vector<std::uint8_t> largeRoster(maxLobbyMessageSize, 0);
    largeRoster.front() = static_cast<std::uint8_t>(Message::lobby);
    require(decodeWire(encodeWire(largeRoster, codec), codec) == largeRoster,
            "Full lobby did not pass through bounded control framing");
    largeRoster.front() = static_cast<std::uint8_t>(Message::input);
    rejects([&] { encodeWire(largeRoster, codec); }, "Oversized ordinary message accepted");
    auto disguised = codec.compress(largeRoster);
    disguised.insert(disguised.begin(), compressedMessageTag);
    rejects([&] { decodeWire(disguised, codec); },
            "Oversized compressed ordinary message accepted");
    for (const auto type : {Message::hello, Message::lobby, Message::start, Message::communication,
                            Message::integration, Message::lifecycle}) {
        Writer message(type);
        message.string(std::string(900, 'x'));
        auto wire = encodeWire(message.bytes, codec);
        require(wire.front() == compressedMessageTag && wire.size() < message.bytes.size() / 4,
                "Variable message bypassed shared compression policy");
        require(decodeWire(wire, codec) == message.bytes, "Message compression changed bytes");
        wire.back() ^= 1;
        rejects([&] { decodeWire(wire, codec); }, "Corrupt compressed message accepted");
    }
    const auto input = inputMessage({7, {}, {}}).bytes;
    require(encodeWire(input, codec) == input, "Small input gained a compression envelope");
    std::vector<std::uint8_t> randomBytes(3000);
    std::mt19937 random(91);
    for (auto& byte : randomBytes)
        byte = static_cast<std::uint8_t>(random());
    randomBytes[0] = static_cast<std::uint8_t>(Message::communication);
    require(encodeWire(randomBytes, codec) == randomBytes,
            "Incompressible message grew on the wire");
    randomBytes.assign(3000, 0);
    randomBytes[0] = static_cast<std::uint8_t>(Message::snapshot);
    require(encodeWire(randomBytes, codec) == randomBytes, "Bulk chunks were compressed twice");
    rejects([&] { decodeWire({&compressedMessageTag, 1}, codec); },
            "Empty compressed envelope accepted");
}
void asyncNetwork() {
    Group g(2);
    g.ready();
    g.step(0);
    WorldState state;
    state.tick = 0;
    state.connected = 3;
    state.bytes.resize(maxWorldSize);
    std::mt19937 random(93);
    for (auto& byte : state.bytes)
        byte = static_cast<std::uint8_t>(random());
    require(g.peers[0]->publish(1, state), "Async world rejected");
    g.peers[0]->poll();
    // No more host polling: compression and every chunk must finish without
    // waiting for the next game frame, even for an incompressible maximum view.
    std::optional<WorldState> received;
    until([&] {
        g.peers[1]->poll();
        require(g.peers[1]->phase() != Phase::failed, g.peers[1]->error().c_str());
        received = g.peers[1]->takeState();
        return received.has_value();
    });
    require(received->bytes == state.bytes, "Background world transfer changed bytes");
    require(g.peers[1]->sendCommunication(0, "without another guest frame"), "Async chat rejected");
    std::optional<IntegrationMessage> chat;
    until([&] {
        g.peers[0]->poll();
        chat = g.peers[0]->takeCommunication();
        return chat.has_value();
    });
    require(chat->bytes == "without another guest frame", "Chat required another producer poll");
    // Guest main thread stays idle; the network thread must answer heartbeats.
    until([&] {
        g.peers[0]->poll();
        return g.peers[0]->latency()[1] >= 0;
    });
    require(g.peers[0]->connectedMask() == 3, "Idle guest main thread stopped the connection");
}
void bulkWorker() {
    const auto main = GetCurrentThreadId();
    WakeEvent started, release;
    BulkWorker worker;
    struct Unblock {
        WakeEvent& event;
        ~Unblock() {
            event.signal();
        }
    } unblock{release};
    auto blocked = worker.submit([&](StateCompression&) {
        started.signal();
        WaitForSingleObject(release.handle(), INFINITE);
        return GetCurrentThreadId();
    });
    require(WaitForSingleObject(started.handle(), 2000) == WAIT_OBJECT_0,
            "Bulk worker did not start");
    std::atomic<unsigned> cancelledCalls{0};
    auto cancelled = worker.submit([&](StateCompression&) { return ++cancelledCalls; });
    cancelled.reset();
    // A blocked bulk job must not hold a session lock or the socket owner.
    asyncNetwork();
    release.signal();
    until([&] { return blocked->ready(); });
    require(blocked->take() != main, "Bulk processing ran on the game thread");
    auto checkpoint = std::vector<std::uint8_t>(maxSnapshotSize, 0x47);
    auto packed = worker.submit(
        [bytes = checkpoint](StateCompression& codec) { return codec.compress(bytes); });
    until([&] { return packed->ready(); });
    auto wire = packed->take();
    require(wire.size() < checkpoint.size() / 100, "Archive bypassed compression");
    auto restored = restoreCheckpoint(worker, wire, snapshotHash(wire));
    until([&] { return restored->ready(); });
    require(restored->take() == checkpoint && cancelledCalls == 0,
            "Archive restore or cancelled task ownership failed");
    auto corrupt = restoreCheckpoint(worker, wire, snapshotHash(wire) ^ 1);
    until([&] { return corrupt->ready(); });
    rejects([&] { corrupt->take(); }, "Corrupted checkpoint accepted");
}
void reliableReceive() {
    ReliableReceiver receiver;
    StartEnvelope start;
    start.size = maxSnapshotSize;
    std::vector<std::uint8_t> bytes(start.size);
    std::mt19937 random(99);
    for (auto& byte : bytes)
        byte = static_cast<std::uint8_t>(random());
    const auto snapshotChunk = [&](std::size_t offset) {
        Writer w(Message::snapshot);
        w.u32(offset);
        w.blob(bulkChunk(bytes, offset));
        return w;
    };
    for (unsigned run = 0; run < 2; ++run) {
        receiver.begin(start);
        std::optional<ReceivedBulk> received;
        for (std::size_t offset = 0; offset < bytes.size(); offset += bulkChunkSize) {
            auto message = snapshotChunk(offset);
            Reader r(std::span(message.bytes).subspan(1));
            received = receiver.snapshot(r);
            require(received.has_value() == (offset + bulkChunkSize >= bytes.size()),
                    "Incomplete checkpoint escaped assembly");
        }
        require(received->checkpoint == bytes, "Maximum checkpoint changed during assembly");
        Stage stage{1, 1, 0, 12, false, {}, {}};
        stage.rewind.assign(bytes.begin(), bytes.begin() + 12007);
        for (std::size_t offset = 0; offset < stage.rewind.size(); offset += bulkChunkSize) {
            auto message = stageMessage(stage, offset);
            Reader r(std::span(message.bytes).subspan(1));
            received = receiver.floor(r);
        }
        require(received && received->stage == stage,
                "Repeated rewind assembly lost owned chunk bytes");
    }
    receiver.begin(start);
    auto first = snapshotChunk(0), next = snapshotChunk(bulkChunkSize);
    Reader firstReader(std::span(first.bytes).subspan(1));
    receiver.snapshot(firstReader);
    receiver.reset();
    Reader nextReader(std::span(next.bytes).subspan(1));
    rejects([&] { receiver.snapshot(nextReader); }, "Cancelled checkpoint accepted old chunks");
    receiver.begin(start);
    Reader gapReader(std::span(next.bytes).subspan(1));
    rejects([&] { receiver.snapshot(gapReader); }, "Out-of-order checkpoint chunk accepted");
    for (bool changeAnimation : {false, true}) {
        receiver.begin(start);
        Stage stage{1, 1, 0, 12, false, {}, {}};
        stage.rewind.resize(6001, 1);
        auto chunk = stageMessage(stage);
        Reader stageFirst(std::span(chunk.bytes).subspan(1));
        receiver.floor(stageFirst);
        if (changeAnimation)
            stage.departureAnimations = {"UseItem", "LightTravel"};
        else
            ++stage.sourceRoom;
        chunk = stageMessage(stage, bulkChunkSize);
        Reader changed(std::span(chunk.bytes).subspan(1));
        rejects([&] { receiver.floor(changed); }, "Mixed rewind metadata accepted");
    }
}
void smallEmission() {
    using namespace std::chrono_literals;
    // Only one MTU remains when the next view starts. Up to four datagrams
    // should cover a lost shard in a pair or triple, or four intact shards.
    constexpr auto pair = 2 * WorldShards::shardSize;
    constexpr auto triple = 3 * WorldShards::shardSize;
    constexpr auto four = 4 * WorldShards::shardSize;
    for (const std::size_t size : {pair, pair + 1, triple, triple + 1, four, four + 1}) {
        WorldTransfer sender;
        const auto now = WorldTransfer::Clock::now();
        require(sender.permitDatagram(datagram::mtu, false, now), "Failed to spend initial credit");
        std::vector<std::uint8_t> data(size, 42);
        WorldShards receiver;
        std::optional<std::vector<std::uint8_t>> restored;
        const auto burst = WorldShards::initialBurst(size);
        std::size_t sent = 0;
        bool waiting = false;
        WorldShards::send(
            1, data,
            [&](auto packet) {
                if (waiting)
                    return;
                if (!sender.permitDatagram(datagram::mtu, sent < burst, now)) {
                    waiting = true;
                    return;
                }
                ++sent;
                if (size > triple || sent != 1)
                    restored = receiver.receive(packet);
            },
            WorldShards::parityShards);
        require(waiting, "A trailing repair bypassed the data charge");
        if (size <= four) {
            require(restored && *restored == data, "A decodable group waited for another tick");
            require(sent == (size <= pair ? 3u : 4u) && !sender.canCapture(0, false, now),
                    "Unbounded small-view burst");
            if (size > pair)
                require(!sender.canCapture(0, false, now + 10ms),
                        "The fourth packet escaped the byte budget");
        } else
            require(sent == 1 && !restored, "Large views escaped the per-packet budget");
        require(sender.canCapture(0, false, now + 20ms), "Repaid data still blocked capture");
        sender.resetSender();
        require(sender.canCapture(0, false, now), "A generation fence retained data debt");
    }
}
void worldLossProbe() {
    using namespace std::chrono_literals;
    StateCompression codec;
    WorldTransfer sender;
    sender.epoch(1);
    sender.observeLatency(119);
    const auto start = WorldTransfer::Clock::now();
    auto offer = [&](unsigned tick, auto when, std::size_t bytes) {
        WorldState view;
        view.tick = view.revision = tick;
        view.queuedAt = when - 12ms;
        view.epoch = 1;
        view.bytes = {1, 2, 3};
        sender.publish(std::move(view));
        require(sender.next(codec, 70, when).has_value(), "No view on an open path");
        sender.accountWire(tick, bytes);
        sender.transmitted(tick, when);
    };
    // With a saturated downstream queue, even valid decode receipts
    // can arrive after their 500 ms cache entry has been discarded.
    // Steady input on the reverse path must not sustain the old send rate.
    offer(1, start, 800);
    require(sender.delivered(1, 800, 70, start + 70ms) && sender.acknowledge(1, 1, start + 75ms),
            "Missing pre-queue baseline");
    {
        // The return path goes silent while the room still fits in a few
        // hundred bytes. At +430ms a motion packet would already be eligible.
        const auto initial = sender;
        constexpr auto tiny = 210u;
        offer(2, start + 100ms, tiny);
        require(sender.delivered(2, 800 + tiny, 170, start + 185ms) &&
                    sender.acknowledge(1, 2, start + 189ms),
                "Missing small-view anchor");
        sender.observeInput(start + 194ms);
        offer(3, start + 200ms, tiny);
        offer(4, start + 267ms, tiny);
        offer(5, start + 332ms, tiny);
        offer(6, start + 398ms, tiny);
        const auto quiet = sender;
        require(sender.motionDue(tiny, start + 430ms) &&
                    sender.canCapture(70, false, start + 430ms),
                "Return silence displaced a cheap world with a motion-only sample");
        auto congested = quiet;
        congested.observeInput(start + 322ms);
        require(!congested.canCapture(70, false, start + 430ms),
                "Small world bypassed throttling on a live return path");
        auto applying = quiet;
        require(applying.delivered(6, 800 + 5 * tiny, 400, start + 425ms) &&
                    !applying.canCapture(70, false, start + 430ms),
                "Slow application was mistaken for a bidirectional outage");
        offer(7, start + 430ms, tiny);
        offer(8, start + 480ms, tiny);
        require(!sender.canCapture(70, false, start + 542ms) && sender.acknowledgedRevision() == 2,
                "A tiny world renewed its own anchor in silence");
        sender = quiet;
        // Above one tick's credit, but affordable after two. Continue
        // paying for the largest outstanding view after a smaller sample.
        offer(7, start + 430ms, 860);
        require(!sender.canCapture(70, false, start + 465ms) &&
                    sender.canCapture(70, false, start + 496ms),
                "A medium view ignored the minimum-rate budget during return silence");
        offer(8, start + 496ms, tiny);
        require(!sender.canCapture(70, false, start + 529ms),
                "One tiny successor hid the cost of an outstanding view");
        sender = quiet;
        offer(7, start + 430ms, datagram::mtu);
        require(!sender.canCapture(70, false, start + 465ms),
                "A growth in demand did not restore the receipt throttle");
        sender = initial;
        sender.observeInput(start + 78ms);
        offer(2, start + 90ms, tiny);
        offer(3, start + 179ms, tiny);
        offer(4, start + 268ms, tiny);
        require(!sender.canCapture(70, false, start + 300ms),
                "A large baseline enabled a speculative tiny-view stream");
        sender = initial;
    }
    {
        const auto initial = sender;
        std::uint64_t delivered = 800;
        constexpr auto cost = 220u;
        auto skip = [&](unsigned tick, auto at, bool receivedBoth) {
            offer(tick, at, cost);
            offer(tick + 1, at + 33ms, cost);
            sender.observeInput(at + 100ms);
            delivered += receivedBoth ? 2 * cost : cost;
            require(sender.delivered(tick + 1, delivered, tick * 60, at + 103ms) &&
                        sender.acknowledge(1, tick + 1, at + 110ms),
                    "Tiny view did not reach the baseline");
            return sender.protectSingle(cost, at + 120ms);
        };
        require(!skip(2, start + 90ms, true) && !skip(4, start + 210ms, true) &&
                    !skip(6, start + 330ms, false),
                "Missing return ACKs or isolated loss caused repetition");
        require(skip(8, start + 450ms, false) &&
                    !sender.protectSingle(datagram::mtu / 2, start + 570ms) &&
                    !sender.protectSingle(cost, start + 700ms),
                "Tiny view repair ignored the pacing floor or inactive input");
        auto reset = sender;
        reset.resetSender();
        reset.observeInput(start + 580ms);
        require(!reset.protectSingle(cost, start + 580ms), "Repair survived a generation fence");
        require(!skip(10, start + 2600ms, true), "Tiny view protection never expired");
        sender = initial;
    }
    {
        auto lane = sender;
        require(!lane.motionDue(200, start + 80ms), "Motion without a live input path");
        lane.observeInput(start + 80ms);
        require(lane.motionDue(200, start + 300ms),
                "A recent single-packet baseline could not bridge a return-path gap");
        lane.accountMotion(200, start + 300ms);
        require(!lane.motionDue(200, start + 310ms) && lane.motionDue(200, start + 335ms),
                "Motion bypassed the sample interval or waited for a world ACK");
        lane.observeInput(start + 400ms);
        require(!lane.motionDue(200, start + 430ms) && lane.acknowledgedRevision() == 1,
                "Input extended a stale motion anchor");
    }
    sender.observeLatency(550);
    const auto prior = sender.bytesPerSecond();
    for (unsigned i = 1; i <= 16; ++i) {
        const auto when = start + 120ms * i;
        sender.observeInput(when - 5ms);
        if (sender.canCapture(70, false, when))
            offer(i + 1, when, 5200);
        if (i <= 5)
            require(sender.bytesPerSecond() == prior, "A short receipt gap reduced capacity");
        if (i == 6)
            require(!sender.delivered(2, 6000, 660, when + 5ms) &&
                        sender.acknowledgedRevision() == 1,
                    "An expired receipt changed the compression baseline");
    }
    require(sender.bytesPerSecond() < prior / 2,
            "Expiring congested views kept refilling the path at the initial rate");
    sender.resetSender();
    sender.epoch(1);
    sender.observeLatency(119);
    // A large first delta following an input gap just misses the old two-MTU
    // cut. It fits a single congestion interval on this healthy path. Its
    // predecessor keeps the flight window full until the next receipt.
    offer(1, start, 800);
    require(sender.delivered(1, 800, 70, start + 70ms) && sender.acknowledge(1, 1, start + 75ms),
            "Missing healthy capture baseline");
    sender.observeInput(start + 90ms);
    offer(2, start + 135ms, 30000);
    sender.observeInput(start + 255ms);
    offer(3, start + 260ms, 4010);
    sender.transmitted(3, start + 260ms, 940);
    sender.observeInput(start + 280ms);
    require(!sender.canCapture(70, false, start + 285ms) &&
                sender.canCapture(70, false, start + 298ms),
            "A sustainable three-MTU delta stalled recovery or skipped the initial grace");
    auto oversized = sender;
    oversized.accountWire(3, 4600);
    require(!oversized.canCapture(70, false, start + 298ms),
            "Recovery budget exceeded the three-MTU ceiling");
    offer(4, start + 298ms, 1200);
    sender.observeInput(start + 335ms);
    require(!sender.canCapture(70, false, start + 340ms) && sender.acknowledgedRevision() == 1,
            "A third publication overtook an unconfirmed recovery");
    sender.resetSender();
    sender.epoch(1);
    // Both paths go from 70 to 119 ms round trips. Only downstream
    // queuing delays decode on the receiver's clock.
    const auto exercisePath = [&](bool downstream) {
        for (unsigned sample = 0; sample <= 12; ++sample) {
            const auto sent = sample * 150ms;
            const auto extra = sample ? 49ms : 0ms;
            const auto decoded = sent + (downstream ? extra : 0ms);
            const auto arrival = start + sent + 70ms + extra;
            const auto tick = 703 + sample;
            offer(tick, start + sent, 2500);
            require(sender.delivered(tick, (sample + 1) * 2500, decoded.count(), arrival) &&
                        sender.acknowledge(1, tick, arrival),
                    "Missing applied view");
        }
    };
    const auto clearPath = sender;
    exercisePath(false);
    require(sender.bytesPerSecond() == WorldPacing::initialRate && !sender.compactVisuals(),
            "Return-path delay reduced downstream quality");
    sender = clearPath;
    exercisePath(true);
    require(sender.bytesPerSecond() == WorldPacing::minimumRate, "Link did not reach its floor");
    require(sender.compactVisuals(), "Oversubscribed recipient retained full visual precision");
    auto cleared = sender;
    cleared.resetSender();
    require(!cleared.compactVisuals(), "A new peer inherited visual pressure");
    // A final ACK retired the pre-gap view. The first ordinary publication
    // during the silence filled the window, without ever being marked a probe.
    auto previous = sender;
    const auto since = start + 2s;
    sender.observeInput(since);
    offer(716, since + 125ms, 2903);
    auto noGap = sender;
    noGap.observeInput(since + 130ms);
    noGap.observeInput(since + 190ms);
    sender.observeInput(since + 150ms);
    require(!sender.canCapture(70, false, since + 155ms) &&
                !noGap.canCapture(70, false, since + 190ms),
            "Normal input or an unfinished grace period opened a recovery slot");
    require(sender.canCapture(70, false, since + 190ms),
            "An ordinary publication lost during input silence stalled resumption");
    auto gap = sender;
    offer(717, since + 190ms, 910);
    require(!sender.canCapture(70, false, since + 230ms),
            "Silence was treated as a continuing recovery");
    sender.observeInput(since + 210ms);
    require(!sender.canCapture(70, false, since + 211ms) &&
                sender.canCapture(70, false, since + 223ms),
            "The second small view did not resume at normal cadence");
    auto paced = sender;
    paced.permitDatagram(3600, true, since + 220ms);
    require(!paced.canCapture(70, false, since + 240ms), "Recovery ignored byte debt");
    auto reliable = sender;
    reliable.accountWire(717, 910, WorldTransfer::Emission::reliable);
    require(!reliable.canCapture(70, false, since + 240ms),
            "Recovery overtook a reliable transfer");
    offer(718, since + 223ms, 910);
    sender.observeInput(since + 248ms);
    require(!sender.canCapture(70, false, since + 265ms) && sender.acknowledgedRevision() == 715,
            "Follow-up kept probing or acknowledged an unapplied view");
    sender = gap;
    offer(717, since + 190ms, 2903);
    sender.observeInput(since + 240ms);
    require(!sender.canCapture(70, false, since + 240ms) && sender.acknowledgedRevision() == 715,
            "One input gap opened two slots or advanced the application baseline");
    sender.transmitted(717, since + 200ms, 500);
    require(!sender.canCapture(70, false, since + 240ms),
            "Large payload treated as a small view plus parity");
    sender.transmitted(717, since + 205ms, 503);
    require(sender.canCapture(70, false, since + 240ms) &&
                !sender.canCapture(70, false, since + 305ms),
            "One trailing repair suppressed or extended the follow-up");
    sender = previous;
    const auto sent = start + 2s;
    // The first incomplete report crosses a second normal send. No probe
    // may overlap that second view during the reorder grace period.
    offer(716, sent, 1800);
    offer(718, sent + 66ms, 2200);
    sender.observeInput(sent + 130ms);
    require(!sender.canCapture(70, false, sent + 168ms) && sender.incomplete(716) &&
                !sender.incomplete(716) && !sender.canCapture(70, false, sent + 150ms) &&
                sender.canCapture(70, false, sent + 168ms) &&
                !sender.canCapture(200, false, sent + 168ms),
            "A crossed report was lost, repeated or released the latest view too soon");
    // The reliable ping can be retransmitted while the last two decode
    // receipts still show independent 119 ms trips. A crossed report can
    // release one probe after that slower delivery, never a second probe.
    {
        auto lane = sender;
        lane.observeLatency(286);
        lane.observeInput(sent + 176ms);
        require(!lane.canCapture(237, false, sent + 184ms) &&
                    lane.canCapture(237, false, sent + 200ms),
                "A retransmitted ping delayed loss recovery past both confirmed decode trips");
    }
    {
        // The producer checks at 30 Hz. A tick 6 ms before the deadline
        // must not cost another 33 ms or let the sender bypass the deadline.
        auto preparing = sender;
        require(!preparing.canCapture(70, false, sent + 155ms) &&
                    preparing.canCapture(70, false, sent + 160ms),
                "A crossed loss report missed its capture window");
        WorldState copy;
        copy.epoch = 1;
        copy.tick = copy.revision = 721;
        copy.bytes = {1, 2, 3};
        preparing.publish(std::move(copy));
        require(!preparing.next(codec, 70, sent + 165ms) &&
                    preparing.next(codec, 70, sent + 166ms).has_value(),
                "An early capture changed the probe's transmission deadline");
    }
    offer(721, sent + 168ms, 2100);
    require(!sender.incomplete(718) && sender.acknowledgedRevision() == 715,
            "An old report opened a chained probe or committed a view");
    sender = previous;
    // Two of three data shards are erased. There is no decode receipt,
    // but input and two preceding independent path samples are fresh.
    offer(719, sent, 3506);
    sender.transmitted(719, sent, 877);
    sender.observeInput(sent + 80ms);
    require(!sender.canCapture(70, false, sent + 110ms) &&
                sender.canCapture(70, false, sent + 121ms) &&
                !sender.canCapture(210, false, sent + 121ms),
            "A lost group ignored recent delivery timing or minimum RTT");
    offer(722, sent + 121ms, 3506);
    sender.observeInput(sent + 225ms);
    require(!sender.canCapture(70, false, sent + 243ms),
            "An outstanding loss probe admitted another probe");
    {
        auto reported = sender;
        require(!reported.incomplete(719) && !reported.incomplete(723) &&
                    reported.incomplete(722) && !reported.incomplete(722),
                "Only the newest unconfirmed view should admit a single gap report");
        require(!reported.canCapture(70, false, sent + 220ms) &&
                    reported.canCapture(70, false, sent + 243ms),
                "A failed probe ignored the congestion interval or waited for full expiry");
        WorldState fresh;
        fresh.tick = 726;
        fresh.epoch = 1;
        fresh.bytes = {1, 2, 3};
        reported.publish(std::move(fresh));
        require(reported.next(codec, 70, sent + 243ms).has_value() &&
                    reported.acknowledgedRevision() == 715 && reported.inFlightStates() == 3 &&
                    !reported.incomplete(722),
                "A loss report substituted for an ACK, evicted a view or admitted another probe");
        require(reported.acknowledge(1, 722, sent + 251ms),
                "A late applied receipt was discarded after gap feedback");
        auto decoded = sender;
        require(decoded.delivered(722, 9000, 600, sent + 243ms) && !decoded.incomplete(722),
                "A decoded view accepted a late loss report");
    }
    sender = previous;
    // Both data shards were lost. The parity shard alone cannot yield a receipt.
    offer(719, sent - 20ms, 2903);
    sender.transmitted(719, sent, 970);
    require(!sender.acknowledge(1, 715) && !sender.canCapture(70, false, sent + 140ms),
            "Repeated receipt or early shard allowed a premature probe");
    require(!sender.canCapture(210, false, sent + 165ms), "Probe ignored the path latency");
    require(sender.canCapture(70, false, sent + 165ms), "Single lost view stalled the path");
    auto delayed = sender;
    delayed.observeLatency(680);
    require(!delayed.canCapture(70, false, sent + 175ms), "Silence bypassed measured latency");
    delayed.observeInput(sent + 180ms);
    require(!delayed.canCapture(210, false, sent + 180ms),
            "Fresh input bypassed the measured minimum latency");
    require(delayed.canCapture(70, false, sent + 180ms),
            "Stale smoothed RTT blocked recovery on a live path");
    require(!delayed.canCapture(553, false, sent + 250ms) &&
                delayed.canCapture(553, false, sent + 275ms),
            "Retries in the minimum reliable ping stalled an active path or skipped RTT grace");
    auto silent = sender;
    silent.observeLatency(680);
    require(!silent.canCapture(553, false, sent + 275ms),
            "Two old decode receipts opened a probe without current input");
    offer(725, sent + 165ms, 960);
    require(sender.inFlightStates() == 2 && sender.acknowledgedRevision() == 715,
            "Probe displaced the old receipt or the application baseline");
    sender.transmitted(725, sent + 204ms, 310);
    require(!sender.canCapture(70, false, sent + 267ms), "Another probe bypassed the path budget");
    // A lost probe can straddle the resumption of client input. An applied
    // receipt for the older view then leaves only this probe in flight.
    auto split = sender;
    split.accountWire(725, 5400);
    // The older view expires after 272 ms, but the newer probe still
    // occupies the path. Requesting a capture now would park it in pending
    // until the probe expires, even though fresh views are available then.
    const auto blockedAt = sent + 318ms;
    auto blocked = split;
    WorldState premature;
    premature.tick = 733;
    premature.epoch = 1;
    premature.bytes = {4, 5, 6};
    blocked.publish(std::move(premature));
    require(!blocked.next(codec, 70, blockedAt), "A second probe bypassed the byte limit");
    require(!split.canCapture(70, false, blockedAt),
            "Expired head requested a capture behind a full probe");
    require(split.inFlightStates() == 2 && sender.canCapture(70, false, blockedAt),
            "Capture retired a late ACK or ignored space behind an expired head");
    require(split.canCapture(70, false, sent + 476ms),
            "Expiry of the final probe did not reopen capture");
    split.observeInput(sent - 30ms);
    require(split.acknowledge(1, 719), "Late application receipt not accepted");
    auto quiet = split;
    split.observeInput(sent + 214ms);
    for (auto* route : {&split, &quiet})
        route->transmitted(725, sent + 257ms, 910);
    require(!split.canCapture(70, false, sent + 285ms),
            "Input recovery bypassed the last shard's grace period");
    require(!quiet.canCapture(70, false, sent + 318ms) && split.canCapture(70, false, sent + 318ms),
            "A probe finishing across an input blackout waited for full expiry");
    WorldState replacement;
    replacement.tick = replacement.revision = 733;
    replacement.epoch = 1;
    replacement.bytes = {4, 5, 6};
    split.publish(std::move(replacement));
    require(split.next(codec, 70, sent + 318ms).has_value(), "Recovered probe could not send");
    split.accountWire(733, 2500);
    split.transmitted(733, sent + 318ms);
    split.observeInput(sent + 360ms);
    require(!split.canCapture(70, false, sent + 368ms) && split.acknowledgedRevision() == 719,
            "One input restoration released repeated probes or replaced the baseline");
    require(sender.queueMs == 12 && sender.delivered(725, 33460, 2200, sent + 270ms) == 105 &&
                !sender.delivered(725, 33460, 2200, sent + 271ms),
            "Bad queue or receipt sample");
    require(sender.canCapture(70, false, sent + 270ms) && sender.acknowledgedRevision() == 715,
            "Transport receipt changed the baseline or failed to release the path");
    require(sender.acknowledge(1, 719) && sender.acknowledge(1, 725),
            "Late application receipts were lost after a probe");
    offer(730, sent + 300ms, 2903);
    sender.accountWire(730, 2903, WorldTransfer::Emission::reliable);
    sender.observeInput(sent + 300ms);
    sender.observeInput(sent + 490ms);
    require(!sender.canCapture(70, false, sent + 490ms), "Probe bypassed a reliable transfer");
    sender.delivered(730, 36363, 2420, sent + 495ms);
    // No application ACK for 730 yet. It occupies cache but no path bytes.
    offer(736, sent + 500ms, 2903);
    require(sender.canCapture(70, false, sent + 670ms),
            "A decoded view suppressed the next single-loss probe");
    offer(741, sent + 670ms, 960);
    require(sender.inFlightStates() == 3 && sender.acknowledgedRevision() == 725,
            "Probe retired an unapplied reliable transfer");
    sender.delivered(741, 40226, 2700, sent + 780ms);
    require(sender.acknowledge(1, 741), "Missing baseline for burst loss");
    sender.observeInput(sent + 840ms);
    offer(747, sent + 840ms, 1550);
    offer(748, sent + 880ms, 1550);
    require(!sender.canCapture(70, false, sent + 1020ms) &&
                sender.canCapture(70, false, sent + 1045ms),
            "Burst loss probe ignored newest view");
    offer(753, sent + 1045ms, 960);
    require(!sender.canCapture(70, false, sent + 1090ms) && sender.acknowledgedRevision() == 741,
            "A second probe bypassed receipt accounting");
    sender.observeInput(sent + 1090ms);
    require(sender.canCapture(70, false, sent + 1090ms),
            "Restored input stream did not wake the lost probe");
    offer(754, sent + 1090ms, 2903);
    sender.observeInput(sent + 1105ms);
    require(!sender.canCapture(70, false, sent + 1105ms) && sender.acknowledgedRevision() == 741,
            "A resumed input became a repeating probe or an application ACK");
    sender.resetSender();
    require(sender.inFlightStates() == 0 && !sender.hasBaseline(),
            "Stale resumed state after reset");
}
void worldRecoveryWindow() {
    using namespace std::chrono_literals;
    StateCompression codec;
    WorldTransfer sender;
    const auto start = WorldTransfer::Clock::now();
    auto offer = [&](unsigned tick, auto now) {
        WorldState view;
        view.tick = tick;
        view.epoch = 1;
        view.bytes.assign(256, 0);
        view.bytes.back() = static_cast<std::uint8_t>(tick);
        sender.publish(std::move(view));
        require(sender.next(codec, 60, now).has_value(), "Could not send recovery sample");
    };
    sender.epoch(1);
    offer(1, start);
    sender.accountWire(1, 100);
    sender.transmitted(1);
    require(sender.acknowledge(1, 1), "Application baseline missing");
    sender.delivered(1, 100, 1000);
    offer(2, start + 1ms);
    sender.accountWire(2, WorldTransfer::maxInFlightBytes);
    sender.transmitted(2, start + 90ms);
    require(!sender.canCapture(60, false, start + 200ms),
            "Slow shards were timed out from the start of emission");
    require(!sender.canCapture(180, false, start + 260ms),
            "High latency connection used a short loss deadline");
    require(sender.canCapture(60, false, start + 260ms),
            "Lost realtime state blocked a fresh capture for half a second");
    offer(9, start + 260ms);
    require(sender.trace.tick == 9 && sender.inFlightStates() == 1 && !sender.acknowledge(1, 2) &&
                sender.acknowledge(1, 9),
            "Expired receipt displaced a new state");
    offer(10, start + 300ms);
    sender.accountWire(10, 100);
    sender.transmitted(10, start);
    sender.delivered(10, 200, 1200);
    offer(11, start + 480ms);
    require(!sender.canCapture(60, false, start + 520ms) &&
                sender.canCapture(60, false, start + 580ms),
            "Capture ignored congestion while waiting for an application receipt");
    require(sender.acknowledge(1, 10) && sender.acknowledge(1, 11),
            "Network delivery bypassed the application baseline");
    offer(12, start + 600ms);
    sender.accountWire(12, WorldTransfer::maxInFlightBytes, WorldTransfer::Emission::reliable);
    require(!sender.canCapture(60, false, start + 900ms) &&
                sender.canCapture(60, false, start + 1100ms),
            "Early recovery expired an ordered transfer");
    sender.resetSender();
    require(sender.canCapture(60), "Recovery debt crossed a floor boundary");

    // One oversized realtime view occupies the whole flight window. A gap in
    // transport receipts while it drains does not make its successor a burst.
    constexpr auto large = WorldTransfer::maxInFlightBytes + datagram::mtu;
    sender.epoch(1);
    const auto confirm = [&](unsigned tick, auto when, std::size_t size, std::uint64_t total,
                             bool recovery = false) {
        offer(tick, when);
        if (recovery)
            sender.retainRecovery();
        sender.accountWire(tick, size,
                           recovery ? WorldTransfer::Emission::reliable
                                    : WorldTransfer::Emission::realTime);
        sender.transmitted(tick, when);
        const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(when - start);
        require(sender.delivered(tick, total, elapsed.count(), when + 60ms) &&
                    sender.acknowledge(1, tick, when + 60ms),
                "Missing delivery evidence for the next realtime view");
    };
    confirm(1, start, 3000, 3000);
    const auto initial = sender;
    confirm(2, start + 150ms, 3000, 6000);
    const auto quiet = sender;
    confirm(3, start + 450ms, large, 6000 + large);
    const auto prior = sender;
    const auto rate = sender.bytesPerSecond();
    offer(4, start + 550ms);
    sender.accountWire(4, large + datagram::mtu);
    require(sender.bytesPerSecond() == rate,
            "A steady oversized view was throttled as a new post-outage demand spike");
    sender = prior;
    offer(4, start + 550ms);
    sender.accountWire(4, 2 * large);
    require(sender.bytesPerSecond() < rate, "Large baseline hid a real jump in demand");
    sender = prior;
    offer(4, start + 1s);
    sender.accountWire(4, large);
    require(sender.bytesPerSecond() < rate, "Stale baseline hid a new burst after a pause");
    sender = quiet;
    confirm(3, start + 450ms, large, 6000 + large, true);
    offer(4, start + 800ms);
    sender.accountWire(4, large);
    require(sender.bytesPerSecond() < rate, "Reliable recovery counted as sustained realtime load");

    // Lose a transport receipt. The application may still be acknowledging
    // newer ticks, or it may just be repeating the last one before a blackout.
    const auto afterGap = [&](unsigned ackTick, auto delay) {
        sender = quiet;
        offer(3, start + 300ms);
        sender.accountWire(3, 3000);
        sender.transmitted(3, start + 300ms);
        require(sender.acknowledge(1, ackTick, start + delay) == (ackTick == 3),
                "Unexpected application receipt acceptance");
        confirm(4, start + 450ms, 3000, 12000);
        offer(5, start + 550ms);
        sender.accountWire(5, 3000);
        return sender.bytesPerSecond();
    };
    require(afterGap(3, 360ms) == rate, "Advancing application ACKs looked like a blackout");
    require(afterGap(2, 360ms) < rate, "A repeated application ACK hid a blackout");
    require(afterGap(3, 480ms) < rate, "An ACK arriving after a blackout erased the gap");

    // The last decode receipt was at 210 ms. View 3 was already in flight
    // then. Its first application ACK may be lost and a repeat can arrive
    // just before the interruption deadline, followed by fresh feedback.
    const auto delayedAck = [&](auto lastData) {
        sender = initial;
        offer(2, start + 150ms);
        sender.accountWire(2, 3000);
        sender.transmitted(2, start + 150ms);
        offer(3, start + 180ms);
        sender.accountWire(3, 3000);
        sender.transmitted(3, start + 180ms);
        require(sender.delivered(2, 6000, 150, start + 210ms) &&
                    sender.acknowledge(1, 2, start + 210ms),
                "Missing decode before the interruption");
        if (lastData > 180ms)
            sender.transmitted(3, start + lastData);
        sender.transmitted(3, start + 400ms, 600);
        require(sender.acknowledge(1, 3, start + 443ms),
                "A delayed application receipt lost its compression baseline");
        confirm(4, start + 450ms, 3000, 12000);
        require(sender.trace.delta && sender.trace.base == 3,
                "A delayed application receipt could not seed the next delta");
        offer(5, start + 550ms);
        sender.accountWire(5, 3000);
        return sender.bytesPerSecond();
    };
    require(delayedAck(180ms) < rate, "A late ACK for an old view hid the delivery gap");
    require(delayedAck(375ms) == rate, "A slow emission looked like a stale application ACK");

    // A resumed view was decoded just before the game thread applies it.
    // Wait one publication for that ACK, without allowing repeated network
    // receipts to postpone recovery when the game really cannot use the base.
    sender.resetSender();
    std::mt19937 random(105);
    WorldState sample;
    sample.epoch = 1;
    sample.bytes.resize(4096);
    for (auto& byte : sample.bytes)
        byte = random();
    auto emit = [&](unsigned tick, auto elapsed) {
        sample.tick = tick;
        sample.bytes.back() = static_cast<std::uint8_t>(tick);
        sender.publish(sample);
        require(sender.next(codec, 60, start + elapsed).has_value(), "Missing post-gap view");
        sender.accountWire(tick, 900);
        sender.transmitted(tick, start + elapsed);
    };
    emit(1, 0ms);
    require(sender.delivered(1, 900, 60, start + 60ms) && sender.acknowledge(1, 1, start + 65ms),
            "Could not establish the pre-gap baseline");
    const auto healthy = sender;
    require(!sender.compactVisuals(), "A healthy session started with reduced visual precision");
    // A blackout ends after a delta goes missing. A new input stream reaches
    // the host before the ACK of the first resumed delta. It may use the
    // applied prefix one more time even as its 500 ms timer expires.
    sender.observeInput(start + 200ms);
    emit(2, 330ms);
    sender.observeInput(start + 490ms);
    emit(3, 500ms);
    sender.accountWire(3, 4010);
    sender.transmitted(3, start + 500ms, 940);
    sender.observeInput(start + 570ms);
    emit(4, 600ms);
    require(sender.trace.delta && sender.trace.base == 1,
            "A resumed view immediately competed with reliable multi-fragment recovery");
    sender.observeInput(start + 625ms);
    emit(5, 640ms);
    require(!sender.trace.delta, "Fresh input indefinitely suppressed independent recovery");
    sender = healthy;
    emit(2, 465ms);
    emit(3, 498ms);
    require(sender.delivered(2, 1800, 570, start + 570ms) &&
                !sender.canCapture(60, false, start + 580ms),
            "Decoded view immediately competed with a reliable full copy");
    const auto waiting = sender;
    require(sender.acknowledge(1, 2, start + 582ms) && sender.canCapture(60, false, start + 583ms),
            "Game ACK did not reopen capture immediately");
    emit(4, 583ms);
    require(sender.trace.delta && sender.trace.base == 2, "Missed the freshly applied prefix");
    sender = waiting;
    require(sender.delivered(3, 2700, 600, start + 600ms) &&
                sender.canCapture(60, false, start + 605ms),
            "Repeated decode receipts postponed reliable recovery");
    emit(4, 605ms);
    require(!sender.trace.delta, "Expired application baseline failed to recover");
    sender = waiting;
    sender.resetSender();
    require(sender.canCapture(60, false, start + 581ms), "Recovery delay leaked into a new floor");

    // Times relative to a pre-blackout ACK. The receiver decoded a
    // fragmented delta while its first application ACK went missing.
    // At +48 ms the sender was about to emit a multi-packet keyframe,
    // just before the early repeat could promote the delta.
    sender = healthy;
    emit(2, 463ms);
    sender.accountWire(2, 6810);
    sender.transmitted(2, start + 590ms);
    sender.transmitted(2, start + 663ms, 940);
    sender.observeInput(start + 674ms);
    require(sender.delivered(2, 6430, 682, start + 682ms).has_value(),
            "Missing resumed decode receipt");
    const auto awaitingRepeat = sender;
    require(!sender.canCapture(60, false, start + 730ms),
            "A large recovery preempted the early application ACK repeat");
    require(sender.acknowledge(1, 2, start + 735ms) && sender.canCapture(60, false, start + 736ms),
            "The repeated ACK did not reopen capture");
    // On the recorded path the repeat arrived at +60 ms, just outside
    // the wait. The next 30 Hz publication still used the new prefix.
    sender = awaitingRepeat;
    require(sender.acknowledge(1, 2, start + 742ms), "Lost the repeated application ACK");
    emit(3, 763ms);
    require(sender.trace.delta && sender.trace.base == 2, "Repeated ACK did not anchor a delta");
    sender = awaitingRepeat;
    sender.observeInput(start + 730ms);
    require(sender.canCapture(60, false, start + 742ms),
            "Fresh input prolonged the one-time recovery wait");
    emit(3, 742ms);
    require(!sender.trace.delta, "Missing repeated ACK suppressed independent recovery");
}
void worldDetail() {
    {
        const auto now = std::chrono::steady_clock::now();
        WorldState applied;
        applied.fence = 3;
        applied.tick = 60;
        applied.connected = 3;
        WorldMotion sample{3, 61, 80, 3, {true}, {42}, now};
        require(sample.matches(applied, now) &&
                    !sample.matches(applied, now + WorldMotion::lifetime),
                "Motion outlived its render window");
        applied.paused = true;
        require(!sample.matches(applied, now), "Motion crossed a pause");
        applied.paused = false;
        applied.connected = 1;
        require(!sample.matches(applied, now), "Motion crossed a seat handoff");
        applied.connected = 3;
        ++applied.fence;
        require(!sample.matches(applied, now), "Motion crossed a generation fence");
        --applied.fence;
        applied.tick = sample.tick;
        require(!sample.matches(applied, now), "Motion replaced a covering world");
    }
    WorldTransfer sender;
    StateCompression codec;
    sender.epoch(1);
    auto capture = [&](unsigned tick, std::size_t wireBytes) {
        WorldState view;
        view.tick = view.revision = tick;
        view.epoch = 1;
        view.bytes = {1, 2, 3};
        sender.publish(std::move(view));
        require(sender.next(codec, 0).has_value(), "Sender failed to publish a coherent view");
        sender.accountWire(tick, wireBytes);
        sender.transmitted(tick);
    };
    capture(1, 100);
    require(sender.acknowledge(1, 1), "Could not commit the first core");
    sender.delivered(1, 100, 1000); // App ACK overtook the transport receipt on its channel.
    capture(2, 32000);
    require(!sender.canCapture(0), "An outstanding view exceeded the path byte budget");
    sender.delivered(2, 32100, 1200);
    require(sender.canCapture(0) && sender.inFlightStates() == 1 &&
                sender.acknowledgedRevision() == 1,
            "Transport delivery must free link capacity while preserving the applied baseline");
    capture(3, WorldTransfer::maxInFlightBytes);
    sender.delivered(3, 32100 + WorldTransfer::maxInFlightBytes, 1400);
    require(!sender.canCapture(0), "Network receipts bypassed the application cache limit");
    sender.resetSender();
    capture(10, 8080);
    require(sender.acknowledge(1, 10), "Missing busy room baseline");
    sender.delivered(10, 8080, 0);
    capture(11, 100);
    sender.delivered(11, 8180, 200);
    const auto spare = sender.optionalBudget();
    require(spare && (spare + 8080) * 30 <= sender.bytesPerSecond(),
            "A small delta let drawing detail consume the next core view's budget");
    require(sender.acknowledge(1, 11) && sender.optionalBudget() > spare,
            "A retired large view still held the optional budget");
    capture(12, 34000);
    sender.delivered(12, 42180, 400); // Decoded, still awaiting the gameplay receipt.
    capture(13, 100);
    require(!sender.optionalBudget(), "A pending large view lost priority to detail");

    sender.resetSender();
    capture(20, 100);
    const auto sent = WorldTransfer::Clock::now();
    sender.transmitted(20, sent);
    sender.delivered(20, 100, 1000, sent);
    require(sender.acknowledge(1, 20), "Missing baseline for parity tail");
    capture(21, 7100);
    require(!sender.canCapture(0), "An unfinished data group opened the next view");
    sender.transmitted(21, WorldTransfer::Clock::now(), 900);
    require(sender.canCapture(0), "A trailing repair stalled an otherwise ready view");
    capture(22, 7100);
    sender.transmitted(22, WorldTransfer::Clock::now(), 900);
    require(!sender.canCapture(0) && sender.inFlightBytes() == 14200,
            "Overlapping a repair released another view or uncharged the path");

    Group group(2);
    group.ready();
    auto publish = [&](unsigned tick, std::size_t extra) {
        group.step(tick);
        WorldState state;
        state.tick = tick;
        state.connected = 3;
        state.bytes = {static_cast<std::uint8_t>(tick), 19, 21};
        state.detail.assign(extra, static_cast<std::uint8_t>(tick));
        require(group.peers[0]->publish(1, state), "Core publication rejected");
        std::optional<WorldState> received;
        until([&] {
            group.poll();
            received = group.peers[1]->takeState();
            return received.has_value();
        });
        require(received->bytes == state.bytes && received->tick == tick &&
                    received->detail.empty(),
                "Optional bytes altered the independently delivered core");
        group.peers[1]->applied(tick);
        until([&] {
            group.poll();
            return group.peers[0]->resources().inFlightStates == 0;
        });
        return *received;
    };
    publish(0, 0);
    Sleep(200); // Supply a receiver-clock delivery window before probing detail.
    const auto first = publish(1, 0);
    const auto next = publish(2, 128);
    require(!group.peers[1]->takeDetail(first), "Future detail attached to an old frame");
    std::unique_ptr<WorldDetail> received;
    until([&] {
        group.poll();
        received = group.peers[1]->takeDetail(next);
        return bool(received);
    });
    require(received->bytes == std::vector<std::uint8_t>(128, 2) &&
                !group.peers[1]->takeDetail(next),
            "Detail changed bytes or applied twice");
    auto differentScene = publish(3, 64);
    ++differentScene.fence;
    require(!group.peers[1]->takeDetail(differentScene), "Detail crossed a run/floor fence");
    const auto newest = publish(4, maxWorldDetail);
    require(!group.peers[1]->takeDetail(newest),
            "Oversized decoration occupied the gameplay budget");
    const auto overflow = publish(5, maxWorldDetail + 1);
    require(!group.peers[1]->takeDetail(overflow), "Over-limit detail blocked or altered the core");
}
void worldDeltas() {
    const auto cadence = [](unsigned tick, unsigned slot) {
        if ((tick + slot) % 2)
            return InputCadence{true};
        return InputCadence{false,
                            static_cast<std::uint8_t>(tick % (InputCadence::maxHeldTicks + 1))};
    };
    Group g(4);
    g.ready();
    std::mt19937 random(73);
    std::array<std::vector<std::uint8_t>, 4> expected;
    std::array<std::vector<std::uint8_t>, 4> dependencies;
    for (unsigned slot = 1; slot < 4; ++slot) {
        expected[slot].resize(140000);
        for (auto& byte : expected[slot])
            byte = static_cast<std::uint8_t>(random());
        dependencies[slot].resize(20000, static_cast<std::uint8_t>(slot));
    }
    std::array<unsigned, 4> received{};
    received.fill(UINT32_MAX);
    for (unsigned tick = 0; tick < 100; ++tick) {
        g.step(tick);
        for (unsigned slot = 1; slot < 4; ++slot) {
            expected[slot][200 + tick] ^= static_cast<std::uint8_t>(tick + slot);
            if (tick == 30)
                expected[slot].insert(expected[slot].begin() + 4000, 913, 0x42);
            if (tick == 60)
                expected[slot].erase(expected[slot].begin() + 7000, expected[slot].begin() + 8013);
            WorldState state;
            state.tick = tick;
            state.connected = 15;
            state.bytes = expected[slot];
            state.inputSequence = 2 * tick + slot;
            state.inputCadence = cadence(tick, slot);
            if (tick % 10 == 0)
                dependencies[slot][tick] = static_cast<std::uint8_t>(tick + slot);
            state.stable = dependencies[slot];
            require(g.peers[0]->publish(slot, state), "Delta publication failed");
        }
        // Leave one guest unacknowledged while other players keep consuming.
        until([&] {
            g.poll();
            for (unsigned slot = 1; slot < 3; ++slot)
                if (auto state = g.peers[slot]->takeState()) {
                    require(state->bytes == expected[slot], "Delta changed a complete view");
                    require(state->inputSequence == 2 * tick + slot &&
                                state->inputCadence == cadence(tick, slot),
                            "Delta substituted another view's input cadence or receipt");
                    require(state->stable == dependencies[slot],
                            "Realtime view used the wrong reliable dependency revision");
                    g.peers[slot]->applied(state->tick);
                    received[slot] = state->tick;
                }
            return received[1] == tick && received[2] == tick;
        });
        const auto resources = g.peers[0]->resources();
        require(resources.inFlightStates <= 3 * 16 &&
                    resources.cachedWorldBytes <= 3 * 8 * maxWorldSize,
                "Unacknowledged peer grew an unbounded delta cache");
    }
    until([&] {
        g.poll();
        if (auto state = g.peers[3]->takeState()) {
            g.peers[3]->applied(state->tick);
            received[3] = state->tick;
            if (state->tick == 99)
                require(state->bytes == expected[3], "Coalescing lost the latest full view");
        }
        return received[3] == 99;
    });
    const auto resources = g.peers[0]->resources();
    std::printf(
        "DELTA snapshots=%llu deltas=%llu sampled_full=%llu sampled_wire=%llu actual_wire=%llu\n",
        static_cast<unsigned long long>(resources.worldSnapshots),
        static_cast<unsigned long long>(resources.deltaSnapshots),
        static_cast<unsigned long long>(resources.fullWorldBytes),
        static_cast<unsigned long long>(resources.comparedWorldBytes),
        static_cast<unsigned long long>(resources.wireWorldBytes));
    require(resources.deltaSnapshots > 180 &&
                resources.comparedWorldBytes < resources.fullWorldBytes / 2,
            "Sampled sparse snapshots did not reduce compressed payload");
}
void sampledCompression() {
    WorldTransfer sender, receiver;
    StateCompression codec;
    std::mt19937 random(107);
    std::vector<std::uint8_t> bytes(100000);
    for (auto& byte : bytes)
        byte = random();
    unsigned comparisons = 0;
    for (unsigned tick = 0; tick < 65; ++tick) {
        bytes[tick] ^= 0x42;
        WorldState state;
        state.tick = tick;
        state.epoch = 1;
        state.connected = tick % 2 ? 3 : allPlayersMask;
        state.inputSequence = 100 + tick;
        state.bytes = bytes;
        require(sender.canCapture(40), "Acknowledged sender stopped requesting fresh state");
        sender.publish(std::move(state));
        require(!sender.canCapture(40), "Pending state requested redundant capture");
        const auto packet = sender.next(codec, 40);
        require(packet.has_value(), "Healthy sender stopped advancing");
        // Data after the fixed 37-byte world header is the compressed body.
        require(packet->bytes.size() == 37 + sender.trace.wire, "Snapshot header grew with roster");
        if (!tick)
            require(!sender.canCapture(40) && sender.canCapture(40, true),
                    "An oversized in-flight view blocked its permitted fresh replacement");
        comparisons += sender.trace.full != 0;
        Reader reader(std::span(packet->bytes).subspan(1));
        const auto restored = receiver.receive(reader, codec);
        require(restored && restored->bytes == bytes && restored->inputSequence == 100 + tick &&
                    restored->connected == (tick % 2 ? 3 : allPlayersMask),
                "World round trip changed the body, roster or recipient acknowledgement");
        require(sender.acknowledge(1, tick), "Decoded sampled state could not become a baseline");
    }
    require(comparisons >= 3 && comparisons <= 4 && sender.totals.deltas >= 60,
            "Healthy prefix stream still compressed both alternatives every frame");
    require(sender.totals.compared < sender.totals.full / 2,
            "Sampled comparison accounting included unsampled frames");
    for (auto& byte : bytes)
        byte = random();
    WorldState changed;
    changed.tick = 65;
    changed.epoch = 1;
    changed.connected = 3;
    changed.bytes = bytes;
    sender.publish(changed);
    const auto fallback = sender.next(codec, 40);
    require(fallback && sender.trace.full && !sender.trace.delta,
            "Poor prefix compression failed to compare an independent frame immediately");
    sender.resetSender();
    require(sender.canCapture(40), "Floor reset retained old capture backpressure");
    sender.publish(changed);
    require(sender.next(codec, 40).has_value() && !sender.trace.delta,
            "Reset sender referenced an expired baseline");
}
void captureOverlap() {
    // The first guest was blocked when its turn to capture a full world
    // passed. While sampling another room, a receipt opens the next full
    // slot. The current frame can still use a spare motion datagram.
    Group room(3);
    room.ready();
    auto& host = *room.peers[0];
    auto& weak = *room.peers[1];
    const auto tick = room.step(0).tick;
    room.publish(tick, 500);
    std::optional<WorldState> applied;
    until([&] {
        room.poll();
        if (!applied)
            applied = weak.takeState();
        return applied && !host.captureRequested(1);
    });
    require(!host.motionRequested(1), "Motion enabled before the baseline");
    const auto next = room.step(1).tick;
    require(weak.submit(0, {}), "Could not send the guest's live input");
    weak.applied(tick);
    until([&] {
        room.poll();
        return host.captureRequested(1) && host.motionRequested(1);
    });
    WorldMotion sample;
    sample.tick = next;
    sample.bytes = {3, 1, 4};
    sample.connected = applied->connected;
    require(host.publishMotion(1, sample), "A late full slot displaced a motion sample");
    until([&] {
        room.poll();
        auto received = weak.takeMotion(*applied);
        return received && received->tick == next && received->bytes == sample.bytes;
    });
    require(host.captureRequested(1) && !weak.takeState() && !host.motionRequested(0) &&
                !weak.motionRequested(1),
            "Motion occupied the full slot or crossed a peer boundary");
}

void captureDemand() {
    {
        Group room(3);
        room.ready();
        const auto tick = room.step(0).tick;
        until([&] {
            room.poll();
            return room.peers[0]->captureRequested(1) && room.peers[0]->captureRequested(2);
        });
        WorldState first;
        first.tick = tick;
        first.connected = room.peers[0]->connectedMask();
        first.bytes = {3, 1, 4};
        require(room.peers[0]->publish(1, first), "Early publication rejected");
        // Do not poll the host while the second recipient is being captured.
        until([&] {
            room.peers[1]->poll();
            const auto state = room.peers[1]->takeState();
            return state && state->tick == tick && state->bytes == first.bytes;
        });
        room.peers[2]->poll();
        require(!room.peers[2]->takeState(), "First recipient's view reached the next peer");
    }
    Group group(2);
    group.ready();
    group.step(0);
    until([&] {
        group.poll();
        return group.peers[0]->captureRequested(1);
    });
    group.publish(0);
    until([&] {
        group.poll();
        // Snapshot metrics and capture demand are published independently by
        // the IO worker. Wait for both observations before applying a receipt.
        return group.peers[0]->resources().worldSnapshots == 1 &&
               !group.peers[0]->captureRequested(1);
    });
    until([&] {
        group.poll();
        if (auto state = group.peers[1]->takeState()) {
            group.peers[1]->applied(state->tick);
            return true;
        }
        return false;
    });
    until([&] {
        group.poll();
        return group.peers[0]->captureRequested(1);
    });
    require(!group.peers[0]->captureRequested(0) && !group.peers[1]->captureRequested(1),
            "Non-authoritative slot requested capture");
    require(group.peers[0]->beginStage({2, 2, 0, 0, false, {}, {}}),
            "Capture demand blocked floor control");
    until([&] {
        group.poll();
        return group.peers[1]->takeStage().has_value();
    });
    until([&] {
        group.poll();
        return group.peers[0]->captureRequested(1);
    });
}
void deliveryBackpressure() {
    Group group(3);
    group.ready();
    std::uint32_t sequence = 0;
    auto step = [&](bool slowReceipt, bool waitSlowDelivery = false) {
        const auto tick = group.step(sequence++).tick;
        group.publish(tick);
        bool healthy = false, recoveredPeer = !(slowReceipt || waitSlowDelivery);
        until([&] {
            group.poll();
            if (slowReceipt || waitSlowDelivery)
                if (auto state = group.peers[1]->takeState()) {
                    if (slowReceipt)
                        group.peers[1]->applied(state->tick);
                    recoveredPeer = state->tick == tick;
                }
            if (auto state = group.peers[2]->takeState()) {
                group.peers[2]->applied(state->tick);
                healthy = state->tick == tick;
            }
            return healthy && recoveredPeer;
        });
        return tick;
    };
    // Use absolute deadlines so Windows timer rounding cannot accumulate
    // across 20 waits and retire the first view before the 400 ms sample.
    constexpr auto interval = std::chrono::milliseconds(20);
    auto deadline = std::chrono::steady_clock::now();
    for (unsigned i = 0; i < 20; ++i) {
        step(false);
        deadline += interval;
        while (std::chrono::steady_clock::now() < deadline)
            Sleep(1);
    }
    const auto stalled = group.peers[0]->resources();
    require(stalled.inFlightStates <= 8 && stalled.oldestWorldMs >= 300,
            "Stalled application receipts were unbounded or not exercised");
    // Retire the delayed views. Refilling remains bounded while the other
    // guest has continued receiving every tick.
    step(true);
    until([&] {
        group.poll();
        return group.peers[0]->resources().inFlightStates == 0;
    });
    const auto before = group.peers[0]->resources().worldSnapshots;
    for (unsigned i = 0; i < 10; ++i)
        step(false);
    group.poll();
    const auto throttled = group.peers[0]->resources();
    require(throttled.worldSnapshots - before <=
                10 + WorldTransfer::window(group.peers[0]->latency()[1]),
            "Delayed receipt refilled an unbounded stale-state window");
    // Reliable lifecycle messages must still progress through the same UDP
    // connection while ordinary world publication is throttled.
    const Stage stage{1, 2, 0, 0, false, {}, {}};
    require(group.peers[0]->beginStage(stage), "Congestion blocked a floor event");
    std::array<bool, 3> arrived{};
    until([&] {
        group.poll();
        for (unsigned slot = 1; slot < 3; ++slot)
            if (auto event = group.peers[slot]->takeStage()) {
                require(*event == stage, "Throttled floor event changed");
                arrived[slot] = true;
            }
        return arrived[1] && arrived[2];
    });
    for (unsigned i = 0; i < 24; ++i)
        step(true);
    until([&] {
        group.poll();
        return group.peers[0]->resources().inFlightStates == 0;
    });
    const auto recovered = group.peers[0]->resources().worldSnapshots;
    for (unsigned i = 0; i < 10; ++i)
        // Observe delivery without acknowledging the first four states. Fast
        // publication alone may legitimately replace unscheduled latest views.
        step(false, i < 4);
    until([&] {
        group.poll();
        return group.peers[0]->resources().worldSnapshots - recovered >= 14;
    });
}
void deltaFloorBoundary() {
    Group g(2);
    g.ready();
    g.step(0);
    g.publish(0);
    until([&] {
        g.poll();
        if (auto state = g.peers[1]->takeState()) {
            g.peers[1]->applied(state->tick);
            return true;
        }
        return false;
    });
    require(g.peers[0]->beginStage({2, 2, 0, 0, false, {}, {}}), "Delta floor reset failed");
    g.step(1);
    g.publish(1);
    until([&] {
        g.poll();
        if (auto state = g.peers[1]->takeState()) {
            require(state->epoch == 2 && state->tick == 1, "An old delta crossed a floor boundary");
            g.peers[1]->applied(state->tick);
            return true;
        }
        return false;
    });
    require(g.peers[0]->resources().deltaSnapshots == 0, "New floor reused a retired baseline");
    g.step(2);
    g.publish(2);
    until([&] {
        g.poll();
        if (auto state = g.peers[1]->takeState()) {
            g.peers[1]->applied(state->tick);
            return state->tick == 2;
        }
        return false;
    });
}
} // namespace
void resourceLifecycle() {
    const auto retained = [] {
        PROCESS_MEMORY_COUNTERS_EX value{};
        value.cb = sizeof(value);
        require(GetProcessMemoryInfo(GetCurrentProcess(),
                                     reinterpret_cast<PROCESS_MEMORY_COUNTERS*>(&value),
                                     sizeof(value)),
                "Cannot inspect private memory");
        return value.PrivateUsage;
    };
    const auto handles = [] {
        DWORD value = 0;
        require(GetProcessHandleCount(GetCurrentProcess(), &value), "Cannot inspect handle count");
        return value;
    };
    const auto cycle = [] {
        Group g(2);
        g.ready();
        for (unsigned tick = 0; tick < 128; ++tick) {
            g.step(tick);
            g.publish(tick, 65536);
            if (tick % 16 == 0) {
                g.poll();
                g.peers[1]->takeState();
            }
            const auto resources = g.peers[0]->resources();
            require(resources.queuedBytes <= 262144 * 4 &&
                        resources.worldBytes <= 2 * maxWorldSize * 4 &&
                        resources.cachedWorldBytes <= 8 * maxWorldSize * 4,
                    "Slow consumer accumulated unbounded queues or views");
        }
        for (auto& peer : g.peers) {
            if (!peer)
                continue;
            peer->close();
            const auto closed = peer->resources();
            require(closed.connections == 0 && closed.queuedBytes == 0 &&
                        closed.cachedWorldBytes == 0 && closed.inFlightBytes == 0 &&
                        closed.inFlightStates == 0,
                    "Closed transport retained sockets, queues or delta history");
        }
    };
    for (unsigned warm = 0; warm < 5; ++warm)
        cycle();
    const auto beforeHandles = handles();
    const auto beforeMemory = retained();
    for (unsigned i = 0; i < 40; ++i)
        cycle();
    require(handles() <= beforeHandles + 2, "Repeated sessions leaked process handles");
    require(retained() <= beforeMemory + 8 * 1024 * 1024,
            "Warm repeated sessions retained over 8 MiB; inspect the resource report");
    std::printf("RESOURCE cycles=45 snapshots=5760 private_before=%llu private_after=%llu "
                "handles_before=%lu handles_after=%lu\n",
                static_cast<unsigned long long>(beforeMemory),
                static_cast<unsigned long long>(retained()), beforeHandles, handles());
}
int main(int argc, char** argv) {
    if (argc == 2 && (std::string_view(argv[1]) == "udp-loss" ||
                      std::string_view(argv[1]) == "udp-large-recovery"))
        return runTests(
            argc, argv,
            {{"udp-loss", udpLossRecovery}, {"udp-large-recovery", udpFragmentedRecovery}});
    const auto result = runTests(
        argc, argv,
        {{"lockstep", lockstep},
         {"lockstep-recovery", lockstepRecovery},
         {"mod-mismatch", modMismatch},
         {"codec", codec},
         {"world-deltas", worldDeltas},
         {"world-detail", worldDetail},
         {"world-recovery-window", worldRecoveryWindow},
         {"world-loss-probe", worldLossProbe},
         {"world-small-emission", smallEmission},
         {"sampled-compression", sampledCompression},
         {"capture-overlap", captureOverlap},
         {"capture-demand", captureDemand},
         {"wire-compression", wireCompression},
         {"async-network", asyncNetwork},
         {"latency-hud", latencyHud},
         {"bulk-worker", bulkWorker},
         {"reliable-receive", reliableReceive},
         {"receive-isolation", receiveIsolation},
         {"datagram-retry", datagramRetry},
         {"delivery-backpressure", deliveryBackpressure},
         {"delta-floor-boundary", deltaFloorBoundary},
         {"compression-limits", compressionLimits},
         {"render-inputs", renderInputs},
         {"input-backpressure", inputBackpressure},
         {"inputs-2", [] { inputsAndStates(2); }},
         {"inputs-3", [] { inputsAndStates(3); }},
         {"inputs-4", [] { inputsAndStates(4); }},
         {"inputs-8", [] { inputsAndStates(maxPlayers); }},
         {"simultaneous-joins", simultaneousJoins},
         {"floor-rejoin", floorRejoin},
         {"resume-seats",
          [] {
              resumeByIdentity(false);
              resumeByIdentity(true);
          }},
         {"stage-events", stageEvents},
         {"ending-events", endingEvents},
         {"ending-liveness", endingLiveness},
         {"restart", restartRuns},
         {"return-lobby", returnLobby},
         {"cinematic-events", cinematicEvents},
         {"stage-during-rejoin", stageDuringRejoin},
         {"rewind", rewindTransaction},
         {"progression", progression},
         {"r-key", rKeyTransaction},
         {"room-commands", roomCommands},
         {"input-rooms", inputRooms},
         {"lobby", lobby},
         {"mod-advisory", modAdvisory},
         {"run-rules", runRules},
         {"lobby-bots", lobbyBots},
         {"saved-lobby", savedLobby},
         {"room-options", roomOptions},
         {"lobby-access", lobbyAccess},
         {"deferred-choice", deferredChoice},
         {"handshake", handshake},
         {"compatibility-versions", compatibilityVersions},
         {"compatibility-rejoin", compatibilityRejoin},
         {"compatibility-wire", compatibilityWire},
         {"host-names", hostNames},
         {"ipv6-addresses", ipv6Addresses},
         {"ipv6-inputs", [] { inputsAndStates(2, "::1"); }},
         {"ipv6-rejoin", ipv6Rejoin},
         {"dual-stack",
          [] { inputsAndStates(4, "::1", {nullptr, "127.0.0.1", "::1", "::ffff:127.0.0.1"}); }},
         {"host-fallback", hostFallback},
         {"commands", commands},
         {"loading-exit", loadingExit},
         {"loading-timeout", loadingTimeout},
         {"publication-limits", publicationLimits},
         {"integrations", integrations},
         {"communication", communication},
         {"greed-settings", greedSettings},
         {"host-disconnect", hostDisconnect},
         {"account-transport", accountTransport},
         {"resource-lifecycle", resourceLifecycle}});
    if (!result)
        std::puts("ALL STATE TRANSPORT TESTS PASSED");
    return result;
}
