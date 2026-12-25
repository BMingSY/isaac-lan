#pragma once
#include "compat/game_ids.h"
#include "engine/versions/common/rooms_bindings.h"
#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <span>
#include <stdexcept>
#include <vector>

namespace isaac::engine::native_rooms {
// Player::Store scans the current room's render array, then checks each familiar's
// owner and save eligibility. Lend it the missing pointers without moving entities.
class CheckpointFamiliars {
    using Address = std::uintptr_t;
    struct Array {
        bool borrowed;
        Address* data;
        unsigned capacity, count;
    };
    static_assert(sizeof(Array) == 16 && offsetof(Array, data) == 4 &&
                  offsetof(Array, count) == 12);

    static Array& entities(Address room) {
        if (!room)
            throw std::runtime_error("Missing checkpoint room");
        const auto& layout = bindings.layout;
        auto& array =
            *reinterpret_cast<Array*>(room + layout.room.entities + layout.entityList.renderArray);
        if (array.count > array.capacity || (array.count && !array.data))
            throw std::runtime_error("Invalid checkpoint entity list");
        return array;
    }

    Address source_;
    std::span<const Address> players_;
    std::vector<Address> entries_;

  public:
    CheckpointFamiliars(Address source, std::span<const Address> players)
        : source_(source), players_(players) {}

    void include(Address room) {
        if (room == source_)
            return;
        const auto& layout = bindings.layout;
        const auto& other = entities(room);
        for (Address entity : std::span(other.data, other.count)) {
            if (!entity ||
                *reinterpret_cast<unsigned*>(entity + layout.entity.type) !=
                    compat::ids::entity::familiar ||
                !*reinterpret_cast<bool*>(entity + layout.entity.active))
                continue;
            const auto owner = *reinterpret_cast<Address*>(entity + layout.familiar.player);
            if (!owner || std::find(players_.begin(), players_.end(), owner) == players_.end())
                continue;
            if (entries_.empty()) {
                const auto& local = entities(source_);
                if (local.count)
                    entries_.assign(local.data, local.data + local.count);
            }
            if (std::find(entries_.begin(), entries_.end(), entity) == entries_.end())
                entries_.push_back(entity);
        }
    }

    void capture(Address& skipSave, const std::function<void()>& store) {
        if (entries_.empty())
            return store();
        auto& local = entities(source_);
        if (entries_.size() == local.count)
            return store();
        // Rooms were saved with their own occupants. Suppress the nested Room::Save
        // inside Game::CaptureState so only player storage sees the borrowed list.
        struct Restore {
            Array& current;
            Array original;
            Address& skip;
            Address previous;
            ~Restore() {
                current = original;
                skip = previous;
            }
        } restore{local, local, skipSave, skipSave};
        const auto size = static_cast<unsigned>(entries_.size());
        skipSave = source_;
        local = {true, entries_.data(), size, size};
        store();
    }
};
} // namespace isaac::engine::native_rooms
