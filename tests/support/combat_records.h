#pragma once
#include "core/state_codec.h"
#include <cmath>
#include <numbers>
#include <string>

namespace isaac::tests::records {
using Buffer = std::vector<std::uint8_t>;
inline Buffer framed(std::uint32_t tick, const isaac::state_codec::Writer& rows) {
    Buffer bytes{'I', 'R', 'F', 2};
    for (int shift = 24; shift >= 0; shift -= 8)
        bytes.push_back(static_cast<std::uint8_t>(tick >> shift));
    bytes.insert(bytes.end(), {0, 0, 0, 1, 0});
    bytes.insert(bytes.end(), rows.data().begin(), rows.data().end());
    return bytes;
}
inline Buffer frame(const std::vector<int>& ids, unsigned tick, bool floatSeed = false) {
    isaac::state_codec::Writer rows;
    rows.array(ids.size());
    for (const int id : ids) {
        rows.array(8);
        for (const std::int64_t field :
             std::array<std::int64_t, 4>{id, id % 2, id == 4 ? tick : 0, 0})
            rows.number(field);
        const std::int64_t seed = id % 3 ? id : (std::int64_t{1} << 40) + id;
        if (floatSeed)
            rows.number(static_cast<double>(seed));
        else
            rows.number(seed);
        rows.array(2);
        rows.number(static_cast<double>(id) + tick / 16.);
        rows.number(id % 3 == 0 ? -0.0 : 0.0);
        rows.boolean(id == 9 && tick != 0);
        rows.string(id == 7 && tick == 8 ? "changed shape" : std::string(48, 'x'));
    }
    return framed(tick, rows);
}
// Independent IRF2 producer. The velocities cover all four quadrants and
// positions advance by Q10 / Q6 = 16 units per tick of the reference gap.
inline Buffer burst(unsigned tick, bool irregular = false, bool turn = false, bool rotate = false) {
    constexpr int count = 64;
    isaac::state_codec::Writer rows;
    rows.array(count);
    for (int i = 0; i < count; ++i) {
        rows.array(7);
        for (int field : {i + 1, 9, 0, 0, i + 1701})
            rows.number(std::int64_t(field));
        const double angle = 2 * std::numbers::pi * (irregular ? (i * i) % count : i) / count;
        const int vx = std::lround(4096 * std::cos(angle)),
                  vy = std::lround(4096 * std::sin(angle));
        std::string pair;
        for (auto value : {320 * 64 + static_cast<int>(tick) * vx / 16,
                           240 * 64 + static_cast<int>(tick) * vy / 16 + (turn && i == 2 ? 251 : 0),
                           turn && i == 2 ? -vx : (rotate ? -vy : vx), rotate ? vx : vy}) {
            for (int shift = 24; shift >= 0; shift -= 8)
                pair.push_back(static_cast<char>(static_cast<std::uint32_t>(value) >> shift));
        }
        rows.string(pair);
        rows.boolean(false);
    }
    return framed(tick, rows);
}
} // namespace isaac::tests::records
