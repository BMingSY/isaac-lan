#include "app/extension_loader.h"
#include "engine/game_version.h"
#include "core/extension_package.h"
#include "runtime/extension_update.h"
#include "runtime/extension_files.h"
#include <array>
#include <cstring>

namespace isaac::loader {
namespace {
bool labGame(const std::filesystem::path& game) {
    wchar_t root[32768]{};
    const auto length = GetEnvironmentVariableW(L"ISAAC_LAN_LAB_ROOT", root, std::size(root));
    return length && length < std::size(root) &&
           _wcsicmp(game.c_str(), (std::filesystem::path(root) / L"game").c_str()) == 0;
}
Extension resolve(HMODULE module, const std::filesystem::path& path) {
    if (!module) {
        const auto error = GetLastError();
        return {nullptr,
                nullptr,
                {startup::Code::extensionLoad,
                 path.wstring(),
                 {static_cast<int>(error), std::system_category()},
                 {}}};
    }
    Bootstrap bootstrap{};
    const auto proc = GetProcAddress(module, "IsaacLanBootstrap");
    if (!proc) {
        const auto error = GetLastError();
        FreeLibrary(module);
        return {nullptr,
                nullptr,
                {startup::Code::bootstrapExport,
                 path.wstring(),
                 {static_cast<int>(error), std::system_category()},
                 L"IsaacLanBootstrap"}};
    }
    std::memcpy(&bootstrap, &proc, sizeof(proc));
    return {module, bootstrap, {}};
}
Extension load(const std::filesystem::path& game, std::string_view baselineVersion,
               const void* image, std::size_t imageSize, bool isolated) {
    const auto detection = engine::identifyGame(image, imageSize);
    const auto* version = detection.installed;
    const Extension unsupported{
        nullptr,
        nullptr,
        {startup::Code::gameCompatibility, (game / L"isaac-ng.exe").wstring(), {}, {}}};
    if (detection.ambiguous || (isolated && !version))
        return unsupported;
    std::filesystem::path fallback;
    updates::GameTarget target{};
    if (version) {
        target.backend = version->backend;
        target.build = version->version;
        const auto backends = game / "isaac-lan/backends";
        fallback = backends / version->backend / updates::payloadFile;
        // Single-backend development packages and isolated fixtures use a flat directory.
        std::error_code error;
        if (std::filesystem::symlink_status(backends, error).type() ==
                std::filesystem::file_type::not_found &&
            std::filesystem::is_regular_file(game / updates::payloadFile, error))
            fallback = game / updates::payloadFile;
    }
    updates::Selection selection;
    if (isolated) {
        selection.candidates.push_back(fallback);
    } else {
        target.matchesMarker = [image, imageSize](std::string_view build, std::uint32_t rva) {
            return engine::matchesGameVersion(image, imageSize, build, rva);
        };
        selection = updates::select(game, updates::workshopSource(game), baselineVersion, target,
                                    updates::fileHash, fallback);
    }
    if (!selection.detail.empty())
        OutputDebugStringA(("Isaac LAN update: " + selection.detail + "\n").c_str());
    if (selection.candidates.empty() && !version)
        return unsupported;
    Extension last;
    for (const auto& path : selection.candidates) {
        last = loadInstalled(path);
        if (!last.module)
            continue;
        bool compatible = true;
        if (path != fallback) {
            using ABI = unsigned(__cdecl*)();
            ABI abi{};
            const auto proc = GetProcAddress(last.module, "IsaacLanLoaderABI");
            std::memcpy(&abi, &proc, sizeof(proc));
            compatible = abi && abi() == updates::loaderABI;
        }
        if (compatible)
            return last;
        FreeLibrary(last.module);
        last = {};
    }
    return last;
}
} // namespace

Extension start(const std::filesystem::path& game, std::string_view baselineVersion,
                const void* image, std::size_t imageSize) {
    const bool isolated = labGame(game);
    auto extension = load(game, baselineVersion, image, imageSize, isolated);
    if (extension.bootstrap)
        extension.failure.code = static_cast<startup::Code>(extension.bootstrap(nullptr));
    // Only GAME_COMPATIBILITY is guaranteed to precede all game hooks. A lab
    // must never reach the game entry point without its profile redirection.
    if (!isolated && extension.failure.code == startup::Code::gameCompatibility) {
        OutputDebugStringW(L"Isaac LAN skipped: GAME_COMPATIBILITY. Starting without Isaac LAN.\n");
        if (extension.module)
            FreeLibrary(extension.module);
        return {nullptr, nullptr, {}};
    }
    return extension;
}
Extension loadInstalled(const std::filesystem::path& path) {
    return resolve(
        LoadLibraryExW(path.c_str(), nullptr,
                       LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS),
        path);
}
std::wstring failureMessage(const Extension& extension, DWORD code) {
    if (!code)
        return {};
    // Optional ABI-1 export. Older payloads still use the stable code catalog.
    if (extension.module && extension.bootstrap) {
        using ErrorText = const wchar_t*(__cdecl*)();
        ErrorText errorText{};
        const auto proc = GetProcAddress(extension.module, "IsaacLanBootstrapError");
        std::memcpy(&errorText, &proc, sizeof(proc));
        if (errorText) {
            const auto text = errorText();
            if (text && *text)
                return text;
        }
    }
    auto failure = extension.failure;
    failure.code = static_cast<startup::Code>(code);
    return startup::message(failure);
}
} // namespace isaac::loader
