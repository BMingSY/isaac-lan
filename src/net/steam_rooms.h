#pragma once
#include "net/compatibility.h"
#include "net/steam_transport.h"
#include <chrono>
#include <optional>

namespace isaac::lan::steam {
struct Listing {
    Id id;
    std::string name;
    int players;
    std::optional<int> pingMs;
    bool lockstep = false;
    bool challenge = false;
};
class Rooms {
    using Clock = std::chrono::steady_clock;
    enum class Op { none, create, join, list, restoreMembership };
    using OpenTransport = decltype(&Transport::open);
    using Now = Clock::time_point (*)();
    Api api;
    OpenTransport openTransport = Transport::open;
    Now clockNow = Clock::now;
    std::atomic<Id> requested{0};
    InviteCallback invitations{joinRequested, requested},
        presenceInvitations{presenceJoinRequested, requested};
    bool bound = false, publicRoom = false, joinOpen = true;
    int appliedType = privateLobby;
    bool targetInvited = false;
    struct Abandoned {
        Op op;
        Call call;
        Id target;
    };
    std::vector<Abandoned> abandoned;
    Op op = Op::none;
    Logger logger = nullptr;
    std::string_view lastBindStage;
    void listenForInvites();
    void event(const std::string& message) const;
    static const char* name(Op operation);
    Call pending = 0;
    Id lobby = 0, host = 0, target = 0, targetHost = 0, inspecting = 0, invitation = 0;
    Clock::time_point retryAt{}, deadline{}, inviteUntil{}, inspectAt{}, publishAt{}, logAt{};
    Clock::time_point nextListAt{}, estimateAt{}, requestLocationAt{};
    Clock::time_point membershipUntil{}, nextMembershipAt{}, recoveryUntil{}, nextRouteAt{};
    int publishedMembers = 0;
    bool publishedChallenge = false, modeDirty = false;
    std::string publishedLocation, publishedAdmission, connectValue, previousConnect;
    std::shared_ptr<Transport> transport;
    std::shared_ptr<Transport> recoveryRoute;
    std::vector<Listing> listings;
    std::string error;
    BuildIdentity build;
    SyncMode hostMode = SyncMode::state;
    bool compatible(Id id) const;
    bool allowsJoin(Id id, bool invited) const;
    void updateAdmission(bool inLobby, std::span<const std::string> seats);
    void updatePresence(bool playing);
    bool setType(int type);
    std::string field(Id id, const char* key) const;
    bool start(Op type, Call call);
    void finishCall();
    void cancelCall();
    void reap();
    bool awaitingEntry(Id id) const;
    Id enteredLobby(Op action, Call call, bool failed, int* response = nullptr);
    void dropLobby();
    bool checkOwner(Clock::time_point now);
    void pollRecovery(Clock::time_point now);
    void finishMembership(Id entered, int response);
    void inspect(Id id);
    bool publish();

  public:
    Rooms() = default;
    Rooms(Api ready, OpenTransport open, Now now = Clock::now);
    Rooms(const Rooms&) = delete;
    Rooms& operator=(const Rooms&) = delete;
    ~Rooms();
    bool available();
    bool ownsLobby(Id id) const;
    void poll(const BuildIdentity& identity, bool inLobby, std::span<const std::string> seats,
              Logger log, bool challenge = false, unsigned bots = 0);
    void setHostMode(SyncMode mode);
    SyncMode creationMode() const {
        return hostMode;
    }
    bool create(SyncMode mode = SyncMode::state);
    bool browse();
    bool join(Id id);
    bool accept();
    void disconnectGuest(std::string reason = {});
    bool beginRecovery();
    bool recovering() const {
        return recoveryUntil != Clock::time_point{};
    }
    bool canRejoin() const {
        return lobby && host != api.local && !transport;
    }
    bool rejoin();
    void dismiss() {
        invitation = inspecting = 0;
    }
    bool invitedToCurrent() const {
        return invitation && invitation == lobby && host != api.local;
    }
    bool joiningRun() const {
        return active() && !hosting() && !joinOpen;
    }
    bool invite();
    bool visibility();
    void leave();
    bool busy() const {
        return pending && (op != Op::list || (listings.empty() && !invitation));
    }
    bool active() const {
        return lobby && transport;
    }
    bool hosting() const {
        return active() && host == api.local;
    }
    void reconnected(const std::shared_ptr<DatagramRoute>& route);
    bool isPublic() const {
        return publicRoom;
    }
    Id invited() const {
        return invitation;
    }
    const std::vector<Listing>& rooms();
    const std::string& failure() const {
        return error;
    }
    const std::shared_ptr<Transport>& route() const {
        return transport;
    }
};
} // namespace isaac::lan::steam
