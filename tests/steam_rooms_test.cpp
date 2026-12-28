#include "net/steam_rooms.h"
#include "test_support.h"
#include <cstdio>
#include <cstring>
#include <map>
#include <set>
using namespace isaac::lan;
using namespace isaac::lan::steam;
namespace {
constexpr Id me = 17, friendId = 23, stranger = 29, roomId = 101, otherRoom = 102;
class Route;
struct Platform {
    Id owner = me, expected = 0;
    unsigned enterResponse = 1;
    int type = -1, invites = 0, joins = 0;
    bool ready = false, joinable = true, overlay = true;
    std::vector<Id> list, left, requests, members{me, friendId};
    std::string localLocation;
    std::map<std::string, int> estimates;
    unsigned relayStarts = 0, locationWrites = 0, listRequests = 0;
    bool routeAvailable = true;
    unsigned routeAttempts = 0;
    std::chrono::steady_clock::time_point now{};
    std::weak_ptr<Route> lastRoute;
    std::map<Id, std::map<std::string, std::string>> data;
    std::map<std::string, std::string> filters;
    std::map<int, Callback*> callbacks;
    std::string presence;
} platform;
class Route final : public Transport {
  public:
    std::set<Id> admitted;
    State connection = State::connected;
    Id localAccount() const override {
        return me;
    }
    Id hostAccount() const override {
        return platform.owner;
    }
    State state() override {
        return connection;
    }
    std::shared_ptr<DatagramRoute> reconnect() override {
        return {};
    }
    int send(Id, std::span<const std::uint8_t>) override {
        return 0;
    }
    int receive(Id&, std::span<std::uint8_t>) override {
        return 0;
    }
    void service(const std::function<bool(Id)>& allowed) override {
        admitted.clear();
        for (auto id : {me, friendId, stranger})
            if (allowed(id))
                admitted.insert(id);
    }
    std::string diagnostics() override {
        return {};
    }
};
Api makeApi() {
    Api a;
    a.local = me;
    a.initRelay = [](ISteamNetworkingUtils*) { ++platform.relayStarts; };
    a.localPingLocation = [](ISteamNetworkingUtils*) { return platform.localLocation; };
    a.estimatePing = [](ISteamNetworkingUtils*, const char* location) -> std::optional<int> {
        auto found = platform.estimates.find(location);
        return found == platform.estimates.end() ? std::nullopt : std::optional{found->second};
    };
    a.subscribe = [](void* sub, int kind) {
        platform.callbacks[kind] = static_cast<Callback*>(sub);
    };
    a.unsubscribe = [](void* sub) {
        platform.callbacks.erase(static_cast<Callback*>(sub)->callback);
    };
    a.setPresence = [](void*, const char* key, const char* value) {
        require(std::string_view(key) == "connect", "Overwrote unrelated rich presence");
        platform.presence = value ? value : "";
        return true;
    };
    a.getPresence = [](void*, Id, const char*) { return platform.presence.c_str(); };
    a.create = [](void*, int type, int limit) -> Call {
        require(limit == maxPlayers, "Wrong capacity");
        platform.type = type;
        platform.joinable = true;
        return 1;
    };
    a.join = [](void*, Id id) -> Call {
        ++platform.joins;
        platform.expected = id;
        return 2;
    };
    a.list = [](void*) -> Call {
        ++platform.listRequests;
        return 3;
    };
    a.completed = [](void*, Call, bool*) { return platform.ready; };
    a.result = [](void*, Call, void* result, int, int type, bool*) {
        if (type == createResult)
            *static_cast<LobbyCreated*>(result) = {1, roomId};
        else if (type == enterResult)
            *static_cast<LobbyEntered*>(result) = {platform.expected, 0, false,
                                                   platform.enterResponse};
        else
            *static_cast<unsigned*>(result) = platform.list.size();
        return true;
    };
    a.owner = [](void*, Id) { return platform.owner; };
    a.leave = [](void*, Id id) { platform.left.push_back(id); };
    a.get = [](void*, Id id, const char* k) { return platform.data[id][k].c_str(); };
    a.set = [](void*, Id id, const char* k, const char* v) {
        if (std::string_view(k) == "il_ping_location")
            ++platform.locationWrites;
        platform.data[id][k] = v;
        return true;
    };
    a.name = [](void*) { return "Host"; };
    a.members = [](void*, Id) { return static_cast<int>(platform.members.size()); };
    a.member = [](void*, Id, int i) { return platform.members.at(i); };
    a.joinable = [](void*, Id, bool open) {
        platform.joinable = open;
        return true;
    };
    a.setType = [](void*, Id, int type) {
        platform.type = type;
        return true;
    };
    a.overlay = [](void*) { return platform.overlay; };
    a.invite = [](void*, Id) { ++platform.invites; };
    a.requestData = [](void*, Id id) {
        platform.requests.push_back(id);
        return true;
    };
    a.filter = [](void*, const char* k, const char* v, int) { platform.filters[k] = v; };
    a.distance = [](void*, int) {};
    a.limit = [](void*, int) {};
    a.byIndex = [](void*, int i) { return platform.list.at(i); };
    return a;
}
std::vector<std::string> events;
void contracts() {
    Rooms rooms(makeApi(), [](Api&, Id host, Logger) -> std::shared_ptr<Transport> {
        require(host == platform.owner, "Opened a route to a different lobby owner");
        return platform.routeAvailable ? std::make_shared<Route>() : nullptr;
    });
    const std::array seats{accountIdentity(friendId)};
    auto poll = [&](bool lobby = true) {
        rooms.poll({"version", "fingerprint"}, lobby, seats,
                   [](const auto& message) { events.push_back(message); });
    };
    poll();
    require(rooms.create() && rooms.busy() && platform.type == privateLobby, "Default visibility");
    rooms.leave();
    platform.ready = true;
    poll();
    require(!rooms.active() && platform.left == std::vector<Id>{roomId},
            "Cancelled creation leaked a lobby");
    require(rooms.create(), "Retry failed");
    poll();
    require(rooms.hosting() && !rooms.isPublic(), "Host did not own private room");
    rooms.disconnectGuest();
    require(rooms.hosting() && !rooms.canRejoin(), "Host offered a guest rejoin");
    auto route = std::static_pointer_cast<Route>(rooms.route());
    require(route->admitted.contains(friendId) && !route->admitted.contains(stranger),
            "Admission ignored lobby membership");
    require(rooms.visibility() && rooms.isPublic() && platform.type == publicLobby,
            "Public visibility");
    require(rooms.invite() && platform.invites == 1, "Invite dialog did not open");
    platform.overlay = false;
    require(!rooms.invite() && platform.invites == 1, "Missing overlay was not reported");
    platform.members = {me, stranger};
    poll(false);
    require(platform.joinable && platform.type == friendsLobby && !rooms.visibility() &&
                route->admitted == std::set<Id>{friendId},
            "Active run admitted another account");
    poll();
    require(platform.joinable && platform.type == publicLobby,
            "Returning lobby did not restore public visibility");
    rooms.leave();
    platform.list = {otherRoom, roomId};
    require(rooms.browse(), "Could not browse");
    poll();
    require(!platform.filters.empty() && rooms.rooms().size() == 1 && rooms.rooms()[0].id == roomId,
            "Browser included a foreign lobby");
    const auto previousMembers = platform.data[roomId]["il_members"];
    platform.data[roomId]["il_members"] = std::to_string(maxPlayers - 1);
    require(rooms.browse(), "Could not refresh an almost full room");
    poll();
    require(rooms.rooms().size() == 1 && rooms.rooms().front().players == maxPlayers - 1,
            "Last seat disappeared from the public browser");
    platform.data[roomId]["il_members"] = std::to_string(maxPlayers);
    require(rooms.browse(), "Could not refresh a full room");
    poll();
    require(rooms.rooms().empty(), "Full room remained joinable in the public browser");
    platform.data[roomId]["il_members"] = previousMembers;
    require(!rooms.join(otherRoom) && !platform.joins, "Joined a foreign room");
    auto notify = [&](Id id) {
        platform.callbacks.at(joinRequested)->event(&id);
        poll();
    };
    notify(otherRoom);
    require(!rooms.invited(), "Official invitation was claimed");
    notify(roomId);
    require(rooms.invited() == roomId && !platform.joins,
            "Invitation joined before user selected a save");
    rooms.dismiss();
    require(!rooms.invited(), "Invitation not dismissed");
    notify(roomId);
    platform.owner = stranger;
    require(rooms.accept(), "Could not start invited join");
    poll();
    require(!rooms.active() && platform.left.back() == roomId, "Accepted a migrated owner");
    platform.owner = friendId;
    platform.data[roomId]["il_host"] = std::to_string(friendId);
    constexpr unsigned roomFull = 4;
    platform.enterResponse = roomFull;
    notify(roomId);
    require(rooms.accept(), "Full room request did not start");
    poll();
    require(!rooms.active(), "Steam rejected the request but the room stayed active");
    platform.enterResponse = 1;
    notify(roomId);
    require(rooms.accept(), "Fresh invite did not start");
    poll();
    require(rooms.active() && !rooms.hosting() && !rooms.visibility(),
            "Invited guest cannot own the lobby");
    const auto leaves = platform.left.size();
    const auto joins = platform.joins;
    std::weak_ptr<Transport> original = rooms.route();
    platform.data[roomId]["il_open"] = "0";
    rooms.disconnectGuest();
    rooms.disconnectGuest();
    poll(false);
    require(original.expired() && rooms.canRejoin() && !rooms.active() &&
                platform.left.size() == leaves,
            "Leaving gameplay did not release P2P while preserving Steam membership");
    platform.routeAvailable = false;
    require(!rooms.rejoin() && rooms.canRejoin() && !rooms.failure().empty(),
            "Failed P2P reopen consumed the room");
    platform.routeAvailable = true;
    require(rooms.rejoin() && rooms.active() && !rooms.canRejoin() && rooms.failure().empty() &&
                platform.joins == joins && !rooms.rejoin(),
            "Guest could not reconnect to its closed room through a fresh P2P route");
    rooms.disconnectGuest();
    platform.owner = stranger;
    require(!rooms.rejoin() && !rooms.canRejoin() && platform.left.size() == leaves + 1,
            "Owner migration preserved the previous rejoin target");

    platform.owner = friendId;
    platform.data[roomId]["il_open"] = "1";
    notify(roomId);
    require(rooms.accept(), "Fresh room did not accept an invite");
    poll();
    rooms.disconnectGuest();
    rooms.leave();
    require(!rooms.canRejoin() && !rooms.rejoin(), "Leaving Steam membership retained rejoin");
    for (const char* expected :
         {"steam_lobby=ready role=host", "steam_lobby=ready role=client",
          "steam_lobby=disconnected role=client", "steam_lobby=rejoin role=client",
          "steam_lobby=cancel op=create", "steam_lobby=invite_failed reason=overlay_unavailable",
          "steam_lobby=invite_recognized", "steam_lobby=setup_failed op=join reason=owner_changed",
          "steam_lobby=result_failed op=join code=4"})
        require(std::find(events.begin(), events.end(), expected) != events.end(), expected);
}
void overlayRejoin() {
    platform = {};
    platform.ready = true;
    platform.presence = "official session";
    const std::array seats{accountIdentity(friendId)};
    auto open = [](Api&, Id, Logger) -> std::shared_ptr<Transport> {
        return std::make_shared<Route>();
    };
    const auto build = BuildIdentity{"playtest", "build"};
    std::string connect;
    {
        Rooms host(makeApi(), open);
        auto poll = [&](bool lobby) { host.poll(build, lobby, seats, nullptr); };
        poll(true);
        require(host.create(), "Could not create native invite test lobby");
        poll(true);
        poll(false);
        require(platform.type == friendsLobby, "A private room could not receive game invites");
        poll(true);
        require(platform.type == privateLobby, "The original private lobby was not restored");
        require(host.visibility(), "Could not make lobby public");
        poll(false);
        connect = platform.presence;
        require(lobbyFromConnect(connect) == roomId && platform.type == friendsLobby &&
                    platform.joinable && host.invite(),
                "Steam friends could not invite to the running, hidden room");
        const auto duringRun = platform.data[roomId];
        poll(true);
        require(platform.type == publicLobby && platform.presence == "official session",
                "Ending the run did not restore the original presence and visibility");
        poll(false);
        platform.presence = "owned by another activity";
        host.leave();
        require(platform.presence == "owned by another activity",
                "Overwrote a foreign connect value");
        // The following client sees the running host's real published metadata.
        platform.data[roomId] = duringRun;
        platform.joinable = true;
    }
    auto notify = [&](int kind) {
        if (kind == joinRequested) {
            std::array<Id, 2> request{roomId, me};
            platform.callbacks.at(kind)->event(request.data());
        } else {
            PresenceJoinRequest request{me, {}};
            std::copy(connect.begin(), connect.end(), request.connect);
            platform.callbacks.at(kind)->event(&request);
        }
    };
    for (Id local : {stranger, friendId}) {
        auto api = makeApi();
        api.local = local;
        Rooms guest(api, open);
        auto poll = [&] { guest.poll(build, true, {}, nullptr); };
        poll();
        platform.list = {roomId};
        require(guest.browse(), "Browser could not run");
        poll();
        require(guest.rooms().empty() && !guest.join(roomId), "A running room was browsable");
        const auto running = platform.data[roomId]["il_open"];
        platform.data[roomId]["il_open"] = "1";
        require(guest.browse(), "Could not load a pre-game listing");
        poll();
        require(guest.rooms().size() == 1, "Missing pre-game listing");
        platform.data[roomId]["il_open"] = running;
        require(!guest.join(roomId),
                "A stale public listing allowed a guest to enter the running room");
        for (int kind : {presenceJoinRequested, joinRequested}) {
            auto joins = platform.joins;
            notify(kind);
            poll();
            require(guest.invited() == roomId, "Accepted Steam invite did not reach the menu");
            if (local == stranger) {
                require(!guest.accept() && platform.joins == joins && !guest.active() &&
                            guest.failure() == "进行中的对局只允许原玩家重连",
                        "Invited new player occupied a lobby slot");
                continue;
            }
            require(guest.accept() && platform.joins == joins + 1, "Lost returning member invite");
            poll();
            require(guest.active() && guest.joiningRun() && !guest.hosting(),
                    "Invite did not restore the original guest");
            guest.disconnectGuest();
            notify(kind);
            poll();
            require(guest.invitedToCurrent() && guest.accept() && platform.joins == joins + 1,
                    "A parked client re-entered Steam matchmaking for its own room");
            guest.leave();
        }
    }
    {
        auto api = makeApi();
        api.local = friendId;
        Rooms guest(api, open);
        auto poll = [&] { guest.poll(build, true, {}, nullptr); };
        for (bool migrate : {false, true}) {
            notify(joinRequested);
            poll();
            require(guest.accept(), "Returning guest could not begin joining");
            auto before = platform.data[roomId];
            if (migrate) {
                platform.owner = stranger;
                platform.data[roomId]["il_host"] = std::to_string(stranger);
            } else {
                platform.data[roomId]["il_open"] = "0";
            }
            const auto leaves = platform.left.size();
            poll();
            require(!guest.active() && platform.left.size() == leaves + 1,
                    "Changed admission or a new owner took over a pending invitation");
            platform.owner = me;
            platform.data[roomId] = before;
        }
    }
    auto cold = makeApi();
    cold.local = friendId;
    cold.apps = &platform;
    cold.launchCommand = [](void*, char* dst, int size) {
        return std::snprintf(dst, size, "+connect_lobby %llu",
                             static_cast<unsigned long long>(roomId));
    };
    Rooms relaunched(cold, open);
    relaunched.poll(build, true, {}, nullptr);
    require(relaunched.invited() == roomId && !relaunched.active(),
            "A cold-start Steam invite did not wait for a save selection");
    require(relaunched.accept(), "Relaunched original guest lost its invite");
    relaunched.poll(build, true, {}, nullptr);
    require(relaunched.joiningRun(), "Cold-start invite did not select checkpoint recovery");
    require(!lobbyFromConnect("official") && !lobbyFromConnect("+connect_lobby 101 extra") &&
                !lobbyFromConnect("+connect_lobby -1") &&
                !lobbyFromConnect("+connect_lobby 18446744073709551616"),
            "Unrelated or malformed rich presence became an invite");
}
void guestNetworkRecovery() {
    using namespace std::chrono_literals;
    platform = {};
    platform.ready = true;
    const auto build = BuildIdentity{"version", "fingerprint"};
    const std::array seats{accountIdentity(friendId)};
    {
        Rooms host(makeApi(), [](Api&, Id, Logger) -> std::shared_ptr<Transport> {
            return std::make_shared<Route>();
        });
        host.poll(build, true, {}, nullptr);
        require(host.create(), "Could not create recovery lobby");
        host.poll(build, false, seats, nullptr);
    }
    auto api = makeApi();
    api.local = friendId;
    auto& route = platform.lastRoute;
    Rooms guest(
        api,
        [](Api&, Id owner, Logger) -> std::shared_ptr<Transport> {
            require(owner == me, "Retried P2P to a different owner");
            ++platform.routeAttempts;
            if (!platform.routeAvailable)
                return {};
            auto next = std::make_shared<Route>();
            next->connection = DatagramRoute::State::connecting;
            platform.lastRoute = next;
            return next;
        },
        [] { return platform.now; });
    const auto start = std::chrono::steady_clock::now();
    platform.now = start;
    auto poll = [&](auto elapsed) {
        platform.now = start + elapsed;
        guest.poll(build, false, {}, nullptr);
    };
    auto join = [&](auto elapsed) {
        std::array<Id, 2> invite{roomId, me};
        platform.callbacks.at(joinRequested)->event(invite.data());
        poll(elapsed);
        require(guest.accept(), "Could not accept original invite");
        poll(elapsed);
        require(guest.active() && guest.joiningRun(), "Did not join original running room");
    };
    join(0s);
    require(guest.beginRecovery() && !guest.beginRecovery() && route.expired(),
            "Old P2P route survived the disconnect");
    poll(1s);
    require(!route.expired(), "Recovery did not open a P2P route");
    route.lock()->connection = DatagramRoute::State::closed;
    poll(2s);
    require(!guest.active() && guest.recovering() && route.expired(),
            "Closed route ended recovery");
    platform.owner = 0;
    platform.ready = false;
    const auto joins = platform.joins;
    poll(3s);
    poll(12s);
    require(guest.recovering() && guest.canRejoin() && platform.joins == joins + 1 &&
                platform.expected == roomId && !guest.active(),
            "Lost lobby membership was confused with host departure or joined twice");
    platform.owner = me;
    platform.ready = true;
    platform.routeAvailable = false;
    poll(18s);
    const auto unavailable = platform.routeAttempts;
    platform.routeAvailable = true;
    poll(19s);
    require(platform.routeAttempts == unavailable, "Retried an unavailable route without backoff");
    poll(20s);
    require(!guest.active() && guest.recovering() && !route.expired(),
            "Exposed an unfinished route");
    route.lock()->connection = DatagramRoute::State::connected;
    poll(21s);
    poll(22s);
    require(guest.active() && guest.joiningRun() && !guest.recovering() &&
                guest.failure().empty() && platform.routeAttempts == unavailable + 1,
            "Did not reconnect exactly once to the reserved seat");

    require(guest.beginRecovery(), "A subsequent interruption could not start recovery");
    platform.routeAvailable = false;
    poll(23s);
    poll(120s);
    require(!guest.active() && !guest.recovering() && guest.canRejoin() && !guest.failure().empty(),
            "Exhausted retries did not return control to the guest");
    require(guest.beginRecovery(), "Could not retry after timeout");
    platform.owner = stranger;
    poll(121s);
    require(!guest.recovering() && !guest.canRejoin() && guest.failure() == "Steam 房主已离开",
            "A confirmed owner migration kept the previous target");

    platform.owner = me;
    platform.routeAvailable = true;
    join(122s);
    require(guest.beginRecovery(), "Could not begin cancellable recovery");
    platform.owner = 0;
    platform.ready = false;
    poll(123s);
    require(guest.busy(), "Missing membership did not request the old lobby");
    guest.leave();
    const auto leaves = platform.left.size();
    platform.ready = true;
    poll(124s);
    require(!guest.active() && !guest.canRejoin() && !guest.recovering() &&
                platform.left.size() == leaves + 1,
            "Late lobby entry revived a cancelled recovery");

    platform.owner = me;
    join(125s);
    require(guest.beginRecovery(), "Could not start seat validation");
    platform.owner = 0;
    poll(126s);
    poll(127s);
    require(guest.recovering() && !guest.active(), "Entry callback alone confirmed membership");
    platform.owner = me;
    platform.data[roomId]["il_open"] = "rejoin," + accountIdentity(stranger) + ",";
    poll(128s);
    require(!guest.recovering() && !guest.canRejoin() && !guest.active(),
            "Restored lobby membership bypassed revoked seat admission");
}
void lockstepLobby() {
    platform = {};
    Rooms rooms(
        makeApi(),
        [](Api&, Id, Logger) -> std::shared_ptr<Transport> { return std::make_shared<Route>(); },
        [] { return platform.now; });
    auto poll = [&](bool lobby) { rooms.poll({"version", "fingerprint"}, lobby, {}, nullptr); };
    platform.ready = true;
    poll(true);
    require(rooms.create(isaac::SyncMode::lockstep), "Could not create Steam lockstep lobby");
    poll(true);
    require(platform.data[roomId]["il_sync"] == "lockstep" &&
                rooms.creationMode() == isaac::SyncMode::lockstep,
            "Missing Steam synchronization mode");
    rooms.setHostMode(isaac::SyncMode::state);
    poll(true);
    require(platform.data[roomId]["il_sync"] == "state", "Steam kept stale lockstep mode");
    rooms.setHostMode(isaac::SyncMode::lockstep);
    poll(true);
    require(platform.data[roomId]["il_sync"] == "lockstep", "Steam kept stale state mode");
    auto challenge = [&](bool enabled) {
        platform.now += std::chrono::seconds(1);
        rooms.poll({"version", "fingerprint"}, true, {}, nullptr, enabled);
        require(platform.data[roomId]["il_challenge"] == (enabled ? "1" : "0"),
                "Steam room kept stale challenge metadata");
    };
    challenge(true);
    platform.now += std::chrono::seconds(1);
    rooms.poll({"version", "fingerprint"}, true, {}, nullptr, true, 2);
    require(platform.data[roomId]["il_members"] == "4", "Room browser did not count bot seats");
    challenge(false);
    require(platform.data[roomId]["il_members"] == "2", "Room browser kept removed bots");
    const std::array seats{accountIdentity(friendId)};
    rooms.poll({"version", "fingerprint"}, false, seats, nullptr);
    require(platform.data[roomId]["il_open"] == "rejoin," + seats[0] + ",",
            "Lockstep did not reserve the original seats");
    poll(true);
    rooms.leave();
    platform.owner = friendId;
    platform.data[roomId]["il_host"] = std::to_string(friendId);
    platform.list = {roomId};
    platform.data[roomId]["il_challenge"] = "1";
    require(rooms.browse(), "Could not browse lockstep rooms");
    poll(true);
    require(rooms.rooms().size() == 1 && rooms.rooms().front().lockstep &&
                rooms.rooms().front().challenge,
            "Wrong Steam listing mode or challenge state");
}
void browserRefresh() {
    using namespace std::chrono_literals;
    platform = {};
    Rooms rooms(
        makeApi(),
        [](Api&, Id, Logger) -> std::shared_ptr<Transport> { return std::make_shared<Route>(); },
        [] { return platform.now; });
    auto poll = [&] { rooms.poll({"version", "fingerprint"}, true, {}, nullptr); };
    platform.ready = true;
    poll();
    require(rooms.create(), "Could not prepare room metadata");
    poll();
    rooms.leave();
    require(rooms.browse(), "Could not open empty browser");
    poll();
    require(rooms.rooms().empty(), "Unexpected initial listing");
    platform.owner = friendId;
    platform.data[roomId]["il_host"] = std::to_string(friendId);
    platform.list = {roomId};
    platform.now += 6s;
    poll();
    require(platform.listRequests == 1, "Requested a list without an open browser");
    rooms.rooms();
    rooms.rooms();
    require(platform.listRequests == 2, "Empty browser did not issue exactly one refresh");
    poll();
    require(rooms.rooms().size() == 1, "Room published after the first search stayed hidden");
    platform.now += 6s;
    require(rooms.rooms().size() == 1 && !rooms.busy() && platform.listRequests == 3,
            "An in-flight refresh hid or disabled the visible room");
    require(rooms.join(roomId), "Could not select a room during a refresh");
    poll();
    require(rooms.active(), "Refresh displaced the join result");
    rooms.leave();
    platform.now += 6s;
    require(rooms.rooms().empty() && platform.listRequests == 3, "Closed browser kept searching");
}
void browserLatency() {
    platform = {};
    Rooms rooms(makeApi(), [](Api&, Id, Logger) -> std::shared_ptr<Transport> {
        return std::make_shared<Route>();
    });
    auto poll = [&](bool inLobby = true) {
        rooms.poll({"version", "fingerprint"}, inLobby, {}, nullptr);
    };
    platform.ready = true;
    poll();
    require(rooms.create(), "Could not create a room without a relay measurement");
    poll();
    require(rooms.visibility(), "Relay measurement blocked public visibility");
    poll();
    require(platform.locationWrites == 0, "Published an empty location");
    platform.localLocation = "local";
    poll(false);
    poll();
    require(platform.data[roomId]["il_ping_location"] == "local",
            "Late location was not published");
    poll(false);
    poll();
    require(platform.locationWrites == 1, "Unchanged location published repeatedly");
    rooms.leave();
    require(rooms.create(), "Could not create a second room");
    poll();
    require(rooms.visibility(), "Could not reopen a public room");
    poll();
    require(platform.locationWrites == 2, "A new lobby inherited the previous publication");
    rooms.leave();

    constexpr Id slow = 200, fast = 201, slowTie = 202, unknown = 203, missing = 204;
    for (Id id : {slow, fast, slowTie, unknown, missing})
        platform.data[id] = platform.data[roomId];
    platform.data[slow]["il_ping_location"] = "far";
    platform.data[slowTie]["il_ping_location"] = "far";
    platform.data[unknown]["il_ping_location"] = "unparseable";
    platform.data[missing].erase("il_ping_location");
    platform.estimates = {{"local", 0}, {"far", 130}};
    platform.list = {unknown, slowTie, missing, fast, slow};
    require(rooms.browse() && platform.relayStarts == 1, "Browsing did not prepare relay data");
    poll();
    const auto& list = rooms.rooms();
    require(list.size() == 5 && list[0].id == fast && list[0].pingMs == 0 && list[1].id == slow &&
                list[1].pingMs == 130 && list[2].id == slowTie && list[3].id == unknown &&
                !list[3].pingMs && list[4].id == missing && !list[4].pingMs,
            "Room order did not preserve zero, equal or unavailable estimates");
    require(platform.requests == std::vector<Id>{missing}, "Missing location was not requested");
    platform.data[missing]["il_ping_location"] = "near";
    platform.estimates["near"] = 50;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    while (rooms.rooms()[1].id != missing && std::chrono::steady_clock::now() < deadline)
        Sleep(10);
    require(list[1].id == missing && list[1].pingMs == 50 && list.back().id == unknown &&
                platform.requests.size() == 1,
            "Late metadata did not update the list in place");
    require(rooms.join(missing) && platform.expected == missing, "Wrong join target after sorting");
}
} // namespace
void singleAccount();
void steamRelayAccess();
int main(int argc, char** argv) {
    if (argc == 2 && std::string_view(argv[1]) == "relay-access")
        return runTests(argc, argv, {{"relay-access", steamRelayAccess}});
    if (argc == 2 && std::string_view(argv[1]) == "single-account")
        return runTests(argc, argv, {{"single-account", singleAccount}});
    return runTests(argc, argv,
                    {{"rooms", contracts},
                     {"overlay-rejoin", overlayRejoin},
                     {"guest-network-recovery", guestNetworkRecovery},
                     {"lockstep-lobby", lockstepLobby},
                     {"browser-refresh", browserRefresh},
                     {"browser-latency", browserLatency}});
}
