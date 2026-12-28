#include "net/world_pacing.h"
#include "test_support.h"
#include <deque>

using namespace isaac::lan;
using namespace std::chrono_literals;
using Clock = WorldPacing::Clock;

static void budget() {
    WorldPacing pacing;
    const auto start = Clock::time_point{};
    require(pacing.consume(1200, start) && pacing.consume(1200, start) &&
                !pacing.consume(1200, start),
            "Realtime budget allowed an unbounded initial burst");
    require(pacing.consume(1200, start + 10ms), "Realtime budget never replenished");
    require(pacing.consume(1200, start + 10s) && pacing.consume(1200, start + 10s) &&
                !pacing.consume(1200, start + 10s),
            "Idle time accumulated stale burst credit");
    pacing.reserve(32768, start + 10s);
    require(!pacing.ready(1200, start + 10s + 5ms), "Recovery retry bypassed path debt");
    require(!pacing.consume(1200, start + 10s + 5ms), "Recovery bytes did not occupy the path");
    require(pacing.consume(1200, start + 11s), "Reliable recovery starved realtime indefinitely");
    pacing = {};
    require(pacing.consume(1200, start), "Generation reset retained old debt");
}

static void feedback() {
    AppliedReceiptTimer receipts;
    const auto t = Clock::time_point{};
    require(!receipts.send(false, t) && receipts.send(true, t) && !receipts.send(false, t + 25ms) &&
                receipts.send(false, t + 100ms),
            "Ordinary views changed ACK cadence");
    require(receipts.send(true, t + 260ms) && !receipts.send(false, t + 280ms) &&
                receipts.send(false, t + 285ms) && !receipts.send(false, t + 310ms) &&
                receipts.send(false, t + 385ms),
            "Recovery did not repeat the first ACK exactly once at short delay");
    require(receipts.send(true, t + 510ms) && receipts.send(true, t + 530ms) &&
                !receipts.send(false, t + 535ms),
            "New view failed to supersede the early ACK");
    receipts = {};
    require(!receipts.send(false, t + 1s), "Reset repeated an old receipt");
    WorldPacing pacing;
    auto now = Clock::time_point{};
    const auto initial = pacing.bytesPerSecond();
    pacing.acknowledge(1200, 95, 90, now);
    now += 50ms;
    pacing.acknowledge(1200, 300, 300, now);
    require(pacing.bytesPerSecond() == initial,
            "An isolated delayed ACK was treated as congestion");
    for (unsigned i = 0; i < 4; ++i) {
        now += 50ms;
        pacing.acknowledge(1200, 300, 300, now);
    }
    require(pacing.bytesPerSecond() < initial, "Queue growth did not reduce publication rate");
    const auto reduced = pacing.bytesPerSecond();
    for (unsigned i = 0; i < 100; ++i)
        pacing.acknowledge(1200, 300, 300, now);
    require(pacing.bytesPerSecond() == reduced, "ACK burst multiplied congestion penalties");
    for (unsigned i = 0; i < 40; ++i) {
        now += 250ms;
        pacing.congested(now);
    }
    require(pacing.bytesPerSecond() >= WorldPacing::minimumRate,
            "Blackout removed recovery budget");
    const auto stalled = pacing.bytesPerSecond();
    for (unsigned i = 0; i < 20; ++i) {
        now += 250ms;
        pacing.acknowledge(1200, 95, 90, now);
    }
    require(pacing.bytesPerSecond() > stalled * 4, "Healthy delivery never recovered capacity");
    require(pacing.bytesPerSecond() <= WorldPacing::maximumRate, "Rate exceeded its bound");

    // Alternating 10/55 ms relay legs produce occasional 110 ms receipts on
    // an uncongested link. They must not ratchet capacity down to the minimum.
    pacing = {};
    for (unsigned i = 0; i < 300; ++i) {
        now += 33ms;
        const auto latency = i % 3 == 0 ? 110 : 20;
        pacing.acknowledge(1200, latency, latency, now);
    }
    require(pacing.bytesPerSecond() >= initial, "Ordinary jitter collapsed the send budget");
}

static void pathChanges() {
    WorldPacing pacing;
    auto now = Clock::time_point{};
    pacing.acknowledge(1200, 95, 90, now);
    // The transport remains healthy while the game thread takes 300 ms to
    // apply each view. Application delay must not masquerade as a full path.
    for (unsigned i = 0; i < 120; ++i) {
        now += 33ms;
        pacing.acknowledge(1200, 390, 90, now);
    }
    require(pacing.bytesPerSecond() >= WorldPacing::initialRate,
            "Slow application collapsed the transport budget");
    // A new route has a higher base RTT, without growing queues. Forget the
    // obsolete minimum, then regain capacity rather than remaining at 16 KiB/s.
    pacing = {};
    pacing.acknowledge(1200, 95, 90, now);
    for (unsigned i = 0; i < 300; ++i) {
        now += 33ms;
        pacing.acknowledge(1200, 185, 180, now);
    }
    require(pacing.bytesPerSecond() >= WorldPacing::initialRate,
            "A stable route change permanently throttled publication");
}

static void bottleneck() {
    // A FIFO 32 KiB/s path, 90 ms base RTT and a 500 ms queue limit. The
    // producer always has fresh data; transport credit must prevent sustained
    // overload without needing a test-only bandwidth setting in production.
    WorldPacing pacing;
    struct Receipt {
        double at, sent;
    };
    std::deque<Receipt> receipts;
    double available = 0, delay = 0;
    unsigned delivered = 0;
    const auto origin = Clock::time_point{};
    for (unsigned step = 0; step < 3000; ++step) {
        const double seconds = step * 0.005;
        const auto now = origin + std::chrono::milliseconds(step * 5);
        while (!receipts.empty() && receipts.front().at <= seconds) {
            const auto receipt = receipts.front();
            receipts.pop_front();
            const auto latency = (receipt.at - receipt.sent) * 1000;
            pacing.acknowledge(1200, latency, static_cast<int>(latency), now);
            if (seconds >= 10) {
                delay += receipt.at - receipt.sent;
                ++delivered;
            }
        }
        for (unsigned packet = 0; packet < 16 && pacing.consume(1200, now); ++packet) {
            if (available - seconds > 0.5)
                continue;
            available = std::max(available, seconds) + 1200.0 / 32768;
            receipts.push_back({available + 0.09, seconds});
        }
    }
    std::printf("PACED 32KiB/s delivered=%u mean_rtt_ms=%.1f rate=%.0f\n", delivered,
                delay * 1000 / delivered, pacing.bytesPerSecond());
    require(delivered > 60, "Congestion recovery left the path idle");
    require(delay / delivered < 0.2, "Realtime pacing retained excessive queue delay");
}

static void interruptedDelivery() {
    WorldPacing pacing;
    auto now = Clock::time_point{};
    std::uint64_t bytes = 0, milliseconds = 0;
    const auto sample = [&](int gap, int rtt, unsigned size) {
        now += std::chrono::milliseconds(gap);
        milliseconds += gap;
        bytes += size;
        pacing.delivery(bytes, milliseconds, rtt, now);
    };
    sample(0, 75, 1000);
    sample(100, 116, 3000);
    sample(100, 115, 3000);
    const auto before = pacing.bytesPerSecond();
    sample(370, 122, 2800);
    require(pacing.bytesPerSecond() == before && !pacing.optionalBudget(),
            "A blackout was treated as low throughput or spare capacity");
    sample(90, 85, 2800);
    sample(90, 110, 2800);
    sample(90, 110, 2800);
    sample(90, 110, 2800);
    require(pacing.bytesPerSecond() == before, "One noisy window reduced the delivery estimate");
    for (unsigned i = 0; i < 4; ++i)
        sample(100, 118, 2800);
    require(pacing.bytesPerSecond() < before && !pacing.optionalBudget(),
            "Persistent queue growth after a blackout was ignored");

    // Evicting an older view does not imply congestion if newer data
    // has been decoded. After a true silence, several expirations in
    // the same service interval must not compound the reduction.
    WorldPacing stalled;
    stalled.expiredDelivery(now, 500ms);
    const auto initial = stalled.bytesPerSecond();
    require(initial == WorldPacing::initialRate, "Expiry throttled a path before bootstrap");
    stalled.delivery(0, 0, 70, now);
    stalled.delivery(3600, 200, 75, now + 200ms);
    stalled.expiredDelivery(now + 699ms, 500ms);
    require(stalled.bytesPerSecond() == initial && stalled.optionalBudget() > 0,
            "A late game thread overruled recent decode feedback");
    stalled.expiredDelivery(now + 700ms, 500ms);
    const auto reduced = stalled.bytesPerSecond();
    stalled.expiredDelivery(now + 720ms, 500ms);
    require(reduced < initial && stalled.bytesPerSecond() == reduced && !stalled.optionalBudget(),
            "Expiry did not limit bandwidth once per adjustment interval");
    stalled.delivery(7200, 750, 75, now + 750ms);
    stalled.expiredDelivery(now + 1050ms, 500ms);
    require(stalled.bytesPerSecond() == reduced, "Fresh feedback did not disarm overdue backoff");

    // A high base RTT is normal on some paths. Even when the view itself is
    // older than the interruption threshold, an ACK can still be prompt.
    const auto start = Clock::time_point{};
    WorldPacing distant;
    distant.delivery(0, 0, 310, start + 310ms);
    distant.delivery(4800, 150, 310, start + 460ms);
    auto early = distant;
    distant.applied(start + 300ms, start + 645ms);
    distant.delivery(14400, 450, 310, start + 760ms);
    distant.startView(5000, start + 800ms);
    require(distant.bytesPerSecond() == WorldPacing::initialRate,
            "A prompt ACK on a high-latency path looked like an interruption");
    // A path can also get faster. An early ACK cannot vouch for the future.
    early.applied(start + 300ms, start + 490ms);
    early.delivery(14400, 450, 190, start + 750ms);
    early.startView(5000, start + 800ms);
    require(early.bytesPerSecond() < WorldPacing::initialRate,
            "An early ACK extended delivery evidence past its arrival");
}

static void noisyDelivery() {
    WorldPacing pacing;
    const auto start = Clock::time_point{};
    const auto sample = [&](int time, int rtt) {
        pacing.delivery(time * 25, time, rtt, start + std::chrono::milliseconds(time));
    };
    // The first sample is the only one with exceptionally low jitter.
    // Repeated receipts in the same service bucket do not corroborate it.
    sample(0, 64);
    sample(5, 65);
    require(pacing.probeRtt(600ms, 242, start + 20ms) == 242ms,
            "One receipt burst overruled the measured minimum ping");
    for (int time = 75; time <= 600; time += 75)
        sample(time, 95);
    require(pacing.bytesPerSecond() == WorldPacing::initialRate,
            "A single early bucket made ordinary jitter look congested");
    require(pacing.probeRtt(600ms, 45, start + 600ms) == 128ms,
            "Jitter margin delayed the live path's loss probe");
    require(pacing.probeRtt(600ms, 242, start + 600ms) == 190ms,
            "Reliable ping retries held back a live path after two fast receipts");
    require(pacing.probeRtt(600ms, 242, start + 2550ms) == 242ms,
            "A stale receipt corroborated a new path measurement");
    sample(900, 115);
    sample(1050, 115);
    require(pacing.bytesPerSecond() == WorldPacing::initialRate,
            "A blackout counted as queue confirmation");
    sample(1200, 115);
    const auto reduced = pacing.bytesPerSecond();
    require(reduced < WorldPacing::initialRate, "Jitter margin hid persistent queuing");
    sample(1350, 91);
    sample(1650, 190);
    sample(1950, 190);
    require(pacing.bytesPerSecond() < reduced, "Repeated slow receipts reset the window forever");
}

static void loadSpike() {
    WorldPacing pacing;
    auto now = Clock::time_point{};
    pacing.delivery(0, 0, 85, now);
    pacing.delivery(4800, 150, 95, now + 150ms);
    auto healthy = pacing;
    healthy.startView(3000, now + 180ms);
    require(healthy.bytesPerSecond() == WorldPacing::initialRate,
            "Light traffic limited a healthy path");
    pacing.delivery(5600, 490, 96, now + 490ms);
    pacing.startView(800, now + 530ms);
    require(pacing.bytesPerSecond() == WorldPacing::initialRate,
            "A short outage alone reduced the available rate");
    pacing.startView(3000, now + 550ms);
    require(pacing.bytesPerSecond() >= 32000 && pacing.bytesPerSecond() <= 48000,
            "A sudden large view flooded a recently interrupted path");
    const auto limited = pacing.bytesPerSecond();
    auto train = pacing;
    // The previous sample showed 32 kB/s. 64.4 kB/s for one short window
    // moves the running estimate to 40.1 kB/s, just above this budget.
    train.delivery(15260, 640, 91, now + 640ms);
    require(train.bytesPerSecond() > limited &&
                train.bytesPerSecond() <= limited + datagram::mtu * .15,
            "One bunched receipt caused an unsupported multiplicative jump");
    pacing.delivery(14000, 670, 90, now + 670ms);
    pacing.startView(4000, now + 680ms);
    require(pacing.bytesPerSecond() > limited && pacing.bytesPerSecond() <= limited * 1.08,
            "A compressed receipt train reset or overshot the pacing probe");
    // A busy but healthy link may keep probing. The recovery window
    // grows more slowly while the rate exceeds measured throughput.
    auto busy = healthy;
    busy.delivery(5600, 490, 96, now + 490ms);
    busy.startView(3000, now + 550ms);
    busy.delivery(10400, 640, 86, now + 640ms);
    const auto slowGain = busy.bytesPerSecond() / limited;
    require(slowGain > 1 && slowGain < 1.08, "Recovery probe was unbounded or stalled");
    pacing = healthy;
    pacing.delivery(5600, 3490, 96, now + 3490ms);
    pacing.startView(3000, now + 3500ms);
    require(pacing.bytesPerSecond() == WorldPacing::initialRate,
            "An idle link reused a stale measurement");
    pacing = healthy;
    pacing.delivery(5600, 490, 96, now + 490ms);
    pacing.startView(3000, now + 10s);
    require(pacing.bytesPerSecond() == WorldPacing::initialRate,
            "Old interruption throttled an unrelated burst");
}

static void recoveringBusyPath() {
    // Sudden demand after a blackout, then a real queue, then steady delivery
    // limited by our own reduced budget. None of the receipts are bunched.
    WorldPacing pacing;
    auto now = Clock::time_point{};
    std::uint64_t bytes = 0, elapsed = 0;
    auto sample = [&](unsigned ms, unsigned payload, int rtt) {
        elapsed += ms;
        bytes += payload;
        now += std::chrono::milliseconds(ms);
        pacing.delivery(bytes, elapsed, rtt, now);
    };
    sample(0, 0, 80);
    sample(150, 2400, 80);
    sample(350, 300, 90);
    pacing.startView(3400, now);
    sample(150, 3100, 135);
    sample(150, 3100, 135);
    sample(150, 3100, 135);
    const auto reduced = pacing.bytesPerSecond();
    require(reduced < 30000, "Persistent queue was ignored");
    sample(150, 3500, 80);
    const auto first = pacing.bytesPerSecond();
    require(first > reduced && first <= reduced + datagram::mtu * .15,
            "One good interval overrode a rate cut");
    for (unsigned i = 0; i < 6; ++i)
        sample(150, static_cast<unsigned>(.135 * pacing.bytesPerSecond()), 80);
    const auto recovered = pacing.bytesPerSecond();
    require(recovered > first + 2 * datagram::mtu && recovered < 36000,
            "A saturated clear link stayed at its post-queue rate or jumped to the floor");
    sample(150, 500, 80);
    require(pacing.bytesPerSecond() == recovered, "Quiet traffic increased pacing");
    sample(150, 3900, 80);
    require(pacing.bytesPerSecond() <= recovered + datagram::mtu * .15,
            "Idle traffic kept the previous recovery slope");
    const auto prior = pacing.bytesPerSecond();
    sample(350, 2000, 90);
    sample(150, 3900, 80);
    require(pacing.bytesPerSecond() <= prior + datagram::mtu * .15,
            "An interrupted path kept the previous recovery slope");
}

static void captureTiming() {
    auto now = Clock::time_point{};
    WorldPacing pacing;
    pacing.delivery(0, 0, 80, now);
    pacing.delivery(2400, 150, 86, now + 150ms);
    pacing.delivery(2700, 500, 95, now + 500ms);
    now += 510ms;
    pacing.startView(3200, now);
    constexpr auto firstPacket = datagram::mtu;
    const auto probe = firstPacket * WorldPacing::publicationsPerSecond;
    require(pacing.bytesPerSecond() == probe, "Quiet traffic throttled the first busy room");

    // Short healthy windows on a recently disrupted link must not compound
    // into a second burst. A sustained clear path must still resume probing.
    auto steady = pacing;
    std::uint64_t bytes = 2700;
    for (unsigned i = 1; i <= 30; ++i) {
        bytes += 5400;
        steady.delivery(bytes, 500 + i * 150, 82, now + i * 150ms);
        if (i == 10) {
            require(steady.bytesPerSecond() > probe && steady.bytesPerSecond() <= probe * 1.1,
                    "Early probing stalled or overshot sustained delivery");
        }
    }
    require(steady.bytesPerSecond() > probe * 1.25,
            "An old interruption kept limiting a healthy path");

    // Charge a three-packet view immediately. A missing receipt cannot
    // replenish credit or lead the producer by more than a service interval.
    require(pacing.ready(firstPacket, now), "First fragment was not funded");
    pacing.reserve(3 * firstPacket, now);
    require(!pacing.canCapture(now + 60ms), "Requested a stale capture while repaying data");
    require(pacing.canCapture(now + 62ms) && !pacing.ready(firstPacket, now + 62ms),
            "Capture lead released the wire budget early");
    require(pacing.consume(firstPacket, now + 67ms) && !pacing.canCapture(now + 67ms),
            "The next packet missed its budget or escaped the charge");

    for (int i = 0; i < 8; ++i) {
        now += WorldPacing::adjustmentInterval;
        pacing.congested(now);
    }
    const auto congested = pacing.bytesPerSecond();
    pacing.delivery(3000, 2200, 110, now);
    pacing.startView(3200, now);
    require(congested < probe && pacing.bytesPerSecond() == congested,
            "A load spike overrode proven congestion");
}

static void receiverDelivery() {
    WorldPacing pacing;
    auto now = Clock::time_point{};
    std::uint64_t bytes = 0, milliseconds = 0;
    auto sample = [&](int rtt, std::uint64_t traffic) {
        now += 50ms;
        milliseconds += 50;
        bytes += traffic;
        pacing.delivery(bytes, milliseconds, rtt, now);
    };
    for (int i = 0; i < 30; ++i)
        sample(80, 300);
    require(pacing.bytesPerSecond() == WorldPacing::initialRate && pacing.optionalBudget() > 0,
            "Sparse traffic manufactured new capacity or never admitted optional work");
    const auto initialBudget = pacing.flightBudget(0);
    sample(210, 5000);
    for (int i = 0; i < 3; ++i)
        sample(80, 5000);
    require(pacing.bytesPerSecond() == WorldPacing::initialRate,
            "One delayed transport receipt cut the path budget");
    for (int i = 0; i < 18; ++i)
        sample(180, 5000);
    const auto limited = pacing.bytesPerSecond();
    require(limited <= 100000 && pacing.flightBudget(0) < initialBudget &&
                pacing.optionalBudget() == 0,
            "Receiver throughput and persistent queue growth did not limit outstanding work");
    pacing.delivery(bytes - 5000, milliseconds - 150, 80, now);
    require(pacing.bytesPerSecond() == limited, "Reordered receiver counters changed capacity");
    for (int i = 0; i < 36; ++i)
        sample(80, static_cast<std::uint64_t>(0.8 * pacing.bytesPerSecond() / 20));
    require(pacing.bytesPerSecond() > limited * 2,
            "A busy path stopped probing when the downstream cap was lifted");
}

int main(int argc, char** argv) {
    return runTests(argc, argv,
                    {{"budget", budget},
                     {"receiver-delivery", receiverDelivery},
                     {"interrupted-delivery", interruptedDelivery},
                     {"noisy-delivery", noisyDelivery},
                     {"load-spike", loadSpike},
                     {"recovering-busy-path", recoveringBusyPath},
                     {"capture-timing", captureTiming},
                     {"feedback", feedback},
                     {"bottleneck", bottleneck},
                     {"path-changes", pathChanges}});
}
