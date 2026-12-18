#pragma once
#include <array>
#include <optional>
#include <utility>

namespace isaac::compat::items {
// The last departure of each controller determines their rewind target.
template <class T, unsigned players> class RewindTargets {
    std::array<std::optional<T>, players> checkpoints;
    std::optional<unsigned> pending;

  public:
    void remember(unsigned slot, T checkpoint) {
        checkpoints.at(slot) = std::move(checkpoint);
    }
    const T& at(unsigned slot) const {
        return checkpoints.at(slot).value();
    }
    bool request(unsigned slot) {
        if (slot >= players || !checkpoints[slot] || (pending && *pending != slot))
            return false;
        pending = slot;
        return true;
    }
    std::optional<unsigned> take() {
        return std::exchange(pending, std::nullopt);
    }
    void reset() {
        checkpoints = {};
        pending.reset();
    }
};
} // namespace isaac::compat::items
