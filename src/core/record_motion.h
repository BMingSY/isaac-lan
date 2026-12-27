#pragma once
#include "core/state_codec.h"
#include <cstdlib>
#include <optional>

namespace isaac::core::record_motion {
// IRF2 record body starts with a string of four signed big-endian words
// followed by false. The application decides which rows supply this prefix.
using Bytes = std::span<const std::uint8_t>;
using Mutable = std::span<std::uint8_t>;
using Word = std::int64_t;
struct Vector {
    Word x, y;
    Vector operator+(Vector b) const {
        return {x + b.x, y + b.y};
    }
    Vector operator-(Vector b) const {
        return {x - b.x, y - b.y};
    }
};
struct Motion {
    Vector position, velocity;
};
constexpr unsigned header = 3, wordBytes = 4, vectorBytes = 2 * wordBytes,
                   payload = 2 * vectorBytes;
constexpr unsigned velocityRatio = 16; // position Q6, velocity Q10
inline bool packed(Bytes body) {
    using state_codec::Tag;
    return body.size() > header + payload && body[0] == static_cast<unsigned>(Tag::string) &&
           body[1] == 0 && body[2] == payload &&
           body[header + payload] == static_cast<unsigned>(Tag::falseValue);
}
inline Motion read(Bytes body) {
    auto word = [&](unsigned offset) -> Word {
        std::uint32_t result = 0;
        for (unsigned i = 0; i < wordBytes; ++i)
            result = (result << 8) | body[header + offset + i];
        return std::bit_cast<std::int32_t>(result);
    };
    return {{word(0), word(wordBytes)}, {word(vectorBytes), word(vectorBytes + wordBytes)}};
}
inline Word rounded(Word value, Word divisor) {
    return (value + (value < 0 ? -divisor / 2 : divisor / 2)) / divisor;
}
// Change just the predictor of the existing byte residual. The correction is
// exact even on abrupt turns, while stationary lanes cost no extra masks.
template <bool restoring> inline void predict(Mutable bytes, Bytes reference, Motion motion) {
    unsigned cursor = header;
    for (Word value :
         {motion.position.x, motion.position.y, motion.velocity.x, motion.velocity.y}) {
        const auto bits = static_cast<std::uint32_t>(value);
        for (unsigned j = wordBytes; j; --j, ++cursor) {
            const auto expected = static_cast<std::uint8_t>(bits >> ((j - 1) * 8));
            const int delta = int(expected) - reference[cursor];
            bytes[cursor] += restoring ? delta : -delta;
        }
    }
}
// A run of new records shares one launch pattern. The first two samples
// determine its rotation; rotating the position difference also handles
// launches that have travelled before the first delivered view.
struct Turn {
    static constexpr Word unit = 1 << 16;
    static constexpr Word limit = 2 * unit;
    Word cosine, sine;
    static std::optional<Turn> from(Vector a, Vector b) {
        // Bound both products before scaling and reject unstable tiny vectors.
        constexpr Word maximum = 1 << 20, minimum = 128;
        for (Word n : {a.x, a.y, b.x, b.y})
            if (std::abs(n) > maximum)
                return {};
        const auto length = a.x * a.x + a.y * a.y;
        if (length < minimum * minimum)
            return {};
        const auto dot = a.x * b.x + a.y * b.y, cross = a.x * b.y - a.y * b.x;
        if (std::abs(dot) > length * 2 || std::abs(cross) > length * 2)
            return {};
        return Turn{rounded(dot * unit, length), rounded(cross * unit, length)};
    }
    Vector rotate(Vector v) const {
        return {rounded(v.x * cosine - v.y * sine, unit), rounded(v.x * sine + v.y * cosine, unit)};
    }
    Motion next(Motion a, Motion b) const {
        return {b.position + rotate(b.position - a.position), rotate(b.velocity)};
    }
};
// Fit one change of direction and speed to a group of retained records.
// Only the velocity prediction changes. The current position and velocity
// still round-trip exactly, including outliers and abrupt changes of course.
constexpr unsigned maxTicks = 30;
template <bool restoring>
inline void advance(Mutable bytes, Bytes reference, std::uint32_t elapsed, const Turn* turn) {
    if (!elapsed || elapsed > maxTicks || !packed(reference))
        return;
    auto motion = read(reference);
    motion.position.x += rounded(motion.velocity.x * elapsed, velocityRatio);
    motion.position.y += rounded(motion.velocity.y * elapsed, velocityRatio);
    if (turn)
        motion.velocity = turn->rotate(motion.velocity);
    predict<restoring>(bytes, reference, motion);
}
inline bool close(Motion a, Motion b) {
    // A prediction only selects an encoding. All residuals are still sent.
    constexpr Word maxResidual = 4;
    const auto p = a.position - b.position, v = a.velocity - b.velocity;
    return std::max({std::abs(p.x), std::abs(p.y), std::abs(v.x), std::abs(v.y)}) <= maxResidual;
}
} // namespace isaac::core::record_motion
