#include "net/network_io.h"
#include "net/datagram_protocol.h"
#include "net/message_receiver.h"
#include "net/messages.h"
#include "net/wire_codec.h"
#include "net/world_dependencies.h"
#include "net/world_shards.h"
#include "net/world_redundancy.h"
#include "net/world_emission.h"
#include <enet/enet.h>
#include <algorithm>
#include <bit>
#include <map>

namespace isaac::lan {
namespace {
using Clock = std::chrono::steady_clock;
using namespace datagram;
constexpr std::size_t maxDatagramMessage = maxWorldSize + 128;
constexpr auto closeGrace = std::chrono::seconds(2);
constexpr auto compatibilityTimeout = std::chrono::seconds(5);
constexpr enet_uint32 pingIntervalMs = 250;
struct PacketAccount {
    std::shared_ptr<ConnectionPipe> pipe;
    std::size_t bytes;
    std::shared_ptr<std::atomic<bool>> completed;
};
void ENET_CALLBACK releasePacket(ENetPacket* packet) {
    auto* account = static_cast<PacketAccount*>(packet->userData);
    if (account->pipe)
        account->pipe->queued.fetch_sub(account->bytes, std::memory_order_acq_rel);
    if (account->completed)
        account->completed->store(true, std::memory_order_release);
    delete account;
}
// ENet orders a generation fence behind earlier reliable commands. A small
// command lost in a blackout can have seconds of backoff left even while
// later packets are being acknowledged. Only advance the queue head's timer;
// ENet keeps ownership, ordering, attempt counts and disconnect decisions.
void retryBlockedControl(ENetPeer& peer, enet_uint32 now) {
    if (enet_list_empty(&peer.sentReliableCommands))
        return;
    auto& head =
        *reinterpret_cast<ENetOutgoingCommand*>(enet_list_front(&peer.sentReliableCommands));
    if (head.sendAttempts < 2 || head.sendAttempts > std::bit_width(peer.timeoutLimit))
        return;
    const auto command = head.command.header.command & ENET_PROTOCOL_COMMAND_MASK;
    const bool control = head.command.header.channelID == reliableChannel &&
                         command == ENET_PROTOCOL_COMMAND_SEND_RELIABLE;
    // ENet checks every channel's deadlines only when the head timer fires.
    // Its own backed-off ping can also hold up later reliable traffic.
    const bool blockingPing =
        command == ENET_PROTOCOL_COMMAND_PING &&
        enet_list_next(&head.outgoingCommandList) != enet_list_end(&peer.sentReliableCommands);
    if (!control && !blockingPing)
        return;
    // Preserve at least ENet's current RTO and a half-second of spacing.
    // The ACK must postdate this attempt by a full measured round trip.
    const auto retry = std::max<enet_uint32>(ENET_PEER_DEFAULT_ROUND_TRIP_TIME,
                                             peer.roundTripTime + 4 * peer.roundTripTimeVariance);
    const auto age = now - head.sentTime;
    if (age < retry || age >= head.roundTripTimeout ||
        now - peer.lastReceiveTime + peer.roundTripTime > age)
        return;
    head.roundTripTimeout = retry;
    peer.nextTimeout = head.sentTime + retry;
}
} // namespace

// ENet measures a timed-out command from its own last attempt, even
// when newer ACKs prove the round trip still works. Allow one more
// exponential retry on a live path without extending the hard deadline.
void refreshPeerTimeout(ENetPeer& peer) {
    constexpr enet_uint32 freshAckMs = 4 * pingIntervalMs;
    const auto now = enet_time_get();
    const bool active = peer.lastReceiveTime && now - peer.lastReceiveTime < freshAckMs;
    if (active)
        retryBlockedControl(peer, now);
    const enet_uint32 minimum = active ? 2 * ENET_PEER_TIMEOUT_MINIMUM : ENET_PEER_TIMEOUT_MINIMUM;
    if (peer.timeoutMinimum != minimum)
        enet_peer_timeout(&peer, ENET_PEER_TIMEOUT_LIMIT, minimum, ENET_PEER_TIMEOUT_MAXIMUM);
}

class DatagramHost {
  public:
    std::shared_ptr<DatagramRoute> route;
    static int send(void* ctx, const ENetAddress* address, const ENetBuffer* buffers,
                    size_t count) {
        std::array<std::uint8_t, mtu> packet;
        size_t length = 0;
        for (size_t i = 0; i < count; ++i) {
            if (buffers[i].dataLength > packet.size() - length)
                return -1;
            std::memcpy(packet.data() + length, buffers[i].data, buffers[i].dataLength);
            length += buffers[i].dataLength;
        }
        return static_cast<DatagramRoute*>(ctx)->send(addressAccount(*address),
                                                      {packet.data(), length});
    }
    static int receive(void* ctx, ENetAddress* address, ENetBuffer* buffer) {
        std::uint64_t source = 0;
        int n = static_cast<DatagramRoute*>(ctx)->receive(
            source, {static_cast<std::uint8_t*>(buffer->data), buffer->dataLength});
        if (n > 0 && !source)
            return -2;
        if (n > 0)
            *address = accountAddress(source);
        return n;
    }
    ENetHost* handle = nullptr;
    WSAEVENT event = WSA_INVALID_EVENT;
    explicit DatagramHost(std::optional<std::uint16_t> port, enet_uint16 family,
                          std::shared_ptr<DatagramRoute> carrier)
        : route(std::move(carrier)) {
        if (enet_initialize())
            throw std::runtime_error("Cannot initialize UDP transport");
        ENetAddress address{};
        address.port = port.value_or(0);
        address.family = family;
        const ENetDatagramIO io{route.get(), send, receive};
        handle = enet_host_create_with_io(&address, maxPlayers + 1, channelCount, 0, 0,
                                          route ? &io : nullptr);
        if (!route && !handle && port && family == ENET_ADDRESS_IPV6 &&
            (WSAGetLastError() == WSAEAFNOSUPPORT || WSAGetLastError() == WSAEPROTONOSUPPORT)) {
            // IPv6 can be disabled system-wide; keep IPv4 hosting available.
            address.family = ENET_ADDRESS_IPV4;
            handle = enet_host_create(&address, maxPlayers + 1, channelCount, 0, 0);
        }
        if (handle) {
            // Fragment below common tunnel/path MTUs; never rely on IP fragmentation.
            // ENet appends the checksum after its packet-size budget, including
            // packets that aggregate ACKs with data. Reserve those four bytes.
            handle->mtu = mtu - sizeof(enet_uint32);
            handle->maximumPacketSize = maxDatagramMessage;
            handle->maximumWaitingData = 4 * maxWorldSize;
            handle->checksum = enet_crc32;
            if (!route)
                event = WSACreateEvent();
        }
        if (!handle || (!route && (event == WSA_INVALID_EVENT ||
                                   WSAEventSelect(handle->socket, event, FD_READ | FD_WRITE)))) {
            if (handle)
                enet_host_destroy(handle);
            if (event != WSA_INVALID_EVENT)
                WSACloseEvent(event);
            enet_deinitialize();
            throw std::runtime_error("Cannot bind UDP transport");
        }
    }
    ~DatagramHost() {
        enet_host_destroy(handle);
        if (event != WSA_INVALID_EVENT)
            WSACloseEvent(event);
        enet_deinitialize();
    }
};

namespace {
struct DatagramConnection {
    ENetPeer* peer;
    std::shared_ptr<ConnectionPipe> pipe;
    bool authority;
    bool compatible = false, rejected = false;
    std::optional<Clock::time_point> handshakeAt;
    WorldGeneration generation{};
    std::uint32_t fence = 0;
    WorldTransfer world;
    WorldDependencies dependencies;
    WorldShards shards;
    WorldRedundancy redundancy;
    Clock::time_point qualityAt{};
    std::deque<std::vector<std::uint8_t>> outgoingShards;
    WorldEmission emission;
    std::size_t outgoingShardBytes = 0;
    std::uint32_t outgoingTick = 0;
    Envelope outgoingKind = Envelope::shard;
    std::optional<WorldState> publication;
    std::optional<WorldDetail> detail;
    std::optional<std::uint32_t> lastDetail, lastMotion;
    StateCompression detailCodec{maxWorldDetail};
    std::uint64_t deliveredBytes = 0;

    std::vector<std::uint8_t> currentDependency, sentDependency, receivedDependency;
    std::uint32_t dependencyRevision = 0, sentDependencyRevision = 0,
                  receivedDependencyRevision = 0;
    std::size_t dependencyBytes = 0;
    std::uint64_t dependencyRaw = 0, dependencyWire = 0, dependencyFull = 0, redundancyWire = 0;
    std::shared_ptr<std::atomic<bool>> dependencyComplete =
        std::make_shared<std::atomic<bool>>(true);
    ReliableReceiver reliable;
    struct Bulk {
        std::shared_ptr<const ReliableTransfer> transfer;
        std::size_t offset = 0;
        bool started = false;
    };
    std::deque<Bulk> bulk;
    std::optional<std::vector<std::uint8_t>> latestReceipt;
    AppliedReceiptTimer receiptTimer;
    std::optional<Clock::time_point> closingAt;
    std::shared_ptr<std::atomic<bool>> recoveryComplete = std::make_shared<std::atomic<bool>>(true);
    Clock::time_point recoveryAt{};
    DatagramConnection(ENetPeer* value, std::shared_ptr<ConnectionPipe> connection, bool host)
        : peer(value), pipe(std::move(connection)), authority(host) {
        // Keep ENet's normal handshake and silent-peer deadlines.
        enet_peer_timeout(peer, ENET_PEER_TIMEOUT_LIMIT, ENET_PEER_TIMEOUT_MINIMUM,
                          ENET_PEER_TIMEOUT_MAXIMUM);
        enet_peer_ping_interval(peer, pingIntervalMs);
    }
    ~DatagramConnection() {
        // Releasing packets also releases their queue accounting.
        enet_peer_reset(peer);
    }
    void beginCompatibility() {
        handshakeAt = Clock::now();
        const auto bytes = compatibilityPacket(pipe->build);
        auto* packet = enet_packet_create(bytes.data(), bytes.size(), ENET_PACKET_FLAG_RELIABLE);
        if (!packet)
            throw std::runtime_error("Cannot allocate compatibility packet");
        if (enet_peer_send(peer, reliableChannel, packet)) {
            enet_packet_destroy(packet);
            throw std::runtime_error("Cannot send compatibility packet");
        }
    }
    void rejectCompatibility(CompatibilityFailure failure) {
        if (rejected)
            return;
        rejected = true;
        closingAt = Clock::now();
        pipe->error = failure.message();
        pipe->compatibilityFailure = std::move(failure);
        pipe->state.store(ConnectionPipe::failed, std::memory_order_release);
    }
    void unavailable() {
        rejectCompatibility({CompatibilityIssue::unavailable, pipe->build.version, {}});
    }
    void deliver(IncomingPacket packet) {
        if (!pipe->incoming.push(std::move(packet)))
            throw std::runtime_error("Connection receive queue limit exceeded");
    }
    void send(std::span<const std::uint8_t> bytes, enet_uint8 channel, Envelope kind,
              std::size_t accounted = 0, std::shared_ptr<std::atomic<bool>> completed = nullptr,
              bool unordered = false) {
        Writer envelope(static_cast<Message>(kind), 1 + sizeof(fence) + bytes.size());
        envelope.u32(fence);
        envelope.bytes.insert(envelope.bytes.end(), bytes.begin(), bytes.end());
        auto* packet = enet_packet_create(
            envelope.bytes.data(), envelope.bytes.size(),
            channel == reliableChannel || channel == recoveryChannel ? ENET_PACKET_FLAG_RELIABLE
            : kind == Envelope::shard || unordered                   ? ENET_PACKET_FLAG_UNSEQUENCED
                                                   : ENET_PACKET_FLAG_UNRELIABLE_FRAGMENT);
        if (!packet)
            throw std::runtime_error("Cannot allocate UDP packet");
        if (accounted || completed || channel == recoveryChannel) {
            packet->userData =
                new PacketAccount{accounted ? pipe : nullptr, accounted,
                                  channel == recoveryChannel ? recoveryComplete : completed};
            packet->freeCallback = releasePacket;
        }
        if (enet_peer_send(peer, channel, packet)) {
            enet_packet_destroy(packet);
            throw std::runtime_error("UDP send failed");
        }
    }
    void message(std::vector<std::uint8_t> bytes, StateCompression& codec,
                 std::size_t accounted = 0) {
        const auto type = static_cast<Message>(bytes.at(0));
        const auto channel =
            type == Message::input || type == Message::applied ? inputChannel : reliableChannel;
        // Receipts and held inputs advance independently. Sharing ENet's
        // unreliable sequence would let a newer input discard a delayed
        // receipt (or vice versa). Receipts are cumulative and already checked
        // against the generation and acknowledged world tick.
        send(encodeWire(std::move(bytes), codec), channel, Envelope::message, accounted, nullptr,
             type == Message::applied);
    }
    void synchronizeSender() {
        const auto requested = pipe->generation.load(std::memory_order_acquire);
        if (requested == generation)
            return;
        generation = requested;
        pipe->incoming.invalidate();
        world.resetSender();
        redundancy = {};
        pipe->captureBudget.store({}, std::memory_order_relaxed);
        pipe->motionRequested.store(false, std::memory_order_release);
        world.epoch(generation.epoch);
        publication.reset();
        detail.reset();
        latestReceipt.reset();
        receiptTimer = {};
        outgoingShards.clear();
        emission = {};
        outgoingShardBytes = 0;
        currentDependency.clear();
        sentDependency.clear();
        dependencyRevision = sentDependencyRevision = 0;
        dependencyBytes = 0;
        dependencyComplete = std::make_shared<std::atomic<bool>>(true);
        if (authority) {
            ++fence;
            send({}, reliableChannel, Envelope::fence);
        }
    }
    void receive(std::span<const std::uint8_t> packet, enet_uint8 channel, StateCompression& codec,
                 StateCompression& worldCodec) {
        world.observeLatency(peer->lastReceiveTime ? static_cast<int>(peer->roundTripTime) : -1);
        if (rejected)
            return;
        if (!compatible) {
            // Never decode gameplay, compressed bytes or bulk transfers until
            // both peers have presented the same version, build and protocol.
            if (channel != reliableChannel) {
                unavailable();
                return;
            }
            BuildIdentity remote;
            try {
                remote = readCompatibility(packet);
            } catch (const std::exception&) {
                unavailable();
                return;
            }
            if (auto failure = checkCompatibility(pipe->build, remote))
                rejectCompatibility(std::move(*failure));
            else {
                compatible = true;
                pipe->state.store(ConnectionPipe::connected, std::memory_order_release);
            }
            return;
        }
        Reader envelope(packet);
        const auto kind = static_cast<Envelope>(envelope.u8());
        const auto context = envelope.u32();
        if (kind == Envelope::fence) {
            envelope.finish();
            if (channel != reliableChannel || authority || context <= fence)
                throw std::runtime_error("Invalid UDP generation fence");
            fence = context;
            lastDetail.reset();
            lastMotion.reset();
            pipe->motion.take();
            deliveredBytes = 0;
            pipe->detail.take();
            pipe->incoming.invalidate();
            world.resetReceiver();
            dependencies.reset();
            receivedDependency.clear();
            receivedDependencyRevision = 0;
            shards.reset();
            latestReceipt.reset();
            receiptTimer = {};
            return;
        }
        if (packet.size() <= 5)
            throw std::runtime_error("Empty UDP message");
        // A newer snapshot can overtake its reliable floor commit. Drop it;
        // the following publication recovers after the fence is delivered.
        if (channel != reliableChannel && context != fence)
            return;
        IncomingPacket incoming;
        if (kind == Envelope::world || kind == Envelope::shard) {
            if ((channel != worldChannel && channel != recoveryChannel) || authority)
                throw std::runtime_error("Invalid UDP world channel");
            deliveredBytes += datagramCost(packet.size() - 5);
            std::optional<std::vector<std::uint8_t>> restored;
            auto payload = packet.subspan(5);
            if (kind == Envelope::shard) {
                if (channel != worldChannel)
                    throw std::runtime_error("Invalid UDP shard channel");
                restored = shards.receive(payload);
                if (!restored)
                    return;
                payload = *restored;
            }
            Reader r(payload);
            if (static_cast<Message>(r.u8()) != Message::world)
                throw std::runtime_error("Invalid UDP world message");
            incoming.world = world.receive(r, worldCodec);
            if (incoming.world) {
                shards.decoded(incoming.world->tick);
                incoming.world->queuedAt = Clock::now();
                Writer receipt(Message::world);
                receipt.u32(incoming.world->tick);
                receipt.u64(deliveredBytes);
                receipt.u64(std::chrono::duration_cast<std::chrono::milliseconds>(
                                Clock::now().time_since_epoch())
                                .count());
                send(std::span(receipt.bytes).subspan(1), inputChannel, Envelope::delivered, 0,
                     nullptr, true);
                pipe->samples.push({"decompress", world.expandMs});
                incoming.world = dependencies.receive(std::move(*incoming.world));
            }
        } else if (kind == Envelope::incomplete) {
            if (channel != inputChannel || !authority)
                throw std::runtime_error("Invalid incomplete view channel");
            const auto tick = envelope.u32();
            envelope.finish();
            if (world.incomplete(tick))
                reconsiderCapture();
            return;
        } else if (kind == Envelope::delivered) {
            if (channel != inputChannel || !authority)
                throw std::runtime_error("Invalid transport receipt channel");
            const auto tick = envelope.u32();
            const auto bytes = envelope.u64(), milliseconds = envelope.u64();
            envelope.finish();
            if (const auto elapsed = world.delivered(tick, bytes, milliseconds)) {
                pipe->samples.push({"world.receipt_rtt", *elapsed});
                reconsiderCapture();
            }
            return;
        } else if (kind == Envelope::motion) {
            if (channel != detailChannel || authority)
                throw std::runtime_error("Invalid motion channel");
            deliveredBytes += datagramCost(packet.size() - 5);
            const auto tick = envelope.u32(), sequence = envelope.u32();
            const auto connected = envelope.u8();
            const auto cadence = InputCadence::decode(envelope.u8());
            if (!(connected & 1) || connected > allPlayersMask)
                throw std::runtime_error("Invalid motion header");
            const auto bytes = envelope.blobView(maxWorldMotion);
            envelope.finish();
            if (!bytes.empty() && (!lastMotion || tick > *lastMotion)) {
                pipe->motion.publish(
                    std::make_unique<WorldMotion>(WorldMotion{fence,
                                                              tick,
                                                              sequence,
                                                              connected,
                                                              cadence,
                                                              {bytes.begin(), bytes.end()},
                                                              Clock::now()}));
                lastMotion = tick;
            }
            return;
        } else if (kind == Envelope::detail) {
            if (channel != detailChannel || authority)
                throw std::runtime_error("Invalid world detail channel");
            deliveredBytes += datagramCost(packet.size() - 5);
            const auto tick = envelope.u32();
            const auto packed = envelope.blobView(maxWorldDetail + StateCompression::headerSize);
            envelope.finish();
            if (!lastDetail || tick > *lastDetail) {
                auto bytes = detailCodec.expand(packed);
                pipe->detail.publish(
                    std::make_unique<WorldDetail>(WorldDetail{fence, tick, std::move(bytes)}));
                lastDetail = tick;
            }
            return;
        } else if (kind == Envelope::quality) {
            if (channel != inputChannel || !authority)
                throw std::runtime_error("Invalid shard quality channel");
            WorldShards::Quality value{envelope.u32(), envelope.u32(), envelope.u32()};
            envelope.finish();
            redundancy.observe(value, Clock::now());
            return;
        } else if (kind == Envelope::dependency) {
            if (channel != reliableChannel || authority || context != fence)
                throw std::runtime_error("Invalid UDP dependency channel");
            Reader r(packet.subspan(5));
            const auto revision = r.u32();
            const auto bytes = r.blobView(maxWorldSize + StateCompression::headerSize);
            r.finish();
            if (revision <= receivedDependencyRevision)
                throw std::runtime_error("Invalid reliable dependency revision");
            // The reliable prefix chain is independent of inline copies that
            // can overtake it. Coalescing may skip intermediate revisions.
            receivedDependency = worldCodec.expand(
                bytes, !bytes.empty() && bytes.front() == StateCompression::Mode::zstdPrefix
                           ? std::span<const std::uint8_t>(receivedDependency)
                           : std::span<const std::uint8_t>{});
            receivedDependencyRevision = revision;
            incoming.world = dependencies.receive(revision, receivedDependency);
        } else if (kind == Envelope::message) {
            auto bytes = decodeWire(packet.subspan(5), codec);
            const auto type = static_cast<Message>(bytes.at(0));
            const bool realtime = type == Message::input || type == Message::applied;
            if (realtime != (channel == inputChannel) ||
                (channel != inputChannel && channel != reliableChannel))
                throw std::runtime_error("Invalid UDP message channel");
            // Events keep their ordinal across floors. Deliver reliable gaps;
            // the session expires their original room/epoch before consumption.
            if (type == Message::applied && context != fence)
                return;
            if (type == Message::world)
                throw std::runtime_error("Invalid UDP world envelope");
            if (type == Message::start || type == Message::restart || type == Message::ending ||
                type == Message::returnLobby || type == Message::finish)
                pipe->incoming.invalidate();
            incoming = receiveMessage(std::move(bytes), world, reliable, pipe->answerPing.load(),
                                      [&](Writer pong) { message(std::move(pong.bytes), codec); });
            if (authority && realtime) {
                if (type == Message::input)
                    world.observeInput(Clock::now());
                reconsiderCapture();
            }
        } else
            throw std::runtime_error("Invalid UDP envelope");
        if (incoming.world)
            incoming.world->fence = fence;
        deliver(std::move(incoming));
    }
    void updateCaptureRequest(std::size_t queued, std::size_t dependencyQueued) {
        // Request game-thread work only when it can feed the bounded sender.
        // A stale unfinished emission may request one fresh replacement; its
        // protected replacement must finish before another capture is requested.
        const auto now = Clock::now();
        const bool refresh =
            !outgoingShards.empty() && emission.refreshDue(world.bytesPerSecond(), now);
        const bool open = !closingAt && bulk.empty() && !publication &&
                          queued - std::min(queued, dependencyQueued) < bulkChunkSize;
        const bool full =
            open &&
            (world.hasBaseline() ||
             (recoveryComplete->load() && now - recoveryAt >= WorldTransfer::lostStateAge)) &&
            world.canCapture(pipe->minimumLatency.load(), refresh, now) &&
            (outgoingShards.empty() || emission.finishing(world.bytesPerSecond()) || refresh);
        pipe->captureRequested.store(full, std::memory_order_release);
        // These permissions are independent. A receipt may open the full
        // slot while another guest is being captured, too late to revisit
        // this guest in the full pass. Keep its affordable fallback alive.
        pipe->motionRequested.store(
            authority && open && outgoingShards.empty() &&
                world.motionDue(datagramCost(WorldMotion::header + maxWorldMotion), now),
            std::memory_order_release);
    }
    void sendMotion(std::size_t queued) {
        auto sample = pipe->motion.take();
        if (!sample || sample->fence != generation.revision || sample->tick <= world.trace.tick ||
            closingAt || !outgoingShards.empty() || !bulk.empty() || publication ||
            !pipe->publication.empty() || queued >= bulkChunkSize)
            return;
        const auto now = Clock::now();
        const auto wire = datagramCost(WorldMotion::header + sample->bytes.size());
        if (now - sample->queuedAt >= WorldMotion::lifetime || !world.motionDue(wire, now))
            return;
        Writer message(Message::world, 1 + WorldMotion::header + sample->bytes.size());
        message.u32(sample->tick);
        message.u32(sample->inputSequence);
        message.u8(sample->connected);
        message.u8(sample->inputCadence.encode());
        message.blob(sample->bytes);
        world.accountMotion(wire, now);
        send(std::span(message.bytes).subspan(1), detailChannel, Envelope::motion, 0, nullptr,
             true);
    }
    void reconsiderCapture() {
        // service() runs before ENet dispatch. A receipt or returning input can
        // open the window just before a game tick. Do not wait for another
        // service timeout or bypass a generation change to publish that fact.
        if (!pipe->captureRequested.load(std::memory_order_relaxed) &&
            generation == pipe->generation.load(std::memory_order_acquire))
            updateCaptureRequest(pipe->queued.load(),
                                 dependencyComplete->load() ? 0 : dependencyBytes);
    }
    void observe() {
        pipe->world.cached.store(world.cachedBytes() + dependencies.cachedBytes() +
                                 currentDependency.capacity() + sentDependency.capacity() +
                                 receivedDependency.capacity() + shards.buffered());
        pipe->world.flightBytes.store(world.inFlightBytes());
        pipe->world.flightStates.store(world.inFlightStates());
        pipe->world.worldBytes.store(world.worldBytes() + outgoingShardBytes);
        pipe->world.oldestMs.store(world.oldestMs());
        pipe->world.snapshots.store(world.totals.snapshots);
        pipe->world.deltas.store(world.totals.deltas);
        pipe->world.raw.store(world.totals.raw + dependencyRaw);
        pipe->world.wire.store(world.totals.wire + dependencyWire + redundancyWire);
        pipe->world.full.store(world.totals.full + dependencyFull);
        pipe->world.compared.store(world.totals.compared + dependencyWire);
        pipe->receiveCapacity.store(peer->totalWaitingData + pipe->incoming.queuedBytes());
    }
    std::size_t datagramCost(std::size_t bytes) const {
        constexpr std::size_t udpHeader = 8, envelopeHeader = 5;
        return bytes + envelopeHeader + sizeof(ENetProtocolSendUnsequenced) +
               sizeof(ENetProtocolHeader) + sizeof(enet_uint32) + udpHeader +
               datagramHeaderBytes(peer->address);
    }
    bool service(StateCompression& codec, StateCompression& worldCodec,
                 core::record_delta::RowCache* cache) {
        if (pipe->closing.load() && !closingAt)
            closingAt = Clock::now();
        if (!compatible) {
            if (!rejected && handshakeAt && Clock::now() - *handshakeAt >= compatibilityTimeout)
                unavailable();
            // Drain our reliable identity before disconnecting so the other
            // endpoint can report both versions even when we reject first.
            if (closingAt) {
                if (peer->state == ENET_PEER_STATE_CONNECTED)
                    enet_peer_disconnect_later(peer, 0);
                return Clock::now() - *closingAt < closeGrace &&
                       peer->state != ENET_PEER_STATE_DISCONNECTED;
            }
            return true;
        }
        refreshPeerTimeout(*peer);
        synchronizeSender();
        std::optional<std::vector<std::uint8_t>> input;
        bool receiptChanged = false;
        while (auto packet = pipe->outgoing.pop()) {
            if (packet->transfer) {
                if (bulk.size() >= 4)
                    throw std::runtime_error("Reliable transaction queue limit exceeded");
                pipe->bulkBytes.fetch_add(packet->transfer->size());
                bulk.push_back({std::move(packet->transfer)});
                continue;
            }
            auto bytes = std::move(packet->bytes);
            const auto type = static_cast<Message>(bytes.at(0));
            const auto accounted = bytes.size();
            if (type == Message::applied) {
                pipe->queued.fetch_sub(accounted);
                latestReceipt = std::move(bytes);
                receiptChanged = true;
            } else if (type == Message::input) {
                pipe->queued.fetch_sub(accounted);
                if (input)
                    pipe->coalescedInputs.fetch_add(1);
                input = std::move(bytes);
            } else {
                if (type == Message::ending || type == Message::finish || type == Message::error ||
                    type == Message::restart || type == Message::goodbye) {
                    bulk.clear();
                    pipe->bulkBytes.store(0);
                }
                message(std::move(bytes), codec, accounted);
            }
        }
        if (input)
            message(std::move(*input), codec);
        constexpr auto qualityInterval = WorldRedundancy::feedbackInterval;
        if (!authority && !closingAt) {
            if (const auto tick = shards.incomplete(Clock::now())) {
                Writer report(Message::world);
                report.u32(*tick);
                send(std::span(report.bytes).subspan(1), inputChannel, Envelope::incomplete, 0,
                     nullptr, true);
            }
        }
        if (!authority && !closingAt && (shards.quality.completed || shards.quality.discarded) &&
            Clock::now() - qualityAt >= qualityInterval) {
            Writer quality(Message::world);
            quality.u32(shards.quality.completed);
            quality.u32(shards.quality.repaired);
            quality.u32(shards.quality.discarded);
            send(std::span(quality.bytes).subspan(1), inputChannel, Envelope::quality, 0, nullptr,
                 true);
            qualityAt = Clock::now();
        }
        if (world.oldestMs() >= WorldTransfer::lostStateAge.count())
            redundancy.penalize(Clock::now());
        // A receipt is cumulative latest-state feedback, not a transaction.
        // Ordered retransmission here would stall the UDP publication window
        // behind an old missing ACK. Repeat the newest receipt so a lost final
        // ACK also recovers without waiting for a new view.
        if (!closingAt && latestReceipt && receiptTimer.send(receiptChanged, Clock::now()))
            message(*latestReceipt, codec);
        if (auto latest = pipe->publication.take()) {
            synchronizeSender();
            if (latest->generation == generation)
                publication = std::move(latest->value);
        }
        if (!closingAt && publication && bulk.empty()) {
            auto& value = *publication;
            if (!value.stable.empty()) {
                if (value.stable != currentDependency) {
                    if (++dependencyRevision == 0)
                        throw std::runtime_error("World dependency revision exhausted");
                    currentDependency = value.stable;
                }
                value.revision = dependencyRevision;
                // Bootstrap once through reliable delivery. Thereafter each
                // unacknowledged revision is self-contained in newer views;
                // loss of the ordered copy cannot freeze realtime state.
                if (!world.hasBaseline() || world.acknowledgedRevision() == dependencyRevision)
                    value.stable.clear();
            }
            detail.reset();
            if (!value.detail.empty())
                detail = WorldDetail{fence, value.tick, std::move(value.detail)};
            world.publish(std::move(value));
            publication.reset();
        }
        if (!closingAt && bulk.empty() && dependencyComplete->load() &&
            sentDependencyRevision != dependencyRevision) {
            Writer dependency(Message::world);
            dependency.u32(dependencyRevision);
            auto packed = worldCodec.compress(currentDependency);
            dependencyFull += packed.size();
            if (!sentDependency.empty()) {
                auto prefix = worldCodec.compress(currentDependency, sentDependency);
                if (prefix.size() < packed.size())
                    packed = std::move(prefix);
            }
            dependency.blob(packed);
            sentDependency = currentDependency;
            sentDependencyRevision = dependencyRevision;
            dependencyRaw += sentDependency.size();
            dependencyWire += dependency.bytes.size() - 1;
            dependencyBytes = dependency.bytes.size() + 1;
            pipe->queued.fetch_add(dependencyBytes);
            dependencyComplete->store(false);
            // Same reliable channel as the fence; at most one pending copy.
            send(std::span(dependency.bytes).subspan(1), reliableChannel, Envelope::dependency,
                 dependencyBytes, dependencyComplete);
        }
        for (unsigned part = 0;
             !closingAt && !bulk.empty() && part < 8 && pipe->queued.load() < 16384; ++part) {
            auto& current = bulk.front();
            const auto sendBulk = [&](std::vector<std::uint8_t> bytes) {
                const auto accounted = bytes.size();
                pipe->queued.fetch_add(accounted);
                message(std::move(bytes), codec, accounted);
            };
            if (!current.started && !current.transfer->header.empty())
                sendBulk(current.transfer->header);
            current.started = true;
            sendBulk(current.transfer->chunk(current.offset).bytes);
            current.offset += std::min(bulkChunkSize, current.transfer->size() - current.offset);
            if (current.transfer->checkpoint)
                pipe->checkpointSent.store(current.offset);
            if (current.offset == current.transfer->size()) {
                pipe->bulkBytes.fetch_sub(current.transfer->size());
                bulk.pop_front();
            }
        }
        // At most one reliable full recovery is retained until ENet finishes it.
        // Once a baseline exists, the independently bounded realtime window must
        // keep progressing even if that old recovery is still being retried.
        // Otherwise one large recovery can head-of-line block every newer view.
        // Removing the last bulk chunk from our deque only means it entered
        // ENet. Its accounted bytes remain until acknowledged; let that tail
        // drain before realtime traffic competes for the same path again.
        if (!outgoingShards.empty() &&
            emission.replace(world.newerThan(outgoingTick), world.bytesPerSecond(), Clock::now())) {
            world.abandon(outgoingTick);
            outgoingShards.clear();
            outgoingShardBytes = 0;
        }
        const auto queued = pipe->queued.load();
        const auto dependencyQueued = dependencyComplete->load() ? 0 : dependencyBytes;
        // Only a newly admitted view may advance a bounded group of
        // packets. Unsent tails and large views keep per-packet pacing.
        std::size_t initialBurst = 0;
        if (!closingAt && bulk.empty() && outgoingShards.empty() &&
            queued - std::min(queued, dependencyQueued) < bulkChunkSize &&
            // Without an application receipt every view is a full copy.
            // Bootstrap one reliable candidate and wait for its receipt, or
            // retry after the recovery interval if it crossed a generation fence.
            (world.hasBaseline() || (recoveryComplete->load() &&
                                     Clock::now() - recoveryAt >= WorldTransfer::lostStateAge))) {
            if (auto state =
                    world.next(worldCodec, pipe->minimumLatency.load(), Clock::now(), cache)) {
                // One complete recovery view may be retried on its own channel.
                // Large initial views must eventually establish a baseline even
                // when no unreliable fragmented copy survives. Other channels
                // can deliver independently, but share bandwidth and ENet's
                // reliable window. Stale decodes never replace newer state.
                const bool recovery = !world.trace.delta && recoveryComplete->load() &&
                                      Clock::now() - recoveryAt >= WorldTransfer::lostStateAge;
                if (recovery) {
                    recoveryComplete->store(false);
                    recoveryAt = Clock::now();
                    world.retainRecovery();
                }
                // ENet's unreliable fragments are sequenced: a newer view can
                // retire an incomplete older view before its delayed fragment
                // arrives. Use independent shards for every fragmented view,
                // including the common two/three-datagram deltas. Match ENet's
                // fragmentation budget, including our generation envelope.
                constexpr auto envelopeHeader = sizeof(std::uint8_t) + sizeof(std::uint32_t);
                const auto fragmentLimit =
                    peer->mtu - sizeof(ENetProtocolHeader) - sizeof(ENetProtocolSendFragment) -
                    (peer->host->checksum ? sizeof(enet_uint32) : 0) - envelopeHeader;
                const auto parity =
                    !recovery && state->bytes.size() > fragmentLimit
                        ? redundancy.selectParity(state->bytes.size(), world.bytesPerSecond(),
                                                  Clock::now())
                        : WorldShards::redundancy(state->bytes.size());
                const bool compact =
                    parity == 1 && redundancy.splitGroup(state->bytes.size(),
                                                         world.bytesPerSecond(), Clock::now());
                const auto shardCount =
                    WorldShards::packetCount(state->bytes.size(), parity, compact);
                if (!recovery && state->bytes.size() > fragmentLimit &&
                    shardCount <= ENET_PEER_UNSEQUENCED_WINDOW_SIZE) {
                    // ENet discards the previous 1024-sequence window as soon
                    // as a newer one arrives. A view must fit within one window;
                    // otherwise ordinary packet reordering can erase its first
                    // groups before the last groups finish.
                    const auto remaining =
                        std::size_t(ENET_PEER_UNSEQUENCED_WINDOW_SIZE) -
                        peer->outgoingUnsequencedGroup % ENET_PEER_UNSEQUENCED_WINDOW_SIZE;
                    if (shardCount >= remaining)
                        peer->outgoingUnsequencedGroup = static_cast<enet_uint16>(
                            peer->outgoingUnsequencedGroup + remaining - 1);
                    outgoingTick = world.trace.tick;
                    outgoingKind = Envelope::shard;
                    initialBurst = WorldShards::initialBurst(state->bytes.size(), compact);
                    std::size_t emitted = 0, wire = 0;
                    WorldShards::send(
                        world.trace.tick, state->bytes,
                        [&](std::span<const std::uint8_t> shard) {
                            emitted += shard.size();
                            wire += datagramCost(shard.size());
                            outgoingShards.emplace_back(shard.begin(), shard.end());
                            outgoingShardBytes += shard.size();
                        },
                        parity, compact);
                    redundancyWire += emitted - state->bytes.size();
                    world.accountWire(world.trace.tick, wire);
                    emission.begin(outgoingShardBytes, Clock::now());
                } else if (recovery || state->bytes.size() > fragmentLimit) {
                    // Reliable recovery (and exceptionally large ENet fragments)
                    // consumes path capacity before new realtime traffic resumes.
                    const auto fragments =
                        (state->bytes.size() + fragmentLimit - 1) / fragmentLimit;
                    const auto wire =
                        state->bytes.size() +
                        fragments * (datagramCost(0) + sizeof(ENetProtocolSendFragment));
                    world.accountWire(world.trace.tick, wire, WorldTransfer::Emission::reliable);
                    send(state->bytes, recovery ? recoveryChannel : worldChannel, Envelope::world);
                    world.transmitted(world.trace.tick);
                } else {
                    outgoingTick = world.trace.tick;
                    outgoingKind = Envelope::world;
                    const auto cost = datagramCost(state->bytes.size());
                    const bool protect = world.protectSingle(cost, Clock::now());
                    world.accountWire(outgoingTick, protect ? 2 * cost : cost,
                                      protect ? WorldTransfer::Emission::repeated
                                              : WorldTransfer::Emission::realTime);
                    if (protect) {
                        redundancyWire += state->bytes.size();
                        outgoingShardBytes += state->bytes.size();
                        outgoingShards.push_back(state->bytes);
                        initialBurst = 2;
                    }
                    outgoingShardBytes += state->bytes.size();
                    outgoingShards.push_back(std::move(state->bytes));
                    emission.begin(outgoingShardBytes, Clock::now());
                }
                pipe->samples.push({"world.send_wait", world.queueMs});
                pipe->samples.push({"compress", world.compressMs});
                pipe->samples.push({"delta.encode", world.prefixMs});
                if (world.trace.tick % 300 == 0)
                    pipe->traces.push(WorldTransfer::Trace(world.trace));
            }
        }
        // Bound each burst as well as total in-flight views. Large FEC frames
        // must not overflow a receiver's socket queue before its next poll.
        for (unsigned part = 0; !closingAt && bulk.empty() && !outgoingShards.empty() &&
                                part < WorldPacing::maximumBurstDatagrams;
             ++part) {
            auto& shard = outgoingShards.front();
            const bool repair = outgoingKind == Envelope::shard && WorldShards::isParity(shard);
            const auto cost = datagramCost(shard.size());
            if (!world.permitDatagram(cost, part < initialBurst))
                break;
            send(shard, worldChannel, outgoingKind);
            if (outgoingShards.size() > 1 &&
                (outgoingKind == Envelope::world || WorldShards::needsBoundary(shard.size())))
                enet_host_flush(peer->host);
            world.transmitted(outgoingTick, Clock::now(), repair ? cost : 0);
            outgoingShardBytes -= shard.size();
            emission.sent(shard.size());
            outgoingShards.pop_front();
        }
        if (authority && !pipe->motion.empty())
            sendMotion(queued);
        // Detail is replaceable and never holds a capture slot or gameplay receipt.
        // Admit it only after its own gameplay bytes and parity, within a small
        // fraction of one update's link budget. Otherwise leave the complete core alone.
        constexpr auto maximumDetailAge = std::chrono::milliseconds(150);
        const auto allowance = !closingAt && bulk.empty() && world.hasBaseline() &&
                                       world.oldestMs() < maximumDetailAge.count()
                                   ? redundancy.detailBudget(world.optionalBudget(), Clock::now())
                                   : 0;
        if (detail && outgoingShards.empty() && world.trace.tick == detail->tick) {
            if (detail->bytes.size() <= allowance) {
                auto packed = detailCodec.compress(detail->bytes);
                Writer refinement(Message::world);
                refinement.u32(detail->tick);
                refinement.blob(packed);
                const auto fragments =
                    (refinement.bytes.size() + WorldShards::shardSize - 1) / WorldShards::shardSize;
                const auto wire = refinement.bytes.size() +
                                  fragments * (datagramCost(0) + sizeof(ENetProtocolSendFragment));
                if (wire <= allowance) {
                    world.accountDetail(wire);
                    send(std::span(refinement.bytes).subspan(1), detailChannel, Envelope::detail);
                }
            }
            detail.reset();
        }
        pipe->captureBudget.store({static_cast<std::uint32_t>(std::min(maxWorldDetail, allowance)),
                                   world.compactVisuals()},
                                  std::memory_order_relaxed);
        observe();
        updateCaptureRequest(queued, dependencyQueued);
        if (closingAt) {
            if (peer->state == ENET_PEER_STATE_CONNECTED)
                enet_peer_disconnect_later(peer, 0);
            if (Clock::now() - *closingAt >= closeGrace) {
                pipe->state.store(ConnectionPipe::closed, std::memory_order_release);
                return false;
            }
        }
        return peer->state != ENET_PEER_STATE_DISCONNECTED;
    }
};
} // namespace

std::shared_ptr<ConnectionPipe> NetworkIo::connectDatagram(const ENetAddress& address,
                                                           const BuildIdentity& build,
                                                           std::shared_ptr<DatagramRoute> route) {
    if (!build.valid())
        throw std::runtime_error("Invalid local build identity");
    auto pipe = std::make_shared<ConnectionPipe>(true);
    pipe->build = build;
    pipe->address = address;
    pipe->datagrams =
        std::make_shared<DatagramHost>(std::nullopt, address.family, std::move(route));
    auto queued = pipe;
    if (!additions.push(std::move(queued)))
        throw std::runtime_error("Connection task queue limit exceeded");
    wake.signal();
    return pipe;
}
std::shared_ptr<ListenerPipe> NetworkIo::listenDatagram(std::uint16_t port,
                                                        const BuildIdentity& build,
                                                        std::shared_ptr<DatagramRoute> route) {
    if (!build.valid())
        throw std::runtime_error("Invalid local build identity");
    auto pipe = std::make_shared<ListenerPipe>();
    pipe->build = build;
    pipe->datagrams = std::make_shared<DatagramHost>(port, ENET_ADDRESS_IPV6, std::move(route));
    pipe->port = pipe->datagrams->handle->address.port;
    auto queued = pipe;
    if (!listeners.push(std::move(queued)))
        throw std::runtime_error("Listener task queue limit exceeded");
    wake.signal();
    return pipe;
}
void NetworkIo::runDatagrams() {
    try {
        struct Endpoint {
            std::shared_ptr<DatagramHost> host;
            std::shared_ptr<ListenerPipe> listener;
            std::map<ENetPeer*, std::unique_ptr<DatagramConnection>> connections;
            core::record_delta::RowCache rows{};
        };
        std::vector<Endpoint> endpoints;
        StateCompression worldCodec, messageCodec(maxLobbyMessageSize);
        for (;;) {
            while (auto value = listeners.pop())
                endpoints.push_back({(*value)->datagrams, *value, {}});
            while (auto value = additions.pop()) {
                auto pipe = *value;
                Endpoint endpoint{pipe->datagrams, {}, {}};
                auto* peer = enet_host_connect(endpoint.host->handle, &*pipe->address, channelCount,
                                               compatibilityConnectData);
                if (!peer)
                    throw std::runtime_error("Cannot connect UDP peer");
                endpoint.connections.emplace(
                    peer, std::make_unique<DatagramConnection>(peer, pipe, false));
                endpoints.push_back(std::move(endpoint));
            }
            for (auto endpoint = endpoints.begin(); endpoint != endpoints.end();) {
                auto& e = *endpoint;
                const bool closing = stopping.load() || (e.listener && e.listener->closing.load());
                WSANETWORKEVENTS events{};
                if (!e.host->route)
                    WSAEnumNetworkEvents(e.host->handle->socket, e.host->event, &events);
                for (auto it = e.connections.begin(); it != e.connections.end();) {
                    auto& connection = *it->second;
                    if (closing)
                        connection.pipe->closing.store(true);
                    bool alive = false;
                    try {
                        alive = connection.service(messageCodec, worldCodec,
                                                   e.connections.size() > 1 ? &e.rows : nullptr);
                    } catch (const std::exception& error) {
                        connection.pipe->error = error.what();
                        connection.pipe->state.store(ConnectionPipe::failed,
                                                     std::memory_order_release);
                    }
                    if (!alive)
                        it = e.connections.erase(it);
                    else
                        ++it;
                }
                ENetEvent event{};
                bool endpointFailed = false;
                for (unsigned count = 0; count < 256; ++count) {
                    const auto status = enet_host_service(e.host->handle, &event, 0);
                    if (status < 0) {
                        // An unreachable address must not stop the worker that
                        // will service the next DNS candidate.
                        for (const auto& [peer, connection] : e.connections) {
                            if (connection->rejected)
                                continue;
                            connection->pipe->error = "UDP service failed";
                            connection->pipe->state.store(ConnectionPipe::failed,
                                                          std::memory_order_release);
                        }
                        if (e.listener)
                            e.listener->failed.store(true, std::memory_order_release);
                        endpointFailed = true;
                        break;
                    }
                    if (!status)
                        break;
                    auto found = e.connections.find(event.peer);
                    if (event.type == ENET_EVENT_TYPE_CONNECT) {
                        // ENet's packet throttle can drop the entire queued
                        // unsequenced shard group when a single packet loses
                        // its lottery. Pace complete views in WorldTransfer;
                        // never randomly discard their parity/data locally.
                        // This call queues a command, so it follows the handshake.
                        enet_peer_throttle_configure(event.peer, 500, 4, 0);
                        if (found == e.connections.end()) {
                            if (closing || !e.listener || e.listener->accepted.full()) {
                                enet_peer_disconnect_now(event.peer, 0);
                                continue;
                            }
                            auto pipe = std::make_shared<ConnectionPipe>(true);
                            pipe->build = e.listener->build;
                            if (e.host->route)
                                pipe->remoteAccount = addressAccount(event.peer->address);
                            e.connections.emplace(event.peer, std::make_unique<DatagramConnection>(
                                                                  event.peer, pipe, true));
                            e.connections.at(event.peer)->beginCompatibility();
                            e.listener->accepted.push(std::move(pipe));
                        } else
                            found->second->beginCompatibility();
                    } else if (event.type == ENET_EVENT_TYPE_DISCONNECT) {
                        if (found != e.connections.end()) {
                            if (!found->second->compatible && found->second->handshakeAt)
                                found->second->unavailable();
                            else
                                found->second->pipe->state.store(ConnectionPipe::closed,
                                                                 std::memory_order_release);
                            e.connections.erase(found);
                        }
                    } else if (event.type == ENET_EVENT_TYPE_RECEIVE) {
                        if (found != e.connections.end()) {
                            try {
                                found->second->receive(
                                    {event.packet->data, event.packet->dataLength}, event.channelID,
                                    messageCodec, worldCodec);
                            } catch (const std::exception& error) {
                                found->second->pipe->error = error.what();
                                found->second->pipe->state.store(ConnectionPipe::failed,
                                                                 std::memory_order_release);
                                e.connections.erase(found);
                            }
                        }
                        enet_packet_destroy(event.packet);
                    }
                }
                if (!endpointFailed)
                    enet_host_flush(e.host->handle);
                if (endpointFailed || (e.connections.empty() && (closing || !e.listener)))
                    endpoint = endpoints.erase(endpoint);
                else
                    ++endpoint;
            }
            if (stopping.load() && endpoints.empty())
                break;
            std::vector<HANDLE> handles{wake.handle()};
            for (const auto& e : endpoints)
                if (!e.host->route)
                    handles.push_back(e.host->event);
            // ENet timers need service even without socket readiness. Main-thread
            // publication/input wakes this wait immediately.
            if (WaitForMultipleObjects(handles.size(), handles.data(), FALSE,
                                       WorldPacing::serviceInterval.count()) == WAIT_FAILED)
                throw std::runtime_error("UDP event wait failed");
        }
    } catch (const std::exception& error) {
        failure = error.what();
        failed.store(true, std::memory_order_release);
    }
}
} // namespace isaac::lan
