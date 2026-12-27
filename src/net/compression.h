#pragma once
#include "core/record_delta.h"
#include "core/zstd.h"
#include <cstddef>
#include <cstdint>
#include <memory>
#include <span>
#include <vector>

namespace isaac::lan {
// Per-sender evidence. Never make one peer's baseline or encoder choice
// depend on the order in which other peers use the compression context.
class RecordPreference {
    static constexpr unsigned warmup = 8, compareInterval = 30;
    static constexpr std::size_t dense = 64 * 1024, smallPatch = 2 * 1024;
    static constexpr std::size_t savingDivisor = 5, growthDivisor = 4;
    unsigned wins = 0;
    std::size_t last = 0;

  public:
    bool prefer(std::size_t size, std::size_t base) const {
        return wins >= warmup && wins < warmup + compareInterval && size >= dense && base >= dense;
    }
    bool comparable(std::size_t bytes) const {
        return bytes <= smallPatch && bytes <= last + last / growthDivisor;
    }
    void observe(std::size_t packed, std::size_t ordinary) {
        if (packed > smallPatch ||
            (ordinary && packed * savingDivisor > ordinary * (savingDivisor - 1))) {
            *this = {};
            return;
        }
        if (wins >= warmup + compareInterval)
            wins = warmup;
        ++wins;
        last = packed;
    }
};
// Bounded checksummed Zstd frames, optionally referencing an acknowledged view.
// The DEFLATE/XPRESS readers remain for previous trace archives.
class StateCompression {
    struct Impl;
    std::unique_ptr<Impl> impl;

  public:
    static constexpr std::size_t headerSize = 5;
    enum Mode : std::uint8_t { raw, xpress, deflate, zstd, zstdPrefix, records, recordsPrefix };
    StateCompression();
    explicit StateCompression(std::size_t limit);
    ~StateCompression();
    std::vector<std::uint8_t> compress(std::span<const std::uint8_t> bytes,
                                       std::span<const std::uint8_t> baseline = {},
                                       compression::Effort effort = compression::Effort::standard);
    std::vector<std::uint8_t>
    compressWorld(std::span<const std::uint8_t> bytes, std::span<const std::uint8_t> baseline = {},
                  RecordPreference* preference = nullptr,
                  core::record_delta::RowCache* cache = nullptr,
                  compression::Effort effort = compression::Effort::standard);
    std::vector<std::uint8_t> expandWorld(std::span<const std::uint8_t> bytes,
                                          std::span<const std::uint8_t> baseline = {});
    std::vector<std::uint8_t> expand(std::span<const std::uint8_t> bytes,
                                     std::span<const std::uint8_t> baseline = {});
};
} // namespace isaac::lan
