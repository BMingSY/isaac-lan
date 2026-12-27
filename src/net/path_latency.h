#pragma once
#include <algorithm>
#include <chrono>
#include <deque>

namespace isaac::lan {
// A recent path baseline, independent of game-thread/application receipts.
// Sampling buckets bound memory even when many ACKs arrive in one service call.
class PathLatency {
  public:
    using Clock = std::chrono::steady_clock;
    static constexpr auto lifetime = std::chrono::seconds(2);
    static constexpr auto interval = std::chrono::milliseconds(50);

  private:
    struct Sample {
        Clock::time_point at;
        int milliseconds;
    };
    std::deque<Sample> samples;
    int earlyBy = 0;

  public:
    int observe(int milliseconds, Clock::time_point now) {
        while (!samples.empty() && now - samples.front().at >= lifetime)
            samples.pop_front();
        if (milliseconds >= 0) {
            if (!samples.empty() && now - samples.back().at < interval)
                samples.back().milliseconds = std::min(samples.back().milliseconds, milliseconds);
            else
                samples.push_back({now, milliseconds});
        }
        int result = -1, second = -1;
        for (const auto& sample : samples) {
            if (result < 0 || sample.milliseconds < result) {
                second = result;
                result = sample.milliseconds;
            } else if (second < 0 || sample.milliseconds < second)
                second = sample.milliseconds;
        }
        earlyBy = second >= 0 ? second - result : 0;
        return result;
    }
    // A burst within a single service bucket cannot corroborate a path change.
    // Return the slower result from the two most recent independent buckets.
    int recentPair(Clock::time_point now) const {
        if (samples.size() < 2)
            return -1;
        const auto& prior = samples[samples.size() - 2];
        if (now - prior.at >= lifetime)
            return -1;
        return std::max(prior.milliseconds, samples.back().milliseconds);
    }
    // Only soft queue detection tolerates an unusually early bucket.
    int isolatedLead() const {
        return earlyBy;
    }
};
} // namespace isaac::lan
