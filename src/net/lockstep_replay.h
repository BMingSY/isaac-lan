#pragma once
#include "net/protocol.h"
#include <deque>
#include "core/zstd.h"

namespace isaac::lan {
// The original Start (including its archive, if any) is the only baseline
// shared by every simulator. A floor autosave is not an exact game snapshot.
class LockstepHistory {
    struct Record {
        Writer packet;
        std::uint64_t digest = 0;
    };
    // Keep the live tail mutable. Older completed frames are immutable and
    // accessed in sequence, except for replay cursors checking a proof.
    static constexpr std::size_t blockFrames = 128, maxBlock = 1024 * 1024;
    struct Block {
        std::size_t rawSize;
        std::vector<std::uint8_t> data;
        std::size_t cost() const {
            return sizeof(Block) + data.capacity();
        }
    };
    std::deque<Block> blocks;
    std::deque<Record> frames;
    mutable std::optional<compression::Zstd> codec;
    bool compressionFailed = false;
    mutable std::vector<Record> cache;
    mutable std::uint32_t cacheTick = 0;
    std::uint32_t tail() const {
        return first + blocks.size() * blockFrames;
    }
    static std::size_t cost(const Record& record) {
        return sizeof(Record) + record.packet.bytes.capacity();
    }
    void freeze() {
        if (frames.size() < 2 * blockFrames)
            return;
        Writer packed(Message::lockstepFrame);
        std::size_t removed = 0;
        for (size_t i = 0; i < blockFrames; ++i) {
            const auto& frame = frames[i];
            packed.u64(frame.digest);
            packed.blob(frame.packet.bytes);
            removed += cost(frame);
        }
        if (packed.bytes.size() > maxBlock)
            return;
        if (!codec)
            codec.emplace();
        Block block{packed.bytes.size(), codec->compress(packed.bytes, maxBlock)};
        blocks.push_back(std::move(block));
        bytes = bytes - removed + blocks.back().cost();
        frames.erase(frames.begin(), frames.begin() + blockFrames);
    }
    const Record& get(std::uint32_t tick) const {
        if (tick >= tail())
            return frames.at(tick - tail());
        if (tick < first)
            throw std::out_of_range("Expired replay tick");
        const auto index = (tick - first) / blockFrames;
        const auto start = first + index * blockFrames;
        if (cache.empty() || cacheTick != start) {
            const auto& block = blocks.at(index);
            const auto raw = codec->expand(block.data, block.rawSize, maxBlock);
            Reader reader(raw);
            reader.u8();
            std::vector<Record> next;
            next.reserve(blockFrames);
            for (size_t i = 0; i < blockFrames; ++i) {
                const auto digest = reader.u64();
                Writer frame(Message::lockstepFrame);
                frame.bytes = reader.blob(maxBlock);
                next.push_back({std::move(frame), digest});
            }
            reader.finish();
            cache.swap(next);
            cacheTick = start;
        }
        return cache.at(tick - start);
    }
    std::size_t bytes = 0;
    std::uint32_t first = 0;
    static constexpr std::size_t defaultBudget = 64 * 1024 * 1024;
    const std::size_t budget;

  public:
    explicit LockstepHistory(std::size_t limit = defaultBudget) : budget(limit) {}
    std::uint32_t startEpoch = 0;
    bool contains(std::uint32_t tick) const {
        return tick >= first && tick < tail() + frames.size();
    }
    bool available(std::uint32_t cursor, std::uint32_t next) const {
        return cursor >= first && cursor <= next && next == tail() + frames.size();
    }
    const Writer& append(std::uint32_t tick, Writer packet) {
        if (tick != tail() + frames.size())
            throw std::runtime_error("Lockstep history gap");
        const auto cost = sizeof(Record) + packet.bytes.capacity();
        if (cost > budget)
            throw std::runtime_error("Lockstep frame exceeds replay budget");
        // Compression is an optimization. Preserve the exact uncompressed
        // tail and normal eviction semantics if a codec cannot be initialized.
        if (!compressionFailed) {
            try {
                freeze();
            } catch (const std::runtime_error&) {
                compressionFailed = true;
            }
        }
        bytes += cost;
        frames.push_back({std::move(packet)});
        while (bytes > budget && !blocks.empty()) {
            bytes -= blocks.front().cost();
            blocks.pop_front();
            first += blockFrames;
        }
        while (bytes > budget) {
            bytes -= sizeof(Record) + frames.front().packet.bytes.capacity();
            frames.pop_front();
            ++first;
        }
        return frames.back().packet;
    }
    const Writer& at(std::uint32_t tick) const {
        return get(tick).packet;
    }
    void complete(std::uint32_t tick, std::uint64_t value) {
        frames.at(tick - tail()).digest = value;
    }
    std::uint64_t digest(std::uint32_t tick) const {
        return get(tick).digest;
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
