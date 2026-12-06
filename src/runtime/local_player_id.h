#pragma once
#include "net/player_roster.h"
#include <filesystem>
#include <fstream>
#include <stdexcept>
#include <windows.h>

namespace isaac::runtime {
// Publish the complete ID without replacing a concurrent process's first ID.
inline std::string localPlayerId(const std::filesystem::path& path) {
    auto read = [&] {
        std::ifstream file(path);
        std::string id;
        if (!(file >> id) || !lan::validPlayerIdentity(id))
            throw std::runtime_error("Cannot read local player identity");
        return id;
    };
    if (std::filesystem::exists(path))
        return read();
    std::filesystem::create_directories(path.parent_path());
    const auto id = lan::newPlayerIdentity();
    auto temporary = path;
    temporary += "." + id + ".tmp";
    std::ofstream out(temporary);
    out << id << '\n';
    out.close();
    if (out && MoveFileExW(temporary.c_str(), path.c_str(), MOVEFILE_WRITE_THROUGH))
        return id;
    std::error_code ignored;
    std::filesystem::remove(temporary, ignored);
    if (std::filesystem::exists(path))
        return read();
    throw std::runtime_error("Cannot preserve local player identity");
}
} // namespace isaac::runtime
