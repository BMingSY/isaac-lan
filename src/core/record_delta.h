#pragma once
#include <cstddef>
#include <cstdint>
#include <span>
#include <vector>

namespace isaac::core::record_delta {
using Bytes = std::span<const std::uint8_t>;
// A declared collection of opaque state tuples. The first three integers are
// the identity and two grouping keys. Two more integers complete the creation
// header. IRF2 also provides the tick and an optional fixed-point motion
// prefix. The remaining tuple fields are opaque to the compressor.
bool framed(Bytes value);
// One endpoint's last entity delta. Keep only the two entity arrays and their
// patch. The per-recipient prefix, checksum and delivery history stay separate.
class RowCache {
    friend std::vector<std::uint8_t> encode(Bytes, Bytes, RowCache*);
    static constexpr std::size_t limit = 256 * 1024;
    std::uint32_t tick = 0, baseTick = 0;
    std::vector<std::uint8_t> current, prior, patch;
    std::size_t hits = 0;

  public:
    std::size_t reused() const {
        return hits;
    }
};
std::vector<std::uint8_t> encode(Bytes value, Bytes baseline, RowCache* cache = nullptr);
std::vector<std::uint8_t> expand(Bytes patch, Bytes baseline, std::size_t expectedSize);
} // namespace isaac::core::record_delta
