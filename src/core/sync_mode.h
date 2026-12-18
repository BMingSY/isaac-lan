#pragma once
#include <cstdint>

namespace isaac {
// Stored in session archives and reconnect checkpoints.
enum class SyncMode { state = 0, lockstep = 1 };

// Advertised capabilities, independent of the mode selected by the host.
enum class SyncModes : std::uint8_t { stateOnly = 1, lockstepOnly = 2, both = 3 };
constexpr bool validSyncModes(SyncModes modes) {
    return modes == SyncModes::stateOnly || modes == SyncModes::lockstepOnly ||
           modes == SyncModes::both;
}
constexpr bool supports(SyncModes modes, SyncMode mode) {
    return modes == SyncModes::both || (mode == SyncMode::state && modes == SyncModes::stateOnly) ||
           (mode == SyncMode::lockstep && modes == SyncModes::lockstepOnly);
}
} // namespace isaac
