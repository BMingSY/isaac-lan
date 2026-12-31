#pragma once
#include "net/byte_worker.h"
#include "net/datagram_route.h"
#include "net/protocol.h"
#include "net/compatibility.h"
#include "core/latest_mailbox.h"
#include "net/reliable_transfer.h"
#include "net/reliable_receiver.h"
#include "net/world_transfer.h"
#include "net/incoming_queue.h"
#include <deque>
#include <enet/enet.h>

namespace isaac::lan {
class DatagramHost;
void refreshPeerTimeout(ENetPeer& peer);
inline constexpr std::size_t maxSocketQueueBytes = 262144;
struct OutgoingPacket {
    std::vector<std::uint8_t> bytes;
    std::shared_ptr<const ReliableTransfer> transfer;
};
struct WorldGeneration {
    std::uint32_t revision = 0, epoch = 0;
    bool operator==(const WorldGeneration&) const = default;
};
struct WorldPublication {
    WorldGeneration generation;
    WorldState value;
};
struct NetworkSample {
    const char* name;
    double milliseconds;
};
struct WorldObservation {
    std::atomic<std::size_t> cached{0}, flightBytes{0}, flightStates{0}, worldBytes{0};
    std::atomic<std::uint64_t> oldestMs{0}, snapshots{0}, deltas{0}, raw{0}, wire{0}, full{0},
        compared{0};
};
// Main-thread producer / network-thread consumer for outgoing, reversed for
// incoming. Socket state and queue counters are observations, never ownership.
struct ConnectionPipe {
    enum State { connecting, connected, closed, failed };
    std::shared_ptr<DatagramHost> datagrams;
    std::optional<ENetAddress> address;
    std::uint64_t remoteAccount = 0; // Authenticated by the platform transport.
    BuildIdentity build;             // Immutable after publication to the network worker.
    SpscQueue<OutgoingPacket, 128> outgoing;
    IncomingQueue incoming;
    SpscQueue<NetworkSample, 64> samples;
    SpscQueue<WorldTransfer::Trace, 8> traces;
    LatestMailbox<WorldPublication> publication;
    LatestMailbox<WorldDetail> detail;
    LatestMailbox<WorldMotion> motion;
    std::atomic<WorldGeneration> generation{};
    std::atomic<std::uint64_t> coalescedInputs{0};
    std::atomic<int> minimumLatency{-1};
    std::atomic<bool> captureRequested{true};
    std::atomic<bool> motionRequested{false};
    std::atomic<WorldCaptureBudget> captureBudget{};
    WorldObservation world;
    std::atomic<State> state;
    std::atomic<bool> closing{false}, answerPing{false};
    std::atomic<std::size_t> queued{0}, receiveCapacity{0};
    std::atomic<std::size_t> checkpointSent{0}, bulkBytes{0};
    std::string error; // Written once, published by terminal state release.
    std::optional<CompatibilityFailure> compatibilityFailure; // Published with failed state.
    explicit ConnectionPipe(bool pending) : state(pending ? connecting : connected) {}
};
struct ListenerPipe {
    std::shared_ptr<DatagramHost> datagrams;
    std::uint16_t port = 0;
    BuildIdentity build;
    SpscQueue<std::shared_ptr<ConnectionPipe>, maxPlayers - 1> accepted;
    std::atomic<bool> closing{false}, failed{false};
};
// One event-driven owner for ENet endpoints and realtime byte processing.
class NetworkIo {
    WakeEvent wake;
    SpscQueue<std::shared_ptr<ConnectionPipe>, 8> additions;
    SpscQueue<std::shared_ptr<ListenerPipe>, 2> listeners;
    std::atomic<bool> stopping{false};
    std::atomic<bool> failed{false};
    std::string failure;
    HANDLE thread = nullptr;
    static DWORD WINAPI run(void* self);
    void runDatagrams();

  public:
    NetworkIo();
    ~NetworkIo();
    NetworkIo(const NetworkIo&) = delete;
    void stop() {
        stopping.store(true, std::memory_order_release);
        wake.signal();
    }
    bool finished() const {
        return WaitForSingleObject(thread, 0) == WAIT_OBJECT_0;
    }
    void check() const {
        if (failed.load(std::memory_order_acquire))
            throw std::runtime_error(failure);
    }
    std::shared_ptr<ConnectionPipe> connectDatagram(const ENetAddress& address,
                                                    const BuildIdentity& build,
                                                    std::shared_ptr<DatagramRoute> route = {});
    std::shared_ptr<ListenerPipe> listenDatagram(std::uint16_t port, const BuildIdentity& build,
                                                 std::shared_ptr<DatagramRoute> route = {});
    void signal() {
        wake.signal();
    }
};
} // namespace isaac::lan
