#include "app/bridge_manifest.h"
#include "app/content_hash.h"
#include <algorithm>
#include <vector>

namespace isaac::app {
std::optional<ModMetadata> readModMetadata(const std::filesystem::path& root) {
    constexpr std::size_t maxMetadataBytes = 512 * 1024;
    std::ifstream metadata(root / L"metadata.xml", std::ios::binary | std::ios::ate);
    const auto size = metadata.tellg();
    if (size <= 0)
        return ModMetadata{};
    if (size > static_cast<std::streamoff>(maxMetadataBytes))
        return std::nullopt;
    std::string xml(static_cast<std::size_t>(size), '\0');
    if (!metadata.seekg(0).read(xml.data(), size))
        return {};
    const auto tag = [&](const std::string& key) {
        const auto open = "<" + key + ">", close = "</" + key + ">";
        const auto start = xml.find(open);
        if (start == xml.npos)
            return std::string{};
        const auto end = xml.find(close, start + open.size());
        if (end == xml.npos)
            return std::string{};
        const auto value = xml.substr(start + open.size(), end - start - open.size());
        const auto first = value.find_first_not_of(" \t\r\n");
        return first == value.npos
                   ? std::string{}
                   : value.substr(first, value.find_last_not_of(" \t\r\n") - first + 1);
    };
    auto name = tag("name");
    // Decode only the bounded display prefix, never metadata in the hash.
    constexpr std::size_t maxEntityBytes = 6;
    name = chat::boundedOutput(name, ModPackage::maxNameBytes * maxEntityBytes);
    for (const auto& [entity, character] : {std::pair<std::string_view, char>{"&lt;", '<'},
                                            {"&gt;", '>'},
                                            {"&quot;", '"'},
                                            {"&apos;", '\''},
                                            {"&amp;", '&'}})
        for (std::size_t i = 0; (i = name.find(entity, i)) != name.npos; ++i)
            name.replace(i, entity.size(), 1, character);
    return ModMetadata{tag("id"), tag("version"), std::move(name)};
}

namespace {
ModPackage describe(const std::filesystem::path& folder, std::string digest) {
    auto metadata = readModMetadata(folder).value_or(ModMetadata{});
    auto& name = metadata.name;
    name = chat::boundedOutput(name, ModPackage::maxNameBytes);
    if (!ModPackage::validName(name)) {
        const auto leaf = folder.filename().generic_u8string();
        name.assign(leaf.begin(), leaf.end());
        name = chat::boundedOutput(name, ModPackage::maxNameBytes);
    }
    if (!ModPackage::validId(metadata.id) || metadata.id == "0")
        metadata.id.clear();
    return {std::move(digest), std::move(metadata.id), std::move(name)};
}
} // namespace

BridgeManifest buildManifest(const std::filesystem::path& directory, std::string_view version,
                             void (*logger)(const std::string&),
                             const std::filesystem::path& extensionPath) {
    namespace fs = std::filesystem;
    BridgeManifest result;
    app::ContentHash hash;
    hash.text("Isaac LAN/build-v1");
    hash.text(std::string(version));
    ContentHash extension;
    extension.file(extensionPath.empty() ? directory / L"isaac_lan_probe.dll" : extensionPath);
    hash.text(extension.finish());
    result.fingerprint = hash.finish();
    // The session checks Mods separately from build and checkpoint identity.
    try {
        ContentHash mods;
        mods.text("Isaac LAN/mods-v2");
        auto& packages = result.mods.packages;
        std::size_t fileCount = 0;
        if (fs::is_directory(directory / L"mods"))
            for (const auto& mod : fs::directory_iterator(directory / L"mods")) {
                if (!mod.is_directory() || fs::exists(mod.path() / L"disable.it"))
                    continue;
                std::vector<fs::path> files;
                for (const auto& item : fs::recursive_directory_iterator(mod.path()))
                    if (item.is_regular_file())
                        files.push_back(item.path().lexically_relative(mod.path()));
                std::sort(files.begin(), files.end());
                ContentHash package;
                for (const auto& file : files) {
                    const auto path = file.generic_u8string();
                    package.text(std::string(path.begin(), path.end()));
                    ContentHash entry;
                    entry.file(mod.path() / file);
                    package.text(entry.finish());
                }
                if (!files.empty())
                    packages.push_back(describe(mod.path(), package.finish()));
                fileCount += files.size();
            }
        // The package includes its metadata and internal paths. Steam and local
        // installations may use different names for the enclosing directory.
        std::sort(packages.begin(), packages.end(),
                  [](const auto& a, const auto& b) { return a.digest < b.digest; });
        for (const auto& package : packages)
            mods.text(package.digest);
        logger("mod_manifest files=" + std::to_string(fileCount));
        result.mods.files = mods.finish();
    } catch (const std::exception& e) {
        result.mods = {};
        logger("mod_manifest=UNKNOWN " + std::string(e.what()));
    }
    return result;
}
} // namespace isaac::app
