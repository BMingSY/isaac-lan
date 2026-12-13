#pragma once
#include <algorithm>
#include <array>
#include "compat/game_ids.h"
#include "core/room_options.h"

namespace isaac::compat::items {
// Add shared passive effects here; inventories and personal synergies
// remain owned by their original player.
inline constexpr std::array sharedCollectibles{
    ids::collectible::compass,      ids::collectible::treasureMap,
    ids::collectible::steamSale,    ids::collectible::blueMap,
    ids::collectible::blackCandle,  ids::collectible::mind,
    ids::collectible::restock,      ids::collectible::chaos,
    ids::collectible::sacredOrb,    ids::collectible::damoclesPassive,
    ids::collectible::tmtrainer,    ids::collectible::theresOptions,
    ids::collectible::moreOptions,  ids::collectible::flip,
    ids::collectible::xrayVision,   ids::collectible::memberCard,
    ids::collectible::sanguineBond, ids::collectible::glitchedCrown,
    ids::collectible::bingeEater,
};

inline bool sharedCollectibleEffect(int item) {
    return std::find(sharedCollectibles.begin(), sharedCollectibles.end(), item) !=
           sharedCollectibles.end();
}

constexpr bool sharedTrinketEffect(int trinket) {
    return trinket == ids::trinket::brokenGlasses;
}

// Keep the cooperative boss reward roster. Ordinary clear drops depend on
// participants in that room, even when a later pedestal query uses the team.
constexpr bool sharedAward(roomOptions::RoomType room) {
    return room == roomOptions::RoomType::boss || room == roomOptions::RoomType::bossRush;
}
} // namespace isaac::compat::items
