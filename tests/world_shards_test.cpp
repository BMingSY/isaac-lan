#include "net/world_shards.h"
#include "net/world_redundancy.h"
#include "test_support.h"
#include <random>
#include <ranges>

using namespace isaac::lan;
static void erasures() {
    std::mt19937 random(103);
    for (const auto size :
         {1u, 1023u, 1200u, 2048u, 3072u, 3073u, 8192u, 8193u, 9217u, 88001u, 2097152u}) {
        std::vector<std::uint8_t> input(size);
        for (auto& byte : input)
            byte = random();
        std::vector<std::vector<std::uint8_t>> packets;
        WorldShards::send(1, input, [&](auto packet) {
            require(packet.size() <= WorldShards::shardSize + 11, "Shard exceeds MTU budget");
            packets.emplace_back(packet.begin(), packet.end());
        });
        // Every pair of erased data/parity positions, including partial groups.
        for (unsigned first = 0; first < 10; ++first) {
            for (unsigned second = first + 1; second < 10; ++second) {
                WorldShards receiver;
                std::optional<std::vector<std::uint8_t>> output;
                auto shuffled = packets;
                std::shuffle(shuffled.begin(), shuffled.end(), random);
                for (const auto& packet : shuffled) {
                    const auto group = (packet[8] << 8) | packet[9];
                    const auto count = std::min<std::size_t>(8, (size + 1023) / 1024 - group * 8);
                    const auto index = packet[10];
                    // Views up to three shards and single-data tail groups
                    // tolerate one erasure; larger groups tolerate two.
                    if (index == first || (size > 3072 && count > 1 && index == second))
                        continue;
                    if (auto value = receiver.receive(packet))
                        output = std::move(value);
                    require(!receiver.receive(packet), "Duplicate shard completed twice");
                }
                require(output && *output == input, "Erasure recovery changed complete bytes");
            }
        }
    }
}
static void overhead() {
    struct Case {
        unsigned size, count, parityBytes;
    };
    for (const auto [size, count, parityBytes] :
         {Case{1200, 3, 600}, Case{2048, 3, 1024}, Case{3072, 4, 1024}, Case{3073, 6, 1538},
          Case{8192, 10, 2048}, Case{8193, 12, 2049}}) {
        std::vector<std::uint8_t> bytes(size, 42);
        std::size_t packets = 0, wire = 0;
        WorldShards::send(1, bytes, [&](auto packet) {
            ++packets;
            wire += packet.size();
        });
        require(packets == count && packets == WorldShards::packetCount(size),
                "Small-view parity or sequence-window packet budget differs");
        // Only the longest data shard in each group contributes parity bytes.
        require(wire == size + parityBytes + count * WorldShards::headerSize,
                "Partial group padded its parity");
    }
    std::mt19937 random(800);
    for (const auto size :
         {1200u, 1201u, 1535u, 1536u, 1799u, 1800u, 1801u, 1919u, 2048u, 2049u, 3072u}) {
        std::vector<std::uint8_t> bytes(size);
        for (auto& byte : bytes)
            byte = random();
        std::vector<std::vector<std::uint8_t>> parts;
        std::size_t wire = 0;
        WorldShards::send(
            7, bytes,
            [&](auto packet) {
                require(WorldShards::needsBoundary(packet.size()) ||
                            2 * packet.size() > datagram::mtu,
                        "One datagram can erase two pieces");
                parts.emplace_back(packet.begin(), packet.end());
                wire += packet.size();
            },
            1, true);
        const auto data = size <= 2048 ? 3u : 4u;
        require(parts.size() == WorldShards::packetCount(size, 1) + 1,
                "Compact layout must spend only one additional datagram");
        require(parts.size() == WorldShards::packetCount(size, 1, true) &&
                    parts.size() == WorldShards::initialBurst(size, true) &&
                    wire == size + (size + data - 1) / data + (data + 1) * WorldShards::headerSize,
                "Compact data or repair budget differs");
        for (auto& erased : parts) {
            WorldShards receiver;
            std::optional<std::vector<std::uint8_t>> result;
            for (const auto& part : std::views::reverse(parts)) {
                if (&part == &erased)
                    continue;
                result = receiver.receive(part);
                require(!receiver.receive(part), "Duplicate compact shard escaped");
            }
            require(result && *result == bytes, "A single erasure broke a compact group");
        }
        WorldShards receiver;
        receiver.receive(parts.front());
        WorldShards::send(7, bytes, [&](auto packet) {
            rejects([&] { receiver.receive(packet); }, "Conflicting packet layouts combined");
        });
    }
    for (unsigned size : {1024, 1199, 3073}) {
        rejects(
            [&] { WorldShards::send(5, std::vector<std::uint8_t>(size), [](auto) {}, 1, true); },
            "Unsupported compact group size accepted");
    }
}
static void incompleteFeedback() {
    using namespace std::chrono_literals;
    const auto start = WorldShards::Clock::now();
    WorldShards receiver;
    const std::vector<std::uint8_t> data(1800, 17);
    std::vector<std::vector<std::uint8_t>> packets;
    WorldShards::send(920, data,
                      [&](auto bytes) { packets.emplace_back(bytes.begin(), bytes.end()); });
    receiver.receive(packets.back(), start);
    receiver.receive(packets.back(), start + 35ms);
    require(!receiver.incomplete(start + 40ms) && receiver.incomplete(start + 50ms) == 920 &&
                !receiver.incomplete(start + 155ms),
            "Partial group ignored grace, extended it on a duplicate or repeated its report");
    require(receiver.receive(packets.front(), start + 160ms) == data &&
                receiver.quality.repaired == 1,
            "Reporting a gap discarded a recoverable view");
    auto partial = [&](unsigned tick, std::size_t size, auto at) {
        WorldShards::send(tick, std::vector<std::uint8_t>(size), [&](auto packet) {
            if (packet[WorldShards::headerSize - 1] == 0)
                receiver.receive(packet, at);
        });
    };
    partial(921, data.size(), start + 165ms);
    partial(922, data.size(), start + 200ms);
    require(!receiver.incomplete(start + 230ms) && receiver.incomplete(start + 250ms) == 922,
            "A superseded group requested a probe");
    partial(923, data.size(), start + 255ms);
    require(!receiver.incomplete(start + 315ms), "Reports were not rate-limited");
    receiver.decoded(924);
    require(!receiver.incomplete(start + 360ms) && !receiver.buffered(),
            "An unsharded successor left a reportable gap");
    partial(925, 4096, start + 400ms);
    require(!receiver.incomplete(start + 480ms), "A paced multi-packet transfer requested a probe");
    receiver.reset();
    partial(1, data.size(), start);
    require(receiver.incomplete(start + 50ms) == 1, "A floor retained its report timer");
    partial(2, data.size(), start + 100ms);
    require(!receiver.incomplete(start + 370ms), "A stale group requested a probe");
}
static void crossedFeedback(std::size_t size) {
    using namespace std::chrono_literals;
    const auto start = WorldShards::Clock::now();
    WorldShards receiver;
    const std::vector<std::uint8_t> data(size, 17);
    std::vector<std::vector<std::uint8_t>> packets;
    WorldShards::send(
        1015, data, [&](auto bytes) { packets.emplace_back(bytes.begin(), bytes.end()); }, 1, true);
    auto tail = [&] {
        receiver.reset();
        receiver.receive(packets.back(), start + 107ms);
        // Withhold two data pieces. The first late one will let the repair
        // reconstruct the other in either compact layout.
        for (std::size_t i = 2; i + 1 < packets.size(); ++i)
            require(
                !receiver.receive(packets[i], start + (i + 2 == packets.size() ? 128ms : 113ms)),
                "A single repair replaced two missing data pieces");
    };
    auto first = [&](unsigned tick, auto at) {
        WorldShards::send(tick, data, [&](auto packet) {
            if (packet[WorldShards::headerSize - 1] == 0)
                receiver.receive(packet, start + at);
        });
    };
    tail();
    first(1017, 161ms);
    require(!receiver.incomplete(start + 172ms) && receiver.incomplete(start + 173ms) == 1015,
            "A new fragment hid a stalled group after its repair had already arrived");
    require(!receiver.incomplete(start + 264ms) && receiver.incomplete(start + 273ms) == 1017,
            "Crossed groups bypassed throttling or suppressed the newer loss");
    tail();
    first(1017, 161ms);
    require(receiver.receive(packets.front(), start + 172ms) == data &&
                !receiver.incomplete(start + 173ms),
            "A reordered piece left an obsolete loss report");
    tail();
    first(1017, 161ms);
    first(1019, 172ms);
    require(!receiver.incomplete(start + 173ms), "A gap report crossed two successors");
    tail();
    first(1017, 365ms);
    require(!receiver.incomplete(start + 378ms), "A new fragment revived a stale gap");
    tail();
    first(1017, 161ms);
    require(receiver.incomplete(start + 206ms) == 1017, "The latest mature gap lost priority");
}
// After a blackout, a single paced group may be too large to repair
// despite both repairs being sent. Only its final repair proves the end.
static void pacedFeedback() {
    using namespace std::chrono_literals;
    const auto start = WorldShards::Clock::now();
    WorldShards receiver;
    const std::vector<std::uint8_t> data(4357, 17);
    std::vector<std::vector<std::uint8_t>> packets;
    WorldShards::send(549, data,
                      [&](auto bytes) { packets.emplace_back(bytes.begin(), bytes.end()); });
    receiver.receive(packets[0], start);
    receiver.receive(packets[4], start + 29ms);
    receiver.receive(packets[3], start + 42ms);
    auto firstRepair = receiver;
    firstRepair.receive(packets[5], start + 70ms);
    require(!firstRepair.incomplete(start + 160ms), "First repair closed a paced group");
    // Lose two data shards and the first repair, then duplicate the last repair.
    receiver.receive(packets[6], start + 78ms);
    receiver.receive(packets[6], start + 105ms);
    require(!receiver.incomplete(start + 122ms) && receiver.incomplete(start + 123ms) == 549 &&
                !receiver.incomplete(start + 224ms),
            "Finished paced group did not emit a single gap report");
    require(receiver.receive(packets[1], start + 225ms) == data,
            "A paced gap report prevented late recovery");
    receiver.reset();
    WorldShards::send(550, std::vector<std::uint8_t>(17000), [&](auto packet) {
        if (packet[WorldShards::headerSize - 1] == WorldShards::dataShards + 1)
            receiver.receive(packet, start);
    });
    require(!receiver.incomplete(start + 70ms), "An intermediate group requested a probe");
}
static void cleanup() {
    pacedFeedback();
    incompleteFeedback();
    crossedFeedback(1800);
    crossedFeedback(2400);
    std::vector<std::uint8_t> input(88001, 42);
    WorldShards receiver;
    for (unsigned tick = 1; tick < 200; ++tick) {
        bool first = true;
        WorldShards::send(tick, input, [&](auto packet) {
            if (first)
                require(!receiver.receive(packet), "Incomplete view escaped");
            first = false;
        });
        require(receiver.buffered() <= WorldShards::maxBuffered, "Partial views grew unbounded");
    }
    unsigned delivered = 0;
    WorldShards::send(200, input, [&](auto packet) {
        if (auto result = receiver.receive(packet)) {
            require(*result == input, "Newer view corrupted");
            ++delivered;
        }
    });
    require(delivered == 1 && receiver.buffered() == 0, "Completion retained obsolete work");
    WorldShards::send(1, input, [&](auto packet) {
        require(!receiver.receive(packet), "Old shards regressed completed view");
    });
    receiver.reset();
    WorldShards::send(0, input, [&](auto packet) {
        if (receiver.receive(packet))
            ++delivered;
    });
    require(delivered == 2, "Generation reset retained old tick ordering");
    std::vector<std::vector<std::uint8_t>> packets;
    WorldShards::send(2, input,
                      [&](auto packet) { packets.emplace_back(packet.begin(), packet.end()); });
    auto malformed = packets.front();
    malformed.pop_back();
    rejects([&] { receiver.receive(malformed); }, "Short shard accepted");
    malformed = packets.front();
    malformed[10] = 10;
    rejects([&] { receiver.receive(malformed); }, "Invalid shard accepted");
}
static void adaptive() {
    using namespace std::chrono_literals;
    WorldRedundancy policy;
    auto now = WorldRedundancy::Clock::time_point{};
    require(policy.detailBudget(501, now) == 501, "A path without fragments lost optional detail");
    require(policy.parity(now) == 2, "Unknown path lost its conservative redundancy");
    for (unsigned report = 0; report <= 6; ++report) {
        policy.observe({report * 15, 0, 0}, now + report * 500ms);
        if (report < 6)
            require(policy.parity(now + report * 500ms) == 2, "Parity fell before clean evidence");
    }
    require(policy.parity(now + 3s) == 1, "Clean path never reduced redundant traffic");
    require(policy.parity(now + 5s) == 2, "Stale feedback retained weak protection");
    require(policy.detailBudget(501, now + 3s) == 501 && !policy.detailBudget(501, now + 5s),
            "Stale feedback did not suspend optional traffic");
    policy.observe({91, 1, 0}, now + 3500ms);
    require(policy.parity(now + 3500ms) == 2,
            "A repaired view failed to restore two parity shards");
    policy.observe({90, 0, 0}, now + 3600ms);
    require(policy.parity(now + 3600ms) == 2, "Reordered feedback erased loss evidence");
    require(!policy.detailBudget(501, now + 3600ms), "Repaired view still spent spare bytes");
    require(policy.detailBudget(501, now + 4500ms) == 250, "Recovery probe exceeded half budget");
    for (unsigned report = 1; report <= 6; ++report)
        policy.observe({91 + report * 15, 1, 0}, now + 3500ms + report * 500ms);
    require(policy.parity(now + 6500ms) == 1, "Recovered path could not reduce redundancy again");
    require(policy.detailBudget(501, now + 6500ms) == 501, "Clean path never recovered detail");
    policy.observe({182, 1, 1}, now + 7s);
    require(policy.parity(now + 7s) == 2, "Discarded incomplete view was ignored");
    require(!policy.detailBudget(501, now + 7s), "Discarded view did not suspend detail");
    // A two-packet delta needs both repairs when a burst erases the
    // entire data pair. Keep the fallback cheap on a slow path.
    constexpr auto smallSize = 1839u;
    constexpr auto busy = 32 * 1024, slow = 16 * 1024;
    require(!policy.splitGroup(smallSize, busy, now + 7s),
            "A partial view did not restore the two-piece layout");
    require(policy.selectParity(smallSize, slow, now + 7s) == 1,
            "An extra repair consumed a slow path's next publication");
    const auto count = policy.selectParity(smallSize, busy, now + 7s);
    require(count == 2 && WorldShards::packetCount(smallSize, count) == 4,
            "Recent discard did not reinforce a small view");
    WorldShards protectedReceiver;
    std::vector<std::uint8_t> delta(smallSize);
    for (std::size_t index = 0; index < delta.size(); ++index)
        delta[index] = static_cast<std::uint8_t>(index);
    std::optional<std::vector<std::uint8_t>> restored;
    WorldShards::send(
        910, delta,
        [&](auto packet) {
            if (WorldShards::isParity(packet))
                restored = protectedReceiver.receive(packet);
        },
        count);
    require(restored && *restored == delta, "Two erasures changed the small delta");
    policy.observe({182, 1, 1}, now + 7100ms);
    require(policy.selectParity(smallSize, busy, now + 7500ms) == 1,
            "Repeated quality counters kept buying repairs");
    policy.observe({183, 2, 1}, now + 8s);
    require(policy.selectParity(smallSize, busy, now + 8s) == 1,
            "A successful repair caused extra overhead");
    policy.observe({184, 2, 2}, now + 9s);
    require(policy.selectParity(smallSize, busy, now + 10s) == 1,
            "Old evidence enabled extra overhead");
    WorldRedundancy other;
    require(!other.splitGroup(smallSize, busy, now), "Unknown path used smaller repairs");
    other.observe({0, 0, 0}, now);
    other.observe({8, 4, 0}, now + 1s);
    require(other.splitGroup(smallSize, busy, now + 1s) && other.splitGroup(1536, busy, now + 1s) &&
                !other.splitGroup(smallSize, 256 * 1024, now + 1s) &&
                !other.splitGroup(smallSize, busy, now + 3s),
            "Compact layout ignored throughput, freshness or successful recovery");
    other = {};
    require(other.detailBudget(501, now + 7s) == 501, "One peer throttled another");
    other.penalize(now + 7s);
    require(!other.detailBudget(501, now + 7s), "Backlog did not suspend detail");
    rejects([&] { policy.observe({1, 2, 0}, now); }, "Invalid quality accepted");
    std::vector<std::uint8_t> bytes(88001, 42);
    WorldShards receiver;
    std::size_t packets = 0;
    WorldShards::send(
        1, bytes,
        [&](auto packet) {
            ++packets;
            if (packet[10] == 0)
                return; // One erased data shard in every group, with only one parity.
            if (auto result = receiver.receive(packet))
                require(*result == bytes, "Adaptive parity changed decoded bytes");
        },
        1);
    require(packets == WorldShards::packetCount(bytes.size(), 1) &&
                packets < WorldShards::packetCount(bytes.size()),
            "Reduced parity saved no packets");
    require(receiver.quality.completed == 1 && receiver.quality.repaired == 1,
            "Receiver did not report successful parity recovery");
    WorldShards::send(2, bytes, [&](auto packet) {
        if (packet[10] == 0)
            receiver.receive(packet);
    });
    WorldShards::send(3, bytes, [&](auto packet) { receiver.receive(packet); });
    require(receiver.quality.completed == 2 && receiver.quality.repaired == 1 &&
                receiver.quality.discarded == 1,
            "Incomplete obsolete views were not counted");
    receiver.reset();
    require(!receiver.quality.completed && !receiver.quality.repaired &&
                !receiver.quality.discarded,
            "Floor reset retained quality from an old generation");
}
int main(int argc, char** argv) {
    return runTests(argc, argv,
                    {{"erasures", erasures},
                     {"cleanup", cleanup},
                     {"overhead", overhead},
                     {"adaptive", adaptive}});
}
