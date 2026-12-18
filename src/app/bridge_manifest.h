#pragma once
#include "core/mod_manifest.h"
#include <filesystem>
#include <optional>
#include <string>
#include <string_view>

namespace isaac::app {
struct BridgeManifest {
    std::string fingerprint;
    ModManifest mods;
};
struct ModMetadata {
    std::string id, version, name;
};
// Missing metadata is valid for local scripts. Reject oversized metadata
// as a source for compatibility adapters, retaining the diagnostic fallback.
std::optional<ModMetadata> readModMetadata(const std::filesystem::path& root);
BridgeManifest buildManifest(const std::filesystem::path& directory, std::string_view version,
                             void (*logger)(const std::string&),
                             const std::filesystem::path& extensionPath = {});
} // namespace isaac::app
