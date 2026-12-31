#pragma once
#include "net/bulk_transfer.h"
#include "net/compression.h"
#include "net/world_pacing.h"
#include <chrono>
#include <deque>
#include <optional>
#include <ranges>

namespace isaac::lan {
// Entirely network-thread owned. A completed decode is published as a value;
// application acknowledgements still originate from the game thread.
class WorldTransfer {
  public:
    using Clock = std::chrono::steady_clock;
    static constexpr std::size_t maxCachedBytes = 8 * maxWorldSize;
    static constexpr std::size_t maxInFlightBytes = 65536;
    static constexpr std::size_t maxInFlightStates = 16;
    static constexpr auto lostStateAge = std::chrono::milliseconds(500);
    enum class Emission { realTime, reliable, repeated };
    struct Cached {
        std::uint32_t tick;
        std::shared_ptr<const std::vector<std::uint8_t>> bytes;
        std::size_t wireBytes = 0;
        std::size_t tailRepairBytes = 0;
        bool complete = false;
        Emission emission = Emission::realTime;
        Clock::time_point started = Clock::now();
        std::uint32_t revision = 0;
        Clock::time_point transmitted = started, dataSent = started;
        bool probe = false, afterInterruption = false, incomplete = false;
    };
    struct Totals {
        std::uint64_t snapshots = 0, deltas = 0, raw = 0, wire = 0, full = 0, compared = 0;
    } totals;
    double queueMs = 0, compressMs = 0, prefixMs = 0, expandMs = 0;
    struct Trace {
        std::uint32_t tick = 0, base = 0;
        std::size_t raw = 0, wire = 0, full = 0;
        bool delta = false;
    } trace;

  private:
    static constexpr std::uint8_t deltaFlag = 1, stableFlag = 2, cadenceShift = 2;
    std::optional<Cached> baseline, recovery;
    using Flight = std::deque<Cached>;
    using FlightWindow = std::ranges::subrange<Flight::const_iterator>;
    Flight flight, decoded;
    struct Receipt {
        std::uint32_t epoch, tick;
    };
    std::deque<Receipt> retired;
    std::optional<WorldState> pending, sending, assembling;
    std::size_t sent = 0, total = 0;
    std::uint32_t sendingBase = 0, receivingBase = 0, sendEpoch = 0;
    std::optional<std::uint32_t> lastDecoded;
    bool sendingDelta = false, receivingDelta = false, sendingStable = false,
         receivingStable = false;
    Clock::time_point fullAt{}, baselineAt{}, sentAt{};
    std::optional<Clock::time_point> lastInput, resumed, applicationDue, lastMotion;
    WorldPacing pacing;
    int networkLatency = -1;
    unsigned sinceComparison = 0;
    RecordPreference preference;
    std::optional<std::uint32_t> transportReceipt;
    std::uint64_t receivedBytes = 0;
    std::optional<Clock::time_point> singleLoss, protectUntil;

    static constexpr auto receiptSlack = std::chrono::milliseconds(34);
    static constexpr auto congestedInterval = std::chrono::milliseconds(100);
    static constexpr auto interruption = std::chrono::milliseconds(150);
    static constexpr auto anchorLifetime = std::chrono::milliseconds(350);
    bool recentAnchor(Clock::time_point now) const {
        return baseline && transportReceipt && lastInput && now - *lastInput < anchorLifetime &&
               now - baselineAt < anchorLifetime;
    }
    std::chrono::milliseconds roundTrip(int latency) const {
        return std::chrono::milliseconds(std::max({0, latency, networkLatency}));
    }
    bool awaitingDelivery(const Cached& view) const {
        return baseline && view.emission != Emission::reliable && view.complete &&
               transportReceipt && view.tick > *transportReceipt;
    }
    // A view filling the flight window blocks the next one until an ACK
    // or expiry. Compare consecutive views against the recent applied size
    // as well as throughput, since the sender cannot sustain 30 such views/s.
    std::size_t priorLargeViewBytes(const Cached& view) const {
        if (view.wireBytes < maxInFlightBytes || !baseline ||
            baseline->emission == Emission::reliable || baseline->wireBytes < maxInFlightBytes ||
            view.started - baseline->started >= lostStateAge)
            return 0;
        return baseline->wireBytes;
    }
    void baselineAdvanced(Clock::time_point now) {
        baselineAt = now;
        applicationDue.reset();
        if (!transportReceipt)
            pacing.acknowledge(
                baseline->wireBytes,
                std::chrono::duration<double, std::milli>(now - baseline->dataSent).count(),
                networkLatency, now);
        else if (baseline->tick > *transportReceipt)
            pacing.applied(baseline->dataSent, now);
    }
    // A lost realtime view needs no retransmission. Keep the longer timeout for
    // bootstrap, reliable recovery and views the network has already decoded.
    // Use the last shard's send time, since a slow emission can span several RTTs.
    bool expired(const Cached& view, int latency, Clock::time_point now) const {
        if (now - view.started >= lostStateAge)
            return true;
        constexpr auto minimumWait = std::chrono::milliseconds(160);
        return awaitingDelivery(view) &&
               now - view.transmitted >=
                   std::clamp(2 * roundTrip(latency) + receiptSlack, minimumWait, lostStateAge);
    }
    // Preview exactly the prefix next() will retire. Until a send attempt,
    // the entries remain eligible for a late application ACK.
    FlightWindow activeFlight(int latency, Clock::time_point now) const {
        auto first = flight.begin();
        while (first != flight.end() && expired(*first, latency, now))
            ++first;
        return {first, flight.end()};
    }
    // An input after a bidirectional outage can arrive before the next
    // receipt timer. Allow one paced view, even if the previous probe was
    // lost in the same outage. Do not replace a just-transmitted view.
    bool resumeDue(Clock::time_point now) const {
        if (!resumed || flight.empty() || !awaitingDelivery(flight.back()))
            return false;
        const auto& last = flight.back();
        // A paced probe may still be sending its tail when input resumes.
        // Leave time for one publication after the final shard, but do not
        // extend this exception to an unrelated long transfer.
        const auto anchor = last.probe && last.transmitted - *resumed < congestedInterval
                                ? std::max(*resumed, last.transmitted)
                                : *resumed;
        return now - anchor < congestedInterval && now - last.transmitted >= receiptSlack;
    }
    // The first view after a bidirectional gap can sit behind pre-gap
    // receipts for a whole RTT. Allow one more regular-sized publication
    // while input is still flowing. Both consume pacing credit and stay
    // in the cache until actually acknowledged or expired.
    bool followUpDue(Clock::time_point now) const {
        if (flight.empty())
            return false;
        const auto& first = flight.back();
        constexpr auto interval = std::chrono::milliseconds(30);
        // Count the same single trailing repair as in roomForWorldBytes.
        // Its bytes were already charged by permitDatagram.
        // Keep the two-MTU allowance on slow links. A larger first delta
        // qualifies only if its data fits one congestion interval. The
        // initial burst, token debt and total in-flight limit still apply.
        const auto sustainable = static_cast<std::size_t>(
            pacing.bytesPerSecond() * std::chrono::duration<double>(congestedInterval).count());
        const auto dataBudget = std::clamp(sustainable, 2 * datagram::mtu, 3 * datagram::mtu);
        return first.afterInterruption && awaitingDelivery(first) && lastInput &&
               *lastInput > first.transmitted && now - first.transmitted >= interval &&
               now - first.transmitted < congestedInterval &&
               first.wireBytes <= dataBudget + first.tailRepairBytes;
    }
    // During return-path silence the last small view may already be
    // stale by the time the first input comes back. Charge the largest
    // recent datagram against elapsed time at the minimum rate. A view
    // that fits every other tick need not wait the full congestion timer.
    bool smallStream(Clock::time_point now) const {
        if (!recentAnchor(now) || now - *lastInput < interruption ||
            now - baselineAt < interruption || !awaitingDelivery(flight.back()))
            return false;
        const auto elapsed = std::chrono::duration<double>(now - flight.back().transmitted).count();
        const auto interval = std::max(1 / WorldPacing::publicationsPerSecond, elapsed);
        const auto budget = std::min(double(datagram::mtu), interval * WorldPacing::minimumRate);
        const auto fits = [budget](const Cached& view) {
            return view.complete && view.emission != Emission::reliable && view.wireBytes <= budget;
        };
        return fits(*baseline) && std::ranges::all_of(flight, fits);
    }
    bool throttled(int latency, Clock::time_point now) const {
        // An ACK can still promote the decoded delta and avoid a large
        // reliable recovery. The first such receipt fixes the deadline.
        if (applicationDue && now < *applicationDue && now - baselineAt >= lostStateAge &&
            now - fullAt >= lostStateAge)
            return true;
        if (flight.empty())
            return false;
        constexpr auto receiptFloor = std::chrono::milliseconds(200);
        const auto wait = std::max(receiptFloor, 2 * std::chrono::milliseconds(latency));
        return now - flight.front().started > wait && now - sentAt < congestedInterval &&
               !resumeDue(now) && !followUpDue(now) && !smallStream(now);
    }

  public:
    void observeInput(Clock::time_point now) {
        if (lastInput && now - *lastInput >= interruption && !flight.empty()) {
            const auto& oldest = flight.front();
            const auto& latest = flight.back();
            // An ACK can retire the pre-gap view just before input returns.
            // Both a probe and an ordinary view admitted during the silence
            // may still be waiting for delivery. resumeDue guards the tail.
            if ((awaitingDelivery(oldest) && now - oldest.transmitted >= interruption) ||
                (latest.started >= *lastInput && awaitingDelivery(latest)))
                resumed = now;
        }
        lastInput = now;
    }
    void resetSender() {
        for (const auto& value : flight)
            if (value.complete)
                retired.push_back({sendEpoch, value.tick});
        while (retired.size() > 2 * maxInFlightStates)
            retired.pop_front();
        baseline.reset();
        recovery.reset();
        flight.clear();
        pending.reset();
        sending.reset();
        sentAt = {};
        lastMotion.reset();
        lastInput.reset();
        resumed.reset();
        applicationDue.reset();
        pacing = {};
        sinceComparison = 0;
        preference = {};
        transportReceipt.reset();
        receivedBytes = 0;
        singleLoss.reset();
        protectUntil.reset();
    }
    void resetReceiver() {
        decoded.clear();
        assembling.reset();
        lastDecoded.reset();
    }
    void publish(WorldState value) {
        pending = std::move(value);
    }
    bool newerThan(std::uint32_t tick) const {
        return pending && pending->tick > tick;
    }
    double bytesPerSecond() const {
        return pacing.bytesPerSecond();
    }
    void abandon(std::uint32_t tick) {
        std::erase_if(flight, [tick](const auto& value) { return value.tick == tick; });
    }
    bool hasBaseline() const {
        return baseline.has_value();
    }
    std::uint32_t acknowledgedRevision() const {
        return baseline ? baseline->revision : 0;
    }
    std::size_t cachedBytes() const {
        return cachedBytes({flight.begin(), flight.end()});
    }
    std::size_t inFlightBytes() const {
        std::size_t size = 0;
        for (const auto& value : flight)
            size += value.wireBytes;
        return size;
    }
    std::size_t inFlightStates() const {
        return flight.size();
    }
    // Use delivered realtime traffic, not the initial reliable bootstrap or
    // a lost quality report, to decide if full cadence fits this recipient.
    bool compactVisuals() const {
        return baseline && baseline->emission != Emission::reliable &&
               baseline->wireBytes > datagram::mtu &&
               baseline->wireBytes * WorldPacing::publicationsPerSecond > pacing.bytesPerSecond();
    }
    std::size_t optionalBudget() const {
        // Reserve a full cadence of core views before spending spare capacity.
        // A quiet window between two large emissions is not spare bandwidth.
        auto required = baseline ? baseline->wireBytes : 0;
        for (const auto& view : flight)
            required = std::max(required, view.wireBytes);
        const auto budget =
            static_cast<std::size_t>(pacing.bytesPerSecond() / WorldPacing::publicationsPerSecond);
        return std::min(pacing.optionalBudget(), budget - std::min(required, budget));
    }

  private:
    std::size_t cachedBytes(FlightWindow active) const {
        std::size_t size = baseline ? baseline->bytes->capacity() : 0;
        if (recovery)
            size += recovery->bytes->capacity();
        for (const auto& value : active)
            size += value.bytes->capacity();
        for (const auto& value : decoded)
            size += value.bytes->capacity();
        return size;
    }
    bool roomForWorldBytes(FlightWindow active, int latency, Clock::time_point now,
                           bool* probe = nullptr) const {
        if (active.size() >= window(latency))
            return false;
        std::size_t total = 0, onPath = 0;
        bool replaceable = true, hasProbe = false;
        for (const auto& view : active) {
            total += view.wireBytes;
            if (!transportReceipt || view.tick > *transportReceipt) {
                onPath += view.wireBytes;
                replaceable &= awaitingDelivery(view);
                hasProbe |= view.probe;
            }
        }
        // Game-thread ACKs own the compression cache. Network receipts free only
        // the link budget, even when rendering delays the application receipt.
        if (total >= maxInFlightBytes)
            return false;
        auto budget = pacing.flightBudget(latency);
        // Decoding normally needs the last data shard, not the repair that
        // follows it. Allow at most one trailing packet of overlap. All
        // bytes still pay the pacer and the hard in-flight limit.
        if (replaceable && !hasProbe && !active.empty()) {
            const auto& view = active.back();
            const auto coreBudget =
                pacing.bytesPerSecond() * std::chrono::duration<double>(congestedInterval).count();
            if (view.wireBytes <= coreBudget + view.tailRepairBytes)
                budget += view.tailRepairBytes;
        }
        if (!transportReceipt || onPath < budget)
            return true;
        // A burst of lost realtime views can fill the path budget. Permit
        // one fresh probe after the newest view has had a full round trip.
        // Never probe past a reliable transfer.
        if (!replaceable || active.empty())
            return false;
        const auto last = active.back().transmitted;
        auto rtt = roundTrip(latency);
        // A reliable retry can leave ENet's smoothed RTT inflated long
        // after input and transport receipts are moving normally again.
        const bool live = lastInput && *lastInput > last && now - *lastInput < congestedInterval;
        if (live)
            rtt = pacing.probeRtt(rtt, latency, now);
        auto delay = std::max(congestedInterval, rtt + receiptSlack);
        // One large, undecodable group can occupy the entire path. If two
        // independent decode RTTs and fresh input confirm a live path, try
        // one new paced view after the slower measured round trip. The
        // probe itself cannot open another slot.
        if (live && !hasProbe && active.size() == 1 &&
            active.back().wireBytes > 2 * datagram::mtu + active.back().tailRepairBytes) {
            if (const auto recent = pacing.recentDeliveryRtt(now); recent >= 0)
                delay =
                    std::min(delay, std::max(congestedInterval,
                                             std::chrono::milliseconds(std::max(recent, latency))));
        }
        // A gap report can cross one regular publication on its return.
        // It must never open a second slot behind an outstanding probe.
        // Only a report for that probe itself can confirm another loss.
        bool crossed = false;
        if (!hasProbe && active.size() > 1 && active[active.size() - 2].incomplete &&
            awaitingDelivery(active[active.size() - 2])) {
            // A reliable ping may have been retried. Two independent
            // datagram trips can show that the successor has already had
            // time to arrive even while that ping is still outstanding.
            const auto recent = pacing.recentDeliveryRtt(now);
            const auto wait = recent >= 0 ? std::min(recent, latency) : latency;
            crossed = now - last >= std::chrono::milliseconds(wait);
        }
        const bool reported =
            live && (active.back().incomplete || crossed) && now - last >= congestedInterval;
        if ((hasProbe || now - last < delay) && !reported && !resumeDue(now) && !followUpDue(now))
            return false;
        if (probe)
            *probe = true;
        return true;
    }

  public:
    bool permitDatagram(std::size_t bytes, bool inInitialBurst,
                        Clock::time_point now = Clock::now()) {
        if (!inInitialBurst)
            return pacing.consume(bytes, now);
        // next() already admitted the first MTU. Charge the whole group
        // now, then repay it before the next paced packet or publication.
        pacing.reserve(bytes, now);
        return true;
    }
    void observeLatency(int milliseconds) {
        networkLatency = milliseconds;
    }
    void accountDetail(std::size_t bytes) {
        pacing.reserve(bytes, Clock::now());
        totals.wire += bytes;
    }
    bool motionDue(std::size_t wire, Clock::time_point now) const {
        constexpr auto interval = std::chrono::milliseconds(26);
        constexpr auto separation = std::chrono::milliseconds(20);
        // The return path can take another one-way delay to signal recovery.
        // Keep spending only spare tokens while the last anchor is usable by
        // the renderer. Do not wait for a round trip or extend the ACK cache.
        return !pending && !sending && recentAnchor(now) && now - sentAt >= separation &&
               (!lastMotion || now - *lastMotion >= interval) && pacing.canInterleave(wire, now);
    }
    void accountMotion(std::size_t wire, Clock::time_point now) {
        lastMotion = now;
        pacing.reserve(wire, now);
        totals.wire += wire;
    }
    // A tiny view has no parity. Only offer a second datagram when both
    // copies at full cadence together fit even the minimum pacing rate.
    bool protectSingle(std::size_t cost, Clock::time_point now) const {
        return protectUntil && now < *protectUntil && lastInput &&
               now - *lastInput < congestedInterval && pacing.spareForRepair(cost, now) &&
               2 * cost * WorldPacing::publicationsPerSecond <= WorldPacing::minimumRate &&
               inFlightBytes() + 2 * cost <=
                   std::min(maxInFlightBytes, pacing.flightBudget(networkLatency));
    }
    void accountWire(std::uint32_t tick, std::size_t bytes,
                     Emission emission = Emission::realTime) {
        for (auto& value : flight)
            if (value.tick == tick) {
                value.wireBytes = bytes;
                value.emission = emission;
                if (emission != Emission::reliable)
                    pacing.startView(bytes, value.started, priorLargeViewBytes(value));
            }
        if (recovery && recovery->tick == tick) {
            recovery->wireBytes = bytes;
            recovery->emission = emission;
        }
        if (emission == Emission::reliable)
            pacing.reserve(bytes, Clock::now());
    }
    void transmitted(std::uint32_t tick, Clock::time_point now = Clock::now(),
                     std::size_t repairBytes = 0) {
        // A peer can decode before trailing repair packets leave the sender.
        // Measure RTT from the last data packet, but wait for the whole
        // emission before expiring a view or admitting a loss probe.
        auto mark = [&](Cached& value) {
            if (value.tick == tick) {
                value.transmitted = now;
                value.tailRepairBytes = std::min(repairBytes, datagram::mtu);
                if (!repairBytes)
                    value.dataSent = now;
            }
        };
        for (auto& value : flight)
            mark(value);
        if (recovery)
            mark(*recovery);
    }
    std::size_t worldBytes() const {
        std::size_t size = 0;
        for (const auto* value : {&pending, &sending, &assembling})
            if (*value)
                size += (*value)->bytes.capacity();
        return size;
    }
    std::uint64_t oldestMs() const {
        return flight.empty() ? 0
                              : std::chrono::duration_cast<std::chrono::milliseconds>(
                                    Clock::now() - flight.front().started)
                                    .count();
    }
    static std::size_t window(int minimumLatency) {
        const auto pipeline = std::clamp<std::size_t>((std::max(0, minimumLatency) + 32) / 33 + 2,
                                                      4, maxInFlightStates);
        // Missing unreliable views consume no receiver receipt. Reserve room
        // for replacements without making the outstanding byte budget larger.
        return std::min(maxInFlightStates, 2 * pipeline);
    }
    bool canCapture(int latency, bool replacing = false,
                    Clock::time_point now = Clock::now()) const {
        if (pending || sending)
            return false;
        // A replacement retires the unfinished view before sending. Its byte
        // budget must not prevent the producer from supplying that replacement.
        if (replacing)
            return true;
        // Do not drain per-player events into a snapshot which will spend the
        // congestion interval sitting in pending. Sample when the send can run.
        if (!pacing.canCapture(now))
            return false;
        const auto ready = [&](Clock::time_point at) {
            if (throttled(latency, at))
                return false;
            const auto active = activeFlight(latency, at);
            return roomForWorldBytes(active, latency, at) && cachedBytes(active) < maxCachedBytes;
        };
        if (ready(now))
            return true;
        // A gap report can set a probe deadline right on a simulation
        // boundary. Allow one service cycle for posting capture demand and
        // one for receiving the game thread's result. Only the producer
        // looks ahead. next() still checks the actual clock and all limits.
        constexpr auto lead = 2 * WorldPacing::serviceInterval;
        if (flight.empty() || !lastInput)
            return false;
        const auto& last = flight.back();
        const auto due = last.transmitted + congestedInterval;
        if (last.probe || now >= due || due - now > lead || *lastInput <= last.transmitted ||
            !awaitingDelivery(last))
            return false;
        const bool reported =
            last.incomplete || (flight.size() > 1 && flight[flight.size() - 2].incomplete);
        return reported && ready(due);
    }
    bool incomplete(std::uint32_t tick) {
        if (flight.empty() || !awaitingDelivery(flight.back()))
            return false;
        auto* view = &flight.back();
        if (view->tick != tick && flight.size() > 1 && !view->probe)
            view = &flight[flight.size() - 2];
        if (view->tick != tick || view->incomplete || !awaitingDelivery(*view))
            return false;
        view->incomplete = true;
        return true;
    }
    std::optional<double> delivered(std::uint32_t tick, std::uint64_t bytes,
                                    std::uint64_t milliseconds,
                                    Clock::time_point now = Clock::now()) {
        if (transportReceipt && tick <= *transportReceipt)
            return {};
        const auto found = std::find_if(flight.begin(), flight.end(), [&](const Cached& item) {
            return item.tick == tick && item.complete;
        });
        // An application receipt on the other channel may already have retired this entry.
        const Cached* view = found != flight.end() ? &*found : nullptr;
        if (!view && baseline && baseline->tick == tick)
            view = &*baseline;
        if (!view)
            return {};
        const auto ms = std::chrono::duration<double, std::milli>(now - view->dataSent).count();
        // A skipped ACK alone does not prove loss. The cumulative receiver
        // count must have advanced by *only* the current datagram despite
        // another whole view on the path. Exclude stalls and repeated copies.
        if (found != flight.end() && found != flight.begin() &&
            view->emission == Emission::realTime && view->wireBytes <= datagram::mtu &&
            bytes > receivedBytes && bytes - receivedBytes == view->wireBytes) {
            constexpr auto lossWindow = std::chrono::seconds(2);
            const auto& previous = *std::prev(found);
            if (awaitingDelivery(previous) && previous.wireBytes <= datagram::mtu &&
                now - previous.transmitted < 2 * congestedInterval) {
                if (singleLoss && now - *singleLoss < lossWindow)
                    protectUntil = now + lossWindow;
                singleLoss = now;
            }
        }
        receivedBytes = bytes;
        // Receipt is generated on the network thread before Lua applies the world.
        // A queued relay can delay these probes without changing ENet's smoothed RTT.
        if (!transportReceipt)
            pacing.acknowledge(view->wireBytes, ms, networkLatency, now);
        pacing.delivery(bytes, milliseconds, static_cast<int>(ms), now);
        if (baseline && tick > baseline->tick && !applicationDue &&
            now - baselineAt >= lostStateAge - receiptSlack) {
            applicationDue = now + receiptSlack;
            // If input kept moving through the last data shard, the game
            // can still ACK a large delta even when its first ACK is lost.
            // Cover the receiver's one early repeat, never the 100 ms timer.
            if (view->wireBytes > datagram::mtu && lastInput && *lastInput > view->dataSent &&
                now - *lastInput < congestedInterval)
                *applicationDue += AppliedReceiptTimer::earlyRepeat;
        }
        transportReceipt = tick;
        resumed.reset();
        return ms;
    }
    bool acknowledge(std::uint32_t epoch, std::uint32_t tick,
                     Clock::time_point now = Clock::now()) {
        if (epoch < sendEpoch)
            return false;
        const auto found = std::find_if(flight.begin(), flight.end(), [tick](const auto& value) {
            return value.tick == tick && value.complete;
        });
        if (epoch == sendEpoch && recovery && recovery->tick == tick &&
            (!baseline || tick > baseline->tick)) {
            baseline = std::move(recovery);
            recovery.reset();
            baselineAdvanced(now);
            while (!flight.empty() && flight.front().tick <= tick)
                flight.pop_front();
            return true;
        }
        if (found == flight.end() &&
            std::any_of(retired.begin(), retired.end(), [&](const auto& value) {
                return value.epoch == epoch && value.tick == tick;
            }))
            return false;
        if ((found == flight.end() || epoch != sendEpoch || (baseline && tick <= baseline->tick)))
            return false;
        baseline = *found;
        baselineAdvanced(now);
        flight.erase(flight.begin(), std::next(found));
        return true;
    }
    void epoch(std::uint32_t value) {
        sendEpoch = value;
    }
    void retainRecovery() {
        if (!flight.empty())
            recovery = flight.back();
    }
    std::optional<Writer> next(StateCompression& codec, int minimumLatency,
                               Clock::time_point now = Clock::now(),
                               core::record_delta::RowCache* cache = nullptr) {
        if (!sending && pending) {
            // Reduce publication frequency when receipts fall behind. Keep
            // parity groups intact instead of throttling individual datagrams.
            if (throttled(minimumLatency, now))
                return {};
            // Bound outstanding work even on a lossy link. Dropping a receipt
            // must not hold this window forever, but retiring every old frame
            // immediately would flood a congested path with newer snapshots.
            const auto active = activeFlight(minimumLatency, now);
            bool probing = false;
            const bool ready = pacing.ready(datagram::mtu, now) &&
                               roomForWorldBytes(active, minimumLatency, now, &probing) &&
                               cachedBytes(active) + pending->bytes.capacity() <= maxCachedBytes;
            // Apply backoff to subsequent admissions. The current view
            // was already authorized by canCapture at the previous rate.
            // Fresh input proves that the reverse path is still alive.
            if (active.begin() != flight.cbegin() && baseline && now - baselineAt >= lostStateAge &&
                lastInput && now - *lastInput < congestedInterval &&
                std::any_of(flight.cbegin(), active.begin(), [&](const Cached& view) {
                    return awaitingDelivery(view) && *lastInput > view.transmitted;
                }))
                pacing.expiredDelivery(now, lostStateAge);
            if (active.begin() != flight.cbegin())
                flight.erase(flight.cbegin(), active.begin());
            if (!ready)
                return {};
            const bool afterInterruption = resumed && now - *resumed < congestedInterval;
            resumed.reset();
            sending = std::move(pending);
            queueMs =
                sending->queuedAt == Clock::time_point{}
                    ? 0
                    : std::chrono::duration<double, std::milli>(now - sending->queuedAt).count();
            pending.reset();
            sent = 0;
            const auto began = Clock::now();
            sentAt = now;
            sendingStable = !sending->stable.empty();
            if (sendingStable) {
                Writer bundle(Message::world, sizeof(std::uint32_t) + sending->stable.size() +
                                                  sending->bytes.size());
                bundle.bytes.clear(); // Payload only, without a message tag.
                bundle.blob(sending->stable);
                bundle.bytes.insert(bundle.bytes.end(), sending->bytes.begin(),
                                    sending->bytes.end());
                sending->bytes = std::move(bundle.bytes);
                sending->stable.clear();
            }
            auto raw = std::make_shared<const std::vector<std::uint8_t>>(std::move(sending->bytes));
            std::vector<std::uint8_t> full;
            std::size_t fullSize = 0;
            sendingDelta = false;
            sendingBase = 0;
            prefixMs = 0;
            // During a bidirectional blackout even the first new delta may
            // be a full RTT away from its game ACK when the old prefix ages
            // out. Give just its successor one last use of that prefix. Never
            // extend the timer on a silent path, at bootstrap or indefinitely.
            const bool recovering =
                baseline && !flight.empty() && flight.back().afterInterruption &&
                awaitingDelivery(flight.back()) && lastInput &&
                *lastInput > flight.back().transmitted && now - *lastInput < congestedInterval &&
                now - baselineAt < lostStateAge + congestedInterval + receiptSlack;
            const bool keyframe = now - fullAt >= lostStateAge &&
                                  (!baseline || (now - baselineAt >= lostStateAge && !recovering));
            if (baseline && !keyframe) {
                const auto prefixBegan = Clock::now();
                // A fragmented view competes with the next publication on a
                // constrained link. Spend extra work on its record patch only,
                // without slowing down peers that can sustain two full packets.
                constexpr double fragmentedRate =
                    2 * datagram::mtu * WorldPacing::publicationsPerSecond;
                const auto effort = pacing.bytesPerSecond() < fragmentedRate
                                        ? compression::Effort::compact
                                        : compression::Effort::standard;
                auto delta =
                    codec.compressWorld(*raw, *baseline->bytes, &preference, cache, effort);
                prefixMs =
                    std::chrono::duration<double, std::milli>(Clock::now() - prefixBegan).count();
                full = std::move(delta);
                sendingDelta = true;
                sendingBase = baseline->tick;
            }
            // Usually the acknowledged prefix wins. Sample the alternative
            // periodically, and immediately after reset or poor compression.
            constexpr unsigned comparisonInterval = 30;
            constexpr std::size_t poorPrefixNumerator = 3, poorPrefixDenominator = 4;
            const bool compare =
                !sendingDelta || !sinceComparison || sinceComparison >= comparisonInterval ||
                full.size() >= raw->size() * poorPrefixNumerator / poorPrefixDenominator;
            if (compare) {
                auto independent = codec.compressWorld(*raw);
                fullSize = independent.size();
                if (!sendingDelta || independent.size() <= full.size()) {
                    full = std::move(independent);
                    sendingDelta = false;
                    sendingBase = 0;
                }
                sinceComparison = 1;
            } else {
                ++sinceComparison;
            }
            if (!sendingDelta) {
                preference = {};
                fullAt = now;
            }
            totals.raw += raw->size();
            trace = {sending->tick, sendingBase, raw->size(), full.size(), fullSize, sendingDelta};
            totals.full += fullSize;
            if (fullSize)
                totals.compared += full.size();
            totals.wire += full.size();
            ++totals.snapshots;
            totals.deltas += sendingDelta;
            sending->bytes = std::move(full);
            sendEpoch = sending->epoch;
            flight.push_back({sending->tick, std::move(raw), sending->bytes.size()});
            flight.back().started = flight.back().transmitted = flight.back().dataSent = now;
            flight.back().revision = sending->revision;
            flight.back().probe = probing;
            flight.back().afterInterruption = afterInterruption;
            compressMs = std::chrono::duration<double, std::milli>(Clock::now() - began).count();
        }
        if (!sending)
            return {};
        const auto& value = *sending;
        constexpr auto headerBytes = 1 + 8 * sizeof(std::uint32_t) + 4;
        Writer w(Message::world, headerBytes + value.bytes.size());
        w.u32(value.tick);
        w.u32(sent);
        w.u32(value.bytes.size());
        if (!sent) {
            w.u32(value.epoch);
            w.u8((sendingDelta ? deltaFlag : 0) | (sendingStable ? stableFlag : 0) |
                 (value.inputCadence.encode() << cadenceShift));
            w.u32(sendingBase);
            w.u32(value.revision);
            w.u8(value.connected);
            w.u8(value.pauseOwner);
            w.u8(value.paused);
            w.u32(value.inputSequence);
        }
        const auto chunk = std::span<const std::uint8_t>(value.bytes);
        w.blob(chunk);
        sent += chunk.size();
        if (sent == value.bytes.size()) {
            flight.back().complete = true;
            sending.reset();
        }
        return w;
    }
    std::optional<WorldState> receive(Reader& r, StateCompression& codec) {
        const auto tick = r.u32(), offset = r.u32(), size = r.u32();
        if (!offset) {
            if (!size || size > maxWorldSize + StateCompression::headerSize)
                throw std::runtime_error("Invalid world state header");
            assembling = WorldState{};
            assembling->tick = tick;
            assembling->epoch = r.u32();
            const auto mode = r.u8();
            receivingBase = r.u32();
            if (!(mode & deltaFlag) && receivingBase)
                throw std::runtime_error("Invalid world encoding header");
            receivingDelta = (mode & deltaFlag) != 0;
            receivingStable = (mode & stableFlag) != 0;
            assembling->inputCadence = InputCadence::decode(mode >> cadenceShift);
            assembling->revision = r.u32();
            assembling->connected = r.u8();
            assembling->pauseOwner = r.u8();
            const auto paused = r.u8();
            if (!(assembling->connected & 1) || assembling->connected > allPlayersMask ||
                assembling->pauseOwner >= maxPlayers || paused > 1)
                throw std::runtime_error("Invalid world roster");
            assembling->paused = paused != 0;
            assembling->inputSequence = r.u32();
            total = size;
        }
        if (!assembling || assembling->tick != tick || total != size)
            throw std::runtime_error("Invalid world state chunk");
        const auto bytes = r.blobView(maxWorldSize + StateCompression::headerSize);
        if (offset || bytes.size() != total)
            throw std::runtime_error("Invalid datagram world size");
        r.finish();
        if (lastDecoded && tick <= *lastDecoded) {
            assembling.reset();
            return {};
        }
        const auto began = Clock::now();
        if (receivingDelta) {
            const auto found = std::find_if(decoded.begin(), decoded.end(), [&](const auto& value) {
                return value.tick == receivingBase;
            });
            if (found == decoded.end()) {
                assembling.reset();
                return {};
            }
            assembling->bytes = codec.expandWorld(bytes, *found->bytes);
        } else
            assembling->bytes = codec.expandWorld(bytes);
        expandMs = std::chrono::duration<double, std::milli>(Clock::now() - began).count();
        decoded.push_back(
            {tick, std::make_shared<const std::vector<std::uint8_t>>(assembling->bytes)});
        while (decoded.size() > 2 * maxInFlightStates || cachedBytes() > maxCachedBytes)
            decoded.pop_front();
        lastDecoded = tick;
        auto result = std::move(assembling);
        assembling.reset();
        if (receivingStable) {
            Reader bundle(result->bytes);
            result->stable = bundle.blob(maxWorldSize);
            const auto offset = sizeof(std::uint32_t) + result->stable.size();
            if (result->stable.empty() || offset >= result->bytes.size())
                throw std::runtime_error("Invalid world dependency payload");
            result->bytes.erase(result->bytes.begin(), result->bytes.begin() + offset);
        }
        return result;
    }
};
} // namespace isaac::lan
