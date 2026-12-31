#pragma once
#include "net/datagram_protocol.h"
#include "net/protocol.h"
#include <chrono>
#include <map>

namespace isaac::lan {
// Independent MTU-sized shards. A second repair packet can protect the
// same group against two erasures without retransmitting an old view.
class WorldShards {
  public:
    using Clock = std::chrono::steady_clock;
    static constexpr std::size_t shardSize = 1024, dataShards = 8, parityShards = 2;
    static constexpr std::size_t maxSize = maxWorldSize + 128;
    static constexpr std::size_t maxBuffered = 4 * maxWorldSize, maxViews = 8;
    static constexpr std::size_t headerSize = 11, smallViewShards = 3;
    static constexpr std::uint16_t compactGroup = 0x8000;
    static_assert(maxSize / (shardSize * dataShards) < compactGroup);
    struct Quality {
        std::uint32_t completed = 0, repaired = 0, discarded = 0;
    } quality;

  private:
    static std::size_t dataCount(std::size_t bytes, bool compact) {
        // Spend one extra data packet to shorten the repair. Further splits
        // make decoding wait for more arrivals and increase the chance that
        // two erasures will defeat the single repair.
        const auto count = (bytes + shardSize - 1) / shardSize;
        return compact ? count + 1 : count;
    }
    // A partial group balances its data across the same number of packets.
    // Its parity only needs the longest data shard in this group.
    static std::size_t groupWidth(std::size_t size, std::size_t first, std::size_t count) {
        return std::min(shardSize, (size - first * shardSize + count - 1) / count);
    }
    struct Field {
        std::array<std::uint8_t, 512> exp{};
        std::array<unsigned, 256> log{};
        Field() {
            unsigned value = 1;
            for (unsigned i = 0; i < 255; ++i) {
                exp[i] = value;
                log[value] = i;
                value <<= 1;
                if (value & 256)
                    value ^= 0x11d;
            }
            for (unsigned i = 255; i < exp.size(); ++i)
                exp[i] = exp[i - 255];
        }
        std::uint8_t multiply(std::uint8_t a, std::uint8_t b) const {
            return a && b ? exp[log[a] + log[b]] : 0;
        }
        std::uint8_t divide(std::uint8_t a, std::uint8_t b) const {
            return a ? exp[log[a] + 255 - log[b]] : 0;
        }
    };
    static const Field& field() {
        static const Field result;
        return result;
    }
    struct Group {
        std::uint16_t present = 0;
        unsigned count = 0;
        bool complete = false;
        std::array<std::array<std::uint8_t, shardSize>, parityShards> parity{};
    };
    struct View {
        Clock::time_point progress{};
        bool reported = false;
        bool compact = false;
        std::size_t size = 0, remaining = 0;
        std::vector<std::uint8_t> bytes;
        std::vector<Group> groups;
        bool repaired = false;
        std::size_t memory() const {
            return bytes.capacity() + groups.capacity() * sizeof(Group);
        }
    };
    std::map<std::uint32_t, View> pending;
    std::optional<std::uint32_t> completed;
    Clock::time_point nextReport{};

  public:
    static bool canSplit(std::size_t bytes) {
        // Leave enough savings on the repair to pay for an extra datagram.
        constexpr auto minimumSize = datagram::mtu;
        return bytes >= minimumSize && smallView(bytes);
    }
    static bool needsBoundary(std::size_t bytes) {
        // Smaller pieces may be combined by ENet. Flush between adjacent
        // commands so one datagram loss never erases two pieces of a group.
        return bytes <= datagram::mtu / 2 + 1;
    }
    static bool smallView(std::size_t bytes) {
        return bytes <= smallViewShards * shardSize;
    }
    // A short view should be decodable in one service pass. Include its first
    // repair when it fits, so one erasure need not wait for the byte debt to
    // clear. The sender still charges every packet, including that repair.
    static std::size_t initialBurst(std::size_t bytes, bool compact = false) {
        constexpr std::size_t maxBurst = 4;
        const auto data = dataCount(bytes, compact);
        return compact ? data + 1 : data > maxBurst ? 0 : std::min(data + 1, maxBurst);
    }
    static bool isParity(std::span<const std::uint8_t> packet) {
        return packet.size() >= headerSize && packet[headerSize - 1] >= dataShards;
    }
    static std::size_t redundancy(std::size_t bytes, std::optional<std::size_t> requested = {}) {
        const auto normal = smallView(bytes) ? 1 : parityShards;
        return std::clamp(requested.value_or(normal), std::size_t(1), parityShards);
    }
    static std::size_t packetCount(std::size_t bytes, std::optional<std::size_t> limit = {},
                                   bool compact = false) {
        const auto shards = dataCount(bytes, compact);
        const auto groups = (shards + dataShards - 1) / dataShards;
        const auto parity = redundancy(bytes, limit);
        return shards + groups * parity - (parity > 1 && shards % dataShards == 1 ? 1 : 0);
    }
    std::size_t buffered() const {
        std::size_t result = 0;
        for (const auto& [id, view] : pending)
            result += view.memory();
        return result;
    }
    void reset() {
        pending.clear();
        completed.reset();
        nextReport = {};
        quality = {};
    }
    // A short group normally arrives in a single burst. Give reordered
    // pieces and repairs time to arrive and retain them for a late decode.
    std::optional<std::uint32_t> incomplete(Clock::time_point now) {
        constexpr auto reorderGrace = std::chrono::milliseconds(45);
        constexpr auto reportInterval = std::chrono::milliseconds(100);
        constexpr auto stale = std::chrono::milliseconds(250);
        if (pending.empty() || now < nextReport)
            return {};
        auto candidate = pending.rbegin();
        const auto& latest = candidate->second;
        if (latest.reported)
            return {};
        if (!smallView(latest.size)) {
            // A paced view can spend longer than the grace interval in
            // flight. Only the last repair of a single group proves the
            // sender has reached its tail. Never look behind a paced view.
            constexpr auto tail = 1u << (dataShards + parityShards - 1);
            if (latest.groups.size() != 1 || !(latest.groups.front().present & tail) ||
                now - latest.progress < reorderGrace)
                return {};
        } else if (now - latest.progress < reorderGrace) {
            // Seeing the first piece of the next burst need not hide a
            // preceding loss. Only cross one burst, and only when a repair
            // from its tail has arrived. A lone delayed data piece is not
            // evidence that the sender has finished a group.
            if (++candidate == pending.rend())
                return {};
            const auto& previous = candidate->second;
            if (previous.reported || !smallView(previous.size) ||
                !(previous.groups.front().present >> dataShards) ||
                now - previous.progress < reorderGrace)
                return {};
        }
        auto& [tick, view] = *candidate;
        if (now - view.progress >= stale)
            return {};
        view.reported = true;
        nextReport = now + reportInterval;
        return tick;
    }
    // A single-packet or reliable decode can supersede a partial shard group.
    void decoded(std::uint32_t tick) {
        if (!completed || tick > *completed) {
            completed = tick;
            const auto end = pending.upper_bound(tick);
            quality.discarded += std::distance(pending.begin(), end);
            pending.erase(pending.begin(), end);
        }
    }
    template <class Send>
    static void send(std::uint32_t id, std::span<const std::uint8_t> bytes, Send emit,
                     std::optional<std::size_t> limit = {}, bool compact = false) {
        if (bytes.empty() || bytes.size() > maxSize || (compact && !canSplit(bytes.size())))
            throw std::runtime_error("Invalid sharded world size");
        const auto shards = dataCount(bytes.size(), compact);
        for (std::size_t first = 0; first < shards; first += dataShards) {
            const auto count = std::min(dataShards, shards - first);
            const auto width = groupWidth(bytes.size(), first, count);
            const bool secondParity = count > 1 && redundancy(bytes.size(), limit) > 1;
            std::array<std::array<std::uint8_t, shardSize>, parityShards> parity{};
            const auto output = [&](unsigned index, std::span<const std::uint8_t> payload) {
                Writer packet(Message::world, 1 + headerSize + payload.size());
                packet.u32(id);
                packet.u32(bytes.size());
                packet.u16(compact ? compactGroup : first / dataShards);
                packet.u8(index);
                packet.bytes.insert(packet.bytes.end(), payload.begin(), payload.end());
                emit(std::span(packet.bytes).subspan(1));
            };
            for (unsigned i = 0; i < count; ++i) {
                const auto offset = first * shardSize + i * width;
                const auto data = bytes.subspan(offset, std::min(width, bytes.size() - offset));
                for (std::size_t byte = 0; byte < data.size(); ++byte) {
                    parity[0][byte] ^= data[byte];
                    if (secondParity)
                        parity[1][byte] ^= field().multiply(data[byte], 1u << i);
                }
                output(i, data);
            }
            output(dataShards, std::span(parity[0]).first(width));
            if (secondParity)
                output(dataShards + 1, std::span(parity[1]).first(width));
        }
    }
    std::optional<std::vector<std::uint8_t>> receive(std::span<const std::uint8_t> packet,
                                                     Clock::time_point now = Clock::now()) {
        Reader reader(packet);
        const auto id = reader.u32(), size = reader.u32();
        const auto groupTag = reader.u16();
        const bool compact = groupTag == compactGroup;
        const auto groupIndex = compact ? 0 : groupTag;
        const auto index = reader.u8();
        if (!size || size > maxSize || (compact && !canSplit(size)))
            throw std::runtime_error("Invalid sharded world length");
        const auto shards = dataCount(size, compact);
        const auto first = groupIndex * dataShards;
        if (first >= shards)
            throw std::runtime_error("Invalid world shard group");
        const auto count = std::min(dataShards, shards - first);
        if (index >= dataShards + parityShards || (index >= count && index < dataShards) ||
            (count == 1 && index == dataShards + 1))
            throw std::runtime_error("Invalid world shard index");
        const auto width = groupWidth(size, first, count);
        const auto offset = first * shardSize + index * width;
        const auto expected = index < count ? std::min(width, size - offset) : width;
        if (packet.size() != headerSize + expected)
            throw std::runtime_error("Invalid world shard payload");
        if (completed && id <= *completed)
            return {};
        auto found = pending.find(id);
        if (found == pending.end()) {
            View view;
            view.compact = compact;
            view.size = size;
            view.remaining = (shards + dataShards - 1) / dataShards;
            view.groups.resize(view.remaining);
            view.bytes.resize(shards * (compact ? width : shardSize));
            while (!pending.empty() &&
                   (pending.size() >= maxViews || buffered() + view.memory() > maxBuffered)) {
                if (id < pending.begin()->first)
                    return {};
                pending.erase(pending.begin());
                ++quality.discarded;
            }
            found = pending.emplace(id, std::move(view)).first;
        }
        auto& view = found->second;
        if (view.size != size || view.compact != compact)
            throw std::runtime_error("Conflicting world shard length");
        auto& group = view.groups[groupIndex];
        if (group.complete || (group.present & (1u << index)))
            return {};
        view.progress = now;
        const auto payload = packet.subspan(headerSize);
        if (index < count)
            std::copy(payload.begin(), payload.end(), view.bytes.begin() + offset);
        else
            std::copy(payload.begin(), payload.end(), group.parity[index - dataShards].begin());
        group.present |= 1u << index;
        if (++group.count < count)
            return {};
        std::array<unsigned, parityShards> missing{};
        unsigned lost = 0;
        for (unsigned i = 0; i < count; ++i)
            if (!(group.present & (1u << i)))
                missing[lost++] = i;
        if (lost) {
            view.repaired = true;
            const bool haveXor = group.present & (1u << dataShards);
            for (std::size_t byte = 0; byte < width; ++byte) {
                auto p = group.parity[0][byte], q = group.parity[1][byte];
                for (unsigned i = 0; i < count; ++i)
                    if (group.present & (1u << i)) {
                        const auto data = view.bytes[first * shardSize + i * width + byte];
                        p ^= data;
                        q ^= field().multiply(data, 1u << i);
                    }
                const auto a = missing[0];
                if (lost == 1)
                    view.bytes[first * shardSize + a * width + byte] =
                        haveXor ? p : field().divide(q, 1u << a);
                else {
                    const auto b = missing[1];
                    const auto value =
                        field().divide(q ^ field().multiply(p, 1u << b), (1u << a) ^ (1u << b));
                    view.bytes[first * shardSize + a * width + byte] = value;
                    view.bytes[first * shardSize + b * width + byte] = p ^ value;
                }
            }
        }
        group.complete = true;
        if (--view.remaining)
            return {};
        view.bytes.resize(size);
        auto result = std::move(view.bytes);
        completed = id;
        ++quality.completed;
        quality.repaired += view.repaired;
        quality.discarded += std::distance(pending.begin(), found);
        pending.erase(pending.begin(), std::next(found));
        return result;
    }
};
} // namespace isaac::lan
