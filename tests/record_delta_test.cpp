#include "core/record_delta.h"
#include "support/combat_records.h"
#include <algorithm>
#include <cstdio>
#include <stdexcept>
#include <string>

namespace {
namespace records = isaac::core::record_delta;
using isaac::tests::records::burst;
using isaac::tests::records::frame;
using Buffer = std::vector<std::uint8_t>;
void require(bool valid) {
    if (!valid)
        throw std::runtime_error("Record delta contract failed");
}
template <class F> void rejects(F action) {
    try {
        action();
    } catch (const std::runtime_error&) {
        return;
    }
    throw std::runtime_error("Invalid records accepted");
}
void sharedRows() {
    records::RowCache cache;
    auto base = burst(1), current = burst(3);
    const auto check = [&] {
        const auto patch = records::encode(current, base, &cache);
        require(patch == records::encode(current, base));
        require(records::expand(patch, base, current.size()) == current);
    };
    check();
    // Private prefixes and their lengths can differ between two recipients.
    current[11] = 2;
    current.insert(current.begin() + 12, 1);
    base[12] = 1;
    check();
    require(cache.reused() == 1);
    base = burst(1, true);
    check();
    current = burst(3, true);
    check();
    current[7] = 4;
    check();
    base[7] = 2;
    check();
    require(cache.reused() == 1);
    check();
    require(cache.reused() == 2);
    auto truncated = current;
    truncated.pop_back();
    rejects([&] { records::encode(truncated, base, &cache); });
    for (int count = 1; count <= 9; ++count) {
        std::vector<int> ids;
        for (int i = 0; i < count; ++i)
            ids.push_back(1 + 2 * i);
        base = frame(ids, 1);
        std::reverse(ids.begin(), ids.end());
        current = frame(ids, 4);
        check();
    }
}
void motion() {
    const auto start = burst(0), irregular = burst(0, true), later = burst(16);
    const auto births = records::encode(start, {}), individual = records::encode(irregular, {});
    require(records::expand(births, {}, start.size()) == start);
    require(records::expand(individual, {}, irregular.size()) == irregular);
    require(births.size() < individual.size());
    // The single launch command at the end of this one-family frame is
    // (one-based first row, count, terminator). No count may escape the group.
    require(births[births.size() - 3] == 1 && births[births.size() - 2] == 64 && !births.back());
    for (auto count : {0, 7, 65, 127}) {
        auto malformed = births;
        malformed[malformed.size() - 2] = static_cast<std::uint8_t>(count);
        rejects([&] { records::expand(malformed, {}, start.size()); });
    }
    const auto move = records::encode(later, start);
    // A 16-tick jump needs no intermediate packets or position corrections.
    require(move.size() <= records::encode(start, start).size() + 4);
    require(records::expand(move, start, later.size()) == later);
    for (const auto& view : {burst(4, false, true), burst(31), burst(255)}) {
        const auto patch = records::encode(view, start);
        require(records::expand(patch, start, view.size()) == view);
    }
    const auto turned = burst(16, false, true);
    require(records::encode(turned, start).size() > move.size());
    const auto rotated = burst(16, false, false, true);
    const auto shared = records::encode(rotated, start);
    require(shared.size() <= move.size() + 8);
    require(records::expand(shared, start, rotated.size()) == rotated);
    const auto outlier = burst(16, false, true, true);
    const auto corrected = records::encode(outlier, start);
    require(corrected.size() <= records::encode(turned, start).size() + 8);
    require(records::expand(corrected, start, outlier.size()) == outlier);
    // Template 4097 marks the two unsigned, biased Q16 components. An
    // out-of-bounds coefficient and a missing reference must both fail.
    const Buffer marker{0x81, 0x20, 0x80, 0x80, 8, 0x80, 0x80, 12, 1};
    const auto pattern = std::ranges::search(shared, marker);
    require(!pattern.empty());
    const auto offset = pattern.begin() - shared.begin();
    auto invalid = shared;
    invalid[offset + 4] = 17;
    rejects([&] { records::expand(invalid, start, rotated.size()); });
    invalid = shared;
    invalid[offset + marker.size() - 1] = 0;
    rejects([&] { records::expand(invalid, start, rotated.size()); });
    for (const auto& other : {burst(0, false, false, true), burst(31, false, true, true)}) {
        const auto fallback = records::encode(other, start);
        require(records::expand(fallback, start, other.size()) == other);
    }
    rejects([&] { records::expand(move, irregular, later.size()); });
}
} // namespace
int main() {
    try {
        motion();
        sharedRows();
        std::vector<int> ids(76);
        for (unsigned i = 0; i < ids.size(); ++i)
            ids[i] = i + 1;
        const auto original = frame(ids, 0);
        ids.erase(ids.begin() + 11, ids.begin() + 20);
        std::reverse(ids.begin(), ids.end());
        ids.insert(ids.begin() + 3, 1007);
        const auto middle = frame(ids, 3), latest = frame(ids, 8);
        for (const auto& base : {Buffer{}, original, middle, latest}) {
            const auto patch = records::encode(latest, base);
            require(records::expand(patch, base, latest.size()) == latest);
            rejects([&] { records::expand(patch, base, latest.size() - 1); });
            rejects([&] { records::expand(patch, base, isaac::state_codec::maxBytes + 1); });
            auto corrupt = patch;
            corrupt.front() ^= 1;
            rejects([&] { records::expand(corrupt, base, latest.size()); });
            for (auto length : {std::size_t{}, patch.size() / 2, patch.size() - 1})
                rejects([&] {
                    records::expand(records::Bytes(patch).first(length), base, latest.size());
                });
            corrupt = patch;
            corrupt.push_back(0);
            rejects([&] { records::expand(corrupt, base, latest.size()); });
        }
        const auto dependent = records::encode(latest, middle);
        rejects([&] { records::expand(dependent, original, latest.size()); });
        rejects([&] { records::expand(dependent, {}, latest.size()); });
        rejects([&] { records::encode(frame({30, 30}, 7), {}); });
        for (const auto& invalid : {Buffer{0}, Buffer{'I', 'R', 'F', 1}, frame({}, 0)})
            rejects([&] { records::encode(invalid, {}); });
        const auto small = frame({9}, 8);
        require(records::expand(records::encode(small, original), original, small.size()) == small);
        std::puts("PASS independent and acknowledged baselines, reorder, retirement, field widths "
                  "and malformed patches");
        return 0;
    } catch (const std::exception& error) {
        std::fprintf(stderr, "%s\n", error.what());
        return 1;
    }
}
