#pragma once
#include "net/datagram_protocol.h"
#include "net/path_latency.h"
#include <algorithm>
#include <chrono>
#include <cstddef>
#include <deque>
#include <optional>

namespace isaac::lan {
// Repeating an old ACK proves nothing about a new view. After silence, give
// only the first newly applied view one earlier repeat, superseded on change.
class AppliedReceiptTimer {
    using Clock = std::chrono::steady_clock;
    static constexpr auto repeat = std::chrono::milliseconds(100);
    static constexpr auto interrupted = 2 * repeat;
    std::optional<Clock::time_point> changedAt;
    Clock::time_point due{};

  public:
    static constexpr auto earlyRepeat = std::chrono::milliseconds(25);
    bool send(bool changed, Clock::time_point now) {
        if (!changed && (!changedAt || now < due))
            return false;
        const bool resumed = changed && changedAt && now - *changedAt >= interrupted;
        if (changed)
            changedAt = now;
        due = now + (resumed ? earlyRepeat : repeat);
        return true;
    }
};

// Per-connection realtime byte budget. Control/input traffic does not wait for
// these tokens. All time is supplied by the caller so impaired links are testable.
class WorldPacing {
  public:
    using Clock = std::chrono::steady_clock;
    static constexpr double publicationsPerSecond = 30;
    static constexpr double initialRate = 256 * 1024, minimumRate = 16 * 1024,
                            maximumRate = 8 * 1024 * 1024;
    static constexpr auto adjustmentInterval = std::chrono::milliseconds(200);
    static constexpr auto serviceInterval = std::chrono::milliseconds(5);
    static constexpr auto publicationStep = std::chrono::duration_cast<Clock::duration>(
        std::chrono::duration<double>(1 / publicationsPerSecond));
    static constexpr std::size_t minimumBurstDatagrams = 2, maximumBurstDatagrams = 16;
    static constexpr double queueAllowanceMs = 25;
    static constexpr auto congestionConfirmation = std::chrono::milliseconds(100);
    static constexpr unsigned minimumDelayedReceipts = 3;
    static constexpr double decreaseFactor = 0.75, increaseFactor = 1.25, minimumReceiptMs = 1;

  private:
    double rate = initialRate, credit = minimumBurstDatagrams * datagram::mtu;
    std::optional<Clock::time_point> updated, adjusted;
    bool received = false;
    PathLatency path, deliveryPath;
    struct DeliveryWindow {
        std::uint64_t bytes, milliseconds;
        int minimumRtt;
        double minimumForwardMs;
    };
    std::optional<DeliveryWindow> deliveryWindow;
    struct DeliveryPoint {
        std::uint64_t bytes, decoded;
        Clock::time_point sent;
        // Differences on each clock separately. Neither clock needs to share
        // an epoch with the other one.
        double delayChange(const DeliveryPoint& older) const {
            const std::chrono::duration<double, std::milli> spacing = sent - older.sent;
            return double(decoded - older.decoded) - spacing.count();
        }
    };
    std::deque<DeliveryPoint> forwardMinima;
    std::optional<DeliveryPoint> previousPoint, risingFrom;
    static constexpr auto recoveryInterval = 2 * PathLatency::lifetime;
    static constexpr auto interruption = std::chrono::milliseconds(250);
    std::optional<Clock::time_point> lastReceipt, interruptedAt, queueCut;
    Clock::time_point confirmedThrough{};
    double observedRate = 0;
    bool queueObserved = false, limitedSpike = false;
    unsigned clearWindows = 0;
    static constexpr double probeFloor = datagram::mtu * publicationsPerSecond;
    static constexpr unsigned maxRecoverySteps = 4;
    int baseRtt = -1;
    std::size_t detailAllowance = 0;
    std::optional<Clock::time_point> delayedSince;
    unsigned delayedReceipts = 0;
    bool recovering(Clock::time_point now) const {
        return interruptedAt && now - *interruptedAt < recoveryInterval;
    }
    // A jittery return leg can keep the RTT high across several windows
    // while the peer continues to decode on time. Keep only candidates for
    // the lowest downstream delay on the same horizon as the RTT sample.
    double forwardQueue(const DeliveryPoint& point) {
        while (!forwardMinima.empty() &&
               point.sent - forwardMinima.front().sent >= PathLatency::lifetime)
            forwardMinima.pop_front();
        while (!forwardMinima.empty() && point.delayChange(forwardMinima.back()) <= 0)
            forwardMinima.pop_back();
        if (forwardMinima.empty() ||
            point.sent - forwardMinima.back().sent >= PathLatency::interval)
            forwardMinima.push_back(point);
        return point.delayChange(forwardMinima.front());
    }
    // A burst can fill the downstream queue before the first complete
    // throughput window. Compare elapsed times on each clock separately.
    // A slow return path changes the ACK time but not the send/decode spans.
    double risingQueueRate(DeliveryPoint point, bool interrupted) {
        const auto previous = previousPoint;
        previousPoint = point;
        const auto start = risingFrom;
        risingFrom.reset();
        if (interrupted || !previous || point.sent <= previous->sent ||
            point.bytes <= previous->bytes || point.decoded <= previous->decoded ||
            point.decoded - previous->decoded >= interruption.count())
            return 0;
        if (point.delayChange(*previous) < queueAllowanceMs / 2)
            return 0;
        risingFrom = previous;
        if (!start || point.delayChange(*start) < 2 * queueAllowanceMs ||
            point.bytes - start->bytes < 2 * datagram::mtu)
            return 0;
        return (point.bytes - start->bytes) * 1000.0 / (point.decoded - start->decoded);
    }
    double burst() const {
        // One service interval of credit, with room for two small datagrams.
        // Idle time never earns a whole stale frame's worth of burst traffic.
        return std::clamp(rate * std::chrono::duration<double>(serviceInterval).count(),
                          double(minimumBurstDatagrams * datagram::mtu),
                          double(maximumBurstDatagrams * datagram::mtu));
    }
    double available(Clock::time_point now) const {
        if (!updated)
            return credit;
        const auto elapsed = std::chrono::duration<double>(now - *updated).count();
        return std::min(burst(), credit + std::max(0.0, elapsed) * rate);
    }
    void advance(Clock::time_point now) {
        credit = available(now);
        updated = now;
    }
    bool adjustable(Clock::time_point now) const {
        return !adjusted || now - *adjusted >= adjustmentInterval;
    }

  public:
    double bytesPerSecond() const {
        return rate;
    }
    std::size_t optionalBudget() const {
        return detailAllowance;
    }
    // Quiet traffic can leave the initial rate untested. On a recently
    // interrupted path, probe a sudden jump in demand from the throughput
    // already observed, rather than filling the queue at the initial rate.
    void startView(std::size_t bytes, Clock::time_point now, std::size_t priorViewBytes = 0) {
        constexpr double demandJump = 2;
        if (!recovering(now) || limitedSpike || !observedRate ||
            bytes < priorViewBytes * demandJump ||
            bytes * publicationsPerSecond < observedRate * demandJump)
            return;
        limitedSpike = true;
        // An idle room can underestimate capacity. Leave room for one
        // datagram per publication unless congestion already set a lower rate.
        rate = std::min(rate, std::max(probeFloor, observedRate * increaseFactor));
        credit = std::min(credit, burst());
        detailAllowance = 0;
    }
    // An advancing ACK may be a repeat of one lost before a blackout. Credit
    // the last data shard plus the path's normal round trip, never the extra
    // time spent rendering or repeating the ACK. Only decode receipts sample RTT.
    void applied(Clock::time_point dataSent, Clock::time_point now) {
        if (!lastReceipt || baseRtt < 0 || now - confirmedThrough >= interruption)
            return;
        const auto evidence = std::min(now, dataSent + std::chrono::milliseconds(baseRtt));
        confirmedThrough = std::max(confirmedThrough, evidence);
    }
    void delivery(std::uint64_t bytes, std::uint64_t milliseconds, int rtt, Clock::time_point now) {
        constexpr std::uint64_t windowMs = 150;
        constexpr double utilization = 0.72, probeGain = 1.08, drainGain = 0.95;
        constexpr double severeDecrease = 0.5;
        constexpr double detailSeconds = 0.008;
        if (previousPoint &&
            (bytes < previousPoint->bytes || milliseconds < previousPoint->decoded))
            return;
        baseRtt = deliveryPath.observe(rtt, now);
        // A blackout is not a sample of how fast a busy link drains. Re-anchor
        // once, then measure even slow receipts if the queue stays backed up.
        const bool interrupted = lastReceipt && now - confirmedThrough >= interruption;
        const bool consecutiveGaps = interrupted && interruptedAt == lastReceipt;
        if (lastReceipt && now - *lastReceipt >= PathLatency::lifetime)
            observedRate = 0;
        lastReceipt = now;
        confirmedThrough = now;
        if (interrupted) {
            interruptedAt = now;
            limitedSpike = false;
            clearWindows = 0;
        }
        const DeliveryPoint point{bytes, milliseconds, now - std::chrono::milliseconds(rtt)};
        const auto forward = forwardQueue(point);
        const auto incoming = risingQueueRate(point, interrupted);
        if (incoming && rtt >= baseRtt + 2 * queueAllowanceMs && rate > incoming * increaseFactor) {
            // Two successive slowdowns and a higher RTT corroborate a
            // downstream bottleneck. Exclude the preceding burst from the
            // next window: it may have spent accumulated link credit.
            advance(now);
            rate = std::max(minimumRate, incoming * drainGain);
            observedRate = incoming;
            credit = std::min(credit, burst());
            adjusted = queueCut = now;
            detailAllowance = clearWindows = 0;
            deliveryWindow = DeliveryWindow{bytes, milliseconds, rtt, forward};
            queueObserved = false;
            return;
        }
        if (!deliveryWindow || (interrupted && !queueObserved && !consecutiveGaps)) {
            deliveryWindow = DeliveryWindow{bytes, milliseconds, rtt, forward};
            detailAllowance = 0;
            // A blackout provides no evidence of queuing. Require a second
            // independent busy window before cutting the post-resume rate.
            queueObserved = false;
            return;
        }
        auto& window = *deliveryWindow;
        window.minimumRtt = std::min(window.minimumRtt, rtt);
        window.minimumForwardMs = std::min(window.minimumForwardMs, forward);
        const auto elapsed = milliseconds - window.milliseconds;
        if (elapsed < windowMs)
            return;
        const auto delivered = (bytes - window.bytes) * 1000.0 / elapsed;
        constexpr int jitterAllowanceMs = 8;
        const auto margin = std::min(jitterAllowanceMs, deliveryPath.isolatedLead());
        const bool queued = window.minimumRtt > baseRtt + queueAllowanceMs + margin;
        const bool saturated = delivered >= utilization * rate;
        advance(now);
        // A few tiny updates on a newly delayed route are application-limited.
        // They cannot measure the capacity available to the next busy room.
        const bool substantial = bytes - window.bytes >= 2 * datagram::mtu;
        if (substantial && !interrupted) {
            constexpr double weight = 0.25;
            observedRate =
                observedRate ? observedRate + weight * (delivered - observedRate) : delivered;
        }
        // A window can contain just two RTT samples on a paced, fragmented
        // path. Confirm a small rise before cutting the rate; drain a large
        // queue immediately and never increase the rate while it is growing.
        // A rate cut can make the sender itself the bottleneck. Count only
        // consecutive busy, clear windows as evidence for a faster climb.
        clearWindows = !interrupted && !queued && saturated && substantial
                           ? std::min(clearWindows + 1, maxRecoverySteps)
                           : 0;
        const bool severe = window.minimumRtt > baseRtt + congestionConfirmation.count();
        // An ambiguous RTT still blocks growth. A normal cut requires
        // downstream pressure throughout both windows; severe delays and
        // the independent rapid-growth detector retain immediate backoff.
        const bool pressured = queued && substantial && window.minimumForwardMs > queueAllowanceMs;
        if ((pressured && queueObserved) || (queued && substantial && severe)) {
            const auto backoff = severe ? severeDecrease : decreaseFactor;
            const auto reduced = std::clamp(std::max(rate * backoff, delivered * drainGain),
                                            minimumRate, maximumRate);
            if (reduced < rate) {
                rate = reduced;
                queueCut = now;
            }
        } else if (!queued && saturated) {
            // Quickly regain measured throughput. Beyond it, grow linearly
            // during recovery so bunched receipts cannot compound the rate.
            constexpr double recoverySlope = datagram::mtu; // bytes/s per busy second
            constexpr auto maxProbeWindowMs = 2 * windowMs;
            const auto probe = rate * (probeGain - 1);
            const auto seconds = std::min(elapsed, maxProbeWindowMs) / 1000.0;
            // A slight lead in measured throughput is not evidence that
            // the whole multiplicative step will fit.
            // A single clear window keeps the conservative slope. Below one
            // MTU per publication, increase the slope by one step per healthy
            // window. Never jump to that rate or bypass the normal gain cap.
            const auto step = recoverySlope * seconds;
            const auto climb = std::min(probeFloor - rate, step * clearWindows);
            const auto headroom = std::max({observedRate - rate, step, climb});
            const bool resumed = recovering(now);
            auto increase = resumed ? std::min(probe, headroom) : probe;
            if (queueCut && rate < probeFloor * increaseFactor) {
                // Silence lets a narrow link accumulate burst credit. Once
                // back at one MTU per tick, a burst after each interruption
                // must not ratchet up the rate as if capacity had increased.
                // Remember a cut across a bounded number of such recoveries.
                constexpr auto history = maxRecoverySteps * recoveryInterval;
                if (resumed && rate >= probeFloor && now - *queueCut < history)
                    increase = std::min(increase, step / maxRecoverySteps);
                else if (!resumed && now - *queueCut < recoveryInterval)
                    increase = std::min(increase, std::max(observedRate - rate, 2 * step));
            }
            rate = std::min(rate + increase, maximumRate);
        }
        queueObserved = pressured;
        // Empty rooms cannot demonstrate link capacity. Probe optional drawing data
        // only in clear windows and leave room for the next gameplay publication.
        detailAllowance =
            queued || rtt > baseRtt + queueAllowanceMs
                ? 0
                : static_cast<std::size_t>(std::max(0.0, rate - delivered) * detailSeconds);
        credit = std::min(credit, burst());
        adjusted = now;
        window = {bytes, milliseconds, rtt, forward};
    }
    std::chrono::milliseconds probeRtt(std::chrono::milliseconds estimate, int minimum,
                                       Clock::time_point now) const {
        if (!lastReceipt || now - *lastReceipt >= PathLatency::lifetime || baseRtt < 0)
            return estimate;
        using Ms = std::chrono::milliseconds;
        // Even the minimum reliable ping can include retries. Only bound
        // that floor when two recent decode RTTs both contradict it. The
        // caller also requires fresh input after the last transmission.
        auto floor = Ms(minimum);
        if (const auto pair = deliveryPath.recentPair(now); pair >= 0)
            floor = std::min(floor, Ms(pair) * 2);
        return std::min(estimate, std::max(floor, Ms(baseRtt) * 2));
    }
    // A full downstream queue can outlive the sender's cache. Once
    // receipts arrive too late to match a view, delivery() cannot see its
    // growing RTT. Expiry still provides a bounded congestion signal.
    void expiredDelivery(Clock::time_point now, Clock::duration lifetime) {
        if (lastReceipt && now - confirmedThrough >= lifetime) {
            congested(now);
            detailAllowance = 0;
        }
    }
    int recentDeliveryRtt(Clock::time_point now) const {
        return deliveryPath.recentPair(now);
    }
    std::size_t flightBudget(int fallbackRtt) const {
        const auto latency = baseRtt >= 0 ? baseRtt : fallbackRtt;
        const auto interval = (std::max(latency, 0) + queueAllowanceMs) / 1000.0;
        return std::max<std::size_t>(2 * datagram::mtu, static_cast<std::size_t>(rate * interval));
    }
    bool canCapture(Clock::time_point now) const {
        // Sample as the next send slot opens. A snapshot waiting on the
        // previous view's debt is already old when its first shard leaves.
        return available(now + serviceInterval) >= datagram::mtu;
    }
    bool spareForRepair(std::size_t cost, Clock::time_point now) const {
        // Leave the minimum rate for normal traffic. The extra copy must
        // fit the measured surplus at full cadence, even after a rate cut.
        // Pay for both datagrams now without displacing the next capture.
        return lastReceipt && now - *lastReceipt < adjustmentInterval && !queueObserved &&
               (!queueCut || now - *queueCut >= recoveryInterval) &&
               rate >= minimumRate + cost * publicationsPerSecond && available(now) >= 2 * cost &&
               available(now + publicationStep + serviceInterval) >= datagram::mtu + 2 * cost;
    }
    bool canInterleave(std::size_t bytes, Clock::time_point now) const {
        // A small sample may share the existing burst, or spend up to one
        // simulation step of credit while a longer burst is being repaid.
        // Protect the next core slot if it would otherwise just fit.
        // Use the same look-ahead as canCapture(). Missing its 5 ms window
        // here can displace an entire 33 ms publication on the next tick.
        const auto next = available(now + publicationStep + serviceInterval);
        return next >= datagram::mtu + bytes ||
               (next < datagram::mtu && available(now + publicationStep) >= bytes);
    }
    bool ready(std::size_t bytes, Clock::time_point now) {
        advance(now);
        return credit >= static_cast<double>(bytes);
    }
    bool consume(std::size_t bytes, Clock::time_point now) {
        if (!ready(bytes, now))
            return false;
        credit -= bytes;
        return true;
    }
    void reserve(std::size_t bytes, Clock::time_point now) {
        // Charge committed bytes in full before ordinary sends can resume.
        advance(now);
        credit -= bytes;
    }
    void congested(Clock::time_point now) {
        if (!adjustable(now))
            return;
        advance(now);
        rate = std::max(minimumRate, rate * decreaseFactor);
        clearWindows = 0;
        credit = std::min(credit, burst());
        adjusted = now;
    }
    void acknowledge(std::size_t bytes, double transitMs, int networkLatency,
                     Clock::time_point now) {
        advance(now);
        // ENet's RTT ends on the network thread. A busy renderer may defer the
        // application receipt; it limits the view window, not path capacity.
        if (networkLatency < 0)
            return;
        const auto baseline = path.observe(networkLatency, now);
        if (networkLatency > baseline + queueAllowanceMs) {
            if (!delayedSince)
                delayedSince = now;
            ++delayedReceipts;
            // Isolated jitter/loss recovery is not evidence of a full queue.
            // Require persistent delay across several application receipts.
            if (delayedReceipts >= minimumDelayedReceipts &&
                now - *delayedSince >= congestionConfirmation)
                congested(now);
            received = true;
            return;
        }
        delayedSince.reset();
        delayedReceipts = 0;
        if (!received) {
            // A large reliable bootstrap provides a conservative startup rate.
            // Small views cannot reveal capacity and keep the bounded default.
            rate =
                std::clamp(std::max(rate, bytes * 1000.0 / std::max(minimumReceiptMs, transitMs)),
                           minimumRate, maximumRate);
            adjusted = now;
        } else if (adjustable(now)) {
            rate = std::min(maximumRate, rate * increaseFactor);
            adjusted = now;
        }
        received = true;
    }
};
} // namespace isaac::lan
