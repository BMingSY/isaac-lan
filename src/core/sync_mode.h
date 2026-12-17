#pragma once

namespace isaac {
enum class SyncMode { state, lockstep };
#ifdef ISAAC_LAN_ENABLE_LOCKSTEP
inline constexpr bool lockstepAvailable = true;
#else
inline constexpr bool lockstepAvailable = false;
#endif
} // namespace isaac
