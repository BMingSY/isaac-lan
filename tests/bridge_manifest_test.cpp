#include "app/bridge_manifest.h"
#include <windows.h>
#include <filesystem>
#include <fstream>
#include <stdexcept>
#include <cstdio>

namespace {
void log(const std::string&) {}
void require(bool value, const char* message) {
    if (!value)
        throw std::runtime_error(message);
}
struct Directory {
    std::filesystem::path path = std::filesystem::temp_directory_path() /
                                 ("isaac-lan-manifest-" + std::to_string(GetCurrentProcessId()));
    Directory() {
        require(std::filesystem::create_directory(path), "Temporary path exists");
    }
    ~Directory() {
        std::error_code error;
        std::filesystem::remove_all(path, error);
    }
};
void write(const std::filesystem::path& path, const char* value) {
    std::filesystem::create_directories(path.parent_path());
    std::ofstream(path, std::ios::binary) << value;
}
} // namespace
int main() {
    try {
        Directory directory;
        write(directory.path / "isaac_lan_probe.dll", "extension");
        auto first = isaac::app::buildManifest(directory.path, "fixture.version", log);
        require(first.fingerprint ==
                    "778ee4385db41cdd9ff09237485c4cdc8f4470d4cd9e18931056c4eac33fbc61",
                "Build fingerprint framing changed");
        write(directory.path / "mods/a/main.lua", "mod");
        auto mod = isaac::app::buildManifest(directory.path, "fixture.version", log);
        require(mod.fingerprint == first.fingerprint && mod.mods.files != first.mods.files,
                "Advisory mods changed required build identity");
        const auto renamed = directory.path / L"mods/\u672c\u5730";
        std::filesystem::rename(directory.path / "mods/a", renamed);
        require(isaac::app::buildManifest(directory.path, "fixture.version", log).mods.files ==
                    mod.mods.files,
                "Renaming an installation changed the contents");
        std::filesystem::rename(renamed / "main.lua", renamed / "other.lua");
        require(isaac::app::buildManifest(directory.path, "fixture.version", log).mods.files !=
                    mod.mods.files,
                "Package-internal paths were ignored");
        std::filesystem::rename(renamed / "other.lua", renamed / "main.lua");
        write(renamed / "main.lua", "changed content");
        require(isaac::app::buildManifest(directory.path, "fixture.version", log).mods.files !=
                    mod.mods.files,
                "Different content at the same path was ignored");
        write(renamed / "main.lua", "mod");
        write(directory.path / "mods/copy/main.lua", "mod");
        require(isaac::app::buildManifest(directory.path, "fixture.version", log).mods.files !=
                    mod.mods.files,
                "An extra enabled copy was ignored");
        write(directory.path / "mods/copy/disable.it", "");
        write(renamed / "disable.it", "");
        auto disabled = isaac::app::buildManifest(directory.path, "fixture.version", log);
        require(disabled.mods.files == first.mods.files, "Disabled mod entered the manifest");
        require(disabled.mods.packages.empty(), "Disabled Mod leaked into diagnostics");
        write(
            renamed / "metadata.xml",
            "<metadata><id>123</id><name> Good &amp; 好 </name><version>1.1</version></metadata>");
        std::filesystem::remove(renamed / "disable.it");
        const auto named = isaac::app::buildManifest(directory.path, "fixture.version", log);
        require(named.mods.packages.size() == 1 &&
                    named.mods.packages.front().workshopId == "123" &&
                    named.mods.packages.front().name == "Good & 好" &&
                    isaac::app::readModMetadata(renamed).value().version == "1.1" &&
                    named.mods.files != mod.mods.files,
                "Metadata was not hashed and decoded separately");
        write(renamed / "metadata.xml", "<metadata><name>Bad\nname</name><id>abc</id></metadata>");
        const auto fallback = isaac::app::buildManifest(directory.path, "fixture.version", log);
        require(fallback.mods.packages.front().workshopId.empty() &&
                    fallback.mods.packages.front().name == "本地",
                "Invalid metadata should use just the installation leaf");
        std::filesystem::resize_file(renamed / "metadata.xml", 512 * 1024 + 1);
        require(!isaac::app::readModMetadata(renamed) &&
                    isaac::app::buildManifest(directory.path, "fixture.version", log)
                            .mods.packages.front()
                            .name == "本地",
                "Oversized metadata entered the compatibility source or hid a package");
        require(isaac::app::buildManifest(directory.path, "other.version", log).fingerprint !=
                    first.fingerprint,
                "Different game builds share an identity");
        write(directory.path / "isaac_lan_probe.dll", "changed");
        require(isaac::app::buildManifest(directory.path, "fixture.version", log).fingerprint !=
                    first.fingerprint,
                "Different DLLs share an identity");
        std::filesystem::remove(directory.path / "isaac_lan_probe.dll");
        bool rejected = false;
        try {
            isaac::app::buildManifest(directory.path, "fixture.version", log);
        } catch (const std::exception&) {
            rejected = true;
        }
        require(rejected, "Missing build input was accepted");
        std::puts("PASS build identity, advisory mods and missing input");
        return 0;
    } catch (const std::exception& error) {
        std::fprintf(stderr, "%s\n", error.what());
        return 1;
    }
}
