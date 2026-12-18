#pragma once
#include <array>
#include <optional>
#include <utility>

namespace isaac::compat::items {
// State sessions track controllers independently. A same-room party keeps
// one checkpoint while the requesting controller still owns the operation.
template <class T, unsigned players> class RewindTargets {
    std::array<std::optional<T>, players> checkpoints;
    std::optional<T> party;
    std::optional<unsigned> pending;
    const std::optional<T>& target(unsigned slot) const {
        return party ? party : checkpoints.at(slot);
    }

  public:
    void remember(unsigned slot, T checkpoint) {
        checkpoints.at(slot) = std::move(checkpoint);
    }
    void rememberParty(T checkpoint) {
        party = std::move(checkpoint);
    }
    const T& at(unsigned slot) const {
        return target(slot).value();
    }
    bool request(unsigned slot) {
        if (slot >= players || !target(slot) || (pending && *pending != slot))
            return false;
        pending = slot;
        return true;
    }
    std::optional<unsigned> take() {
        return std::exchange(pending, std::nullopt);
    }
    void reset() {
        checkpoints = {};
        party.reset();
        pending.reset();
    }
};
} // namespace isaac::compat::items
