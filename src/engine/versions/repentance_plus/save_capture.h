#pragma once
#include "engine/versions/repentance_plus/entrypoints.h"
#include "engine/versions/repentance_plus/layout.h"

namespace isaac::engine::repentance_plus {
inline void captureGameState(std::uintptr_t image) {
    // Native callers reserve a second stack word. Capture reads only the
    // GameState pointer and pops both words on return.
    using Capture = void(__attribute__((thiscall))*)(void*, void*, std::uint32_t);
    const auto game = *reinterpret_cast<void**>(image + globals::game);
    const auto manager = *reinterpret_cast<std::uintptr_t*>(image + globals::manager);
    reinterpret_cast<Capture>(image + entry::runtimeNetCapture)(
        game, reinterpret_cast<void*>(manager + layout::manager::saveState), 0);
}
} // namespace isaac::engine::repentance_plus
