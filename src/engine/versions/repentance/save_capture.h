#pragma once
#include "engine/versions/repentance/entrypoints.h"
#include "engine/versions/repentance/layout.h"

namespace isaac::engine::repentance {
inline void captureGameState(std::uintptr_t image) {
    using Capture = void(__attribute__((thiscall))*)(void*, void*);
    const auto game = *reinterpret_cast<void**>(image + globals::game);
    const auto manager = *reinterpret_cast<std::uintptr_t*>(image + globals::manager);
    reinterpret_cast<Capture>(image + entry::runtimeNetCapture)(
        game, reinterpret_cast<void*>(manager + layout::manager::saveState));
}
} // namespace isaac::engine::repentance
