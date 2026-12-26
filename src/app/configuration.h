#pragma once
#include "core/config.h"
#include <filesystem>

namespace isaac::configuration {
enum class Update { saved, invalid, failed };
std::vector<std::pair<const char*, std::string>> menuValues(const Settings&);
Update update(const std::filesystem::path&, Settings&, std::string_view key,
              std::string_view value);
Parsed load(const std::filesystem::path& path);
} // namespace isaac::configuration
