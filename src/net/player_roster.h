#pragma once
#include "core/party.h"
#include <algorithm>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace isaac::lan {
inline bool validPlayerIdentity(std::string_view value) {
    return value.size() == 32 && std::ranges::all_of(value, [](char c) {
               return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
           });
}
std::string newPlayerIdentity();

enum class IdentitySource : std::uint8_t { localFile = 1, steamAccount = 2 };
struct PlayerRoster {
    IdentitySource source = IdentitySource::localFile;
    // Slot zero is the host. UDP identities are private reconnect credentials.
    std::vector<std::string> players;
    // Bots occupy the last seats and never own reconnect credentials.
    unsigned bots = 0;

    bool valid(std::size_t count) const {
        if ((source != IdentitySource::localFile && source != IdentitySource::steamAccount) ||
            players.empty() || players.size() > count || count > party::maxPlayers ||
            bots != count - players.size())
            return false;
        for (auto it = players.begin(); it != players.end(); ++it)
            if (!validPlayerIdentity(*it) || std::find(players.begin(), it, *it) != it)
                return false;
        return true;
    }
    bool operator==(const PlayerRoster&) const = default;
};
} // namespace isaac::lan
