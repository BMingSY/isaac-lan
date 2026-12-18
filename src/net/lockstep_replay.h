#pragma once
#include "net/protocol.h"
#include <deque>

namespace isaac::lan {
// The original Start (including its archive, if any) is the only baseline
// shared by every simulator. A floor autosave is not an exact game snapshot.
class LockstepHistory {
    struct Record {
        Writer packet;
        std::uint64_t digest = 0;
    };
    std::deque<Record> frames;
    std::size_t bytes = 0;
    std::uint32_t first = 0;
    static constexpr std::size_t defaultBudget = 64 * 1024 * 1024;
    const std::size_t budget;

  public:
    explicit LockstepHistory(std::size_t limit = defaultBudget) : budget(limit) {}
    std::uint32_t startEpoch = 0;
    bool contains(std::uint32_t tick) const {
        return tick >= first && tick - first < frames.size();
    }
    bool available(std::uint32_t cursor, std::uint32_t next) const {
        return cursor >= first && cursor <= next && next - first == frames.size();
    }
    const Writer& append(std::uint32_t tick, Writer packet) {
        if (tick != first + frames.size())
            throw std::runtime_error("Lockstep history gap");
        const auto cost = sizeof(Record) + packet.bytes.capacity();
        if (cost > budget)
            throw std::runtime_error("Lockstep frame exceeds replay budget");
        bytes += cost;
        frames.push_back({std::move(packet)});
        while (bytes > budget) {
            bytes -= sizeof(Record) + frames.front().packet.bytes.capacity();
            frames.pop_front();
            ++first;
        }
        return frames.back().packet;
    }
    const Writer& at(std::uint32_t tick) const {
        return frames.at(tick - first).packet;
    }
    void complete(std::uint32_t tick, std::uint64_t value) {
        frames.at(tick - first).digest = value;
    }
    std::uint64_t digest(std::uint32_t tick) const {
        return frames.at(tick - first).digest;
    }
};

// Host-side replay credit is returned by simulated frames, not transport
// receipts. A slow reader cannot fill an unbounded queue or block live peers.
struct ReplayCursor {
    static constexpr std::uint32_t window = 48;
    static constexpr std::uint32_t reportPeriod = 8;
    static constexpr std::uint32_t maxProofAge = 12;
    std::uint32_t sent = 0, consumed = 0, verified = 0;
    bool fallback = false;

    explicit ReplayCursor(std::uint32_t next = 0) : sent(next), consumed(next) {}
    bool canSend(std::uint32_t next) const {
        return sent < next && sent - consumed < window;
    }
    void acknowledge(std::uint32_t cursor, std::uint64_t proof, const LockstepHistory& history) {
        if (cursor <= consumed || cursor > sent)
            throw std::runtime_error("Invalid replay acknowledgement");
        consumed = cursor;
        if (!history.contains(cursor - 1) || history.digest(cursor - 1) != proof) {
            fallback = true;
        } else if (proof)
            verified = cursor;
    }
    bool caughtUp(std::uint32_t next) const {
        return !fallback && verified && sent == next && next - verified <= maxProofAge;
    }
};
} // namespace isaac::lan
