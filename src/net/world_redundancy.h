#pragma once
#include "net/datagram_protocol.h"
#include "net/world_shards.h"
#include <chrono>

namespace isaac::lan {
// Receiver evidence, not application ACK gaps: a slow game thread may skip
// intact views. Reduce parity only after sustained clean shard delivery.
class WorldRedundancy {
  public:
    using Clock = std::chrono::steady_clock;
    static constexpr auto feedbackExpiry = std::chrono::seconds(2);
    static constexpr auto cleanInterval = std::chrono::seconds(3);
    static constexpr auto detailPause = std::chrono::seconds(1);
    static constexpr std::uint32_t cleanViews = 90;

  private:
    WorldShards::Quality previous;
    std::optional<Clock::time_point> received;
    std::optional<Clock::time_point> impaired, discarded, lastBoost;
    std::optional<Clock::time_point> lastIncomplete;
    std::uint32_t completedSinceLoss = 0;
    Clock::time_point cleanAt{};
    std::uint32_t clean = 0;

  public:
    void penalize(Clock::time_point now) {
        clean = 0;
        cleanAt = now;
        impaired = now;
    }
    void observe(WorldShards::Quality value, Clock::time_point now) {
        if (value.repaired > value.completed)
            throw std::runtime_error("Invalid shard quality");
        if (value.completed < previous.completed || value.repaired < previous.repaired ||
            value.discarded < previous.discarded)
            return; // Reordered cumulative feedback.
        if ((received && now - *received >= feedbackExpiry) ||
            value.repaired != previous.repaired || value.discarded != previous.discarded)
            penalize(now);
        else if (!received)
            cleanAt = now;
        else
            clean += value.completed - previous.completed;
        if (value.discarded > previous.discarded) {
            discarded = lastIncomplete = now;
            completedSinceLoss = 0;
        } else if (!received || now - *received >= feedbackExpiry)
            completedSinceLoss = 0;
        else
            completedSinceLoss += value.completed - previous.completed;
        previous = value;
        received = now;
    }
    // Unfragmented sessions may never send quality reports. Once available,
    // the same cumulative evidence gates optional bytes at capture and send.
    std::size_t detailBudget(std::size_t spare, Clock::time_point now) const {
        if ((received && now - *received >= feedbackExpiry) ||
            (impaired && now - *impaired < detailPause))
            return 0;
        if (impaired && now - *impaired < cleanInterval)
            return spare / 2;
        return spare;
    }
    static constexpr auto feedbackInterval = std::chrono::milliseconds(500);
    // On a rate-limited link, three smaller data pieces still tolerate one
    // erasure but need a smaller parity packet. Fall back after any discard.
    bool splitPair(std::size_t bytes, double rate, Clock::time_point now) const {
        constexpr unsigned minimumCompletions = 8;
        constexpr double packetSeconds = 0.025;
        return WorldShards::canSplit(bytes) && rate * packetSeconds < bytes && received &&
               now - *received < feedbackExpiry && completedSinceLoss >= minimumCompletions &&
               (!lastIncomplete || now - *lastIncomplete >= detailPause);
    }
    // Reordering can report a successful repair even on a healthy path.
    // Spend an extra shard on small views only after incomplete delivery,
    // at most once per feedback interval, within a bounded pacing cost.
    std::size_t selectParity(std::size_t bytes, double rate, Clock::time_point now) {
        if (!WorldShards::smallView(bytes))
            return parity(now);
        constexpr double maxRepairSeconds = 0.04;
        if (bytes <= WorldShards::shardSize || !discarded || now - *discarded >= feedbackInterval ||
            (lastBoost && now - *lastBoost < feedbackInterval) ||
            rate * maxRepairSeconds < datagram::mtu)
            return 1;
        lastBoost = now;
        discarded.reset();
        return WorldShards::parityShards;
    }
    std::size_t parity(Clock::time_point now) const {
        return received && now - *received < feedbackExpiry && clean >= cleanViews &&
                       now - cleanAt >= cleanInterval
                   ? 1
                   : WorldShards::parityShards;
    }
};
} // namespace isaac::lan
