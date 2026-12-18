#pragma once

namespace isaac {
// Stored in session archives and reconnect checkpoints.
enum class SyncMode { state = 0, lockstep = 1 };
} // namespace isaac
