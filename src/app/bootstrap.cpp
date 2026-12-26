#include "engine/item_effects.h"
#include "engine/imports.h"
#include "engine/game_lua.h"
#include "engine/native_files.h"
#include "engine/lua_api.h"
#include "engine/state_codec.h"
#include "engine/entity_fields.h"
// Selected native adapter. Lab launches retain explicit profile isolation; ordinary
// launches require the installer marker, matching layout and audited entry points.
#include <windows.h>
#include <MinHook.h>
#include <shlobj.h>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include <filesystem>
#include <fstream>
#include "runtime/session.h"
#include "engine/audio.h"
#include "engine/combat_feedback.h"
#include "engine/player_outlines.h"
#include "engine/player_opacity.h"
#include "engine/presentation.h"
#include "engine/rewind.h"
#include "engine/rooms.h"
#include "engine/input.h"
#include "engine/generated_items.h"
#include "engine/frontend.h"
#include "engine/build.h"
#include "runtime/extension_files.h"
#include "runtime/extension_update.h"
#include "runtime/update_notice.h"
#include "core/bootstrap_profile.h"
#include "core/extension_package.h"
#include "engine/module_path.h"
#include "diagnostics/runtime_log.h"
#include "diagnostics/startup_error.h"
#include "diagnostics/performance.h"
#include "diagnostics/crash_signal.h"
#include "diagnostics/feedback.h"
#include "core/feedback.h"
#include "app/configuration.h"
#include "presentation/chat_input.h"

extern "C" __declspec(dllexport) int __cdecl luaopen_isaac_lan_probe(lua_State* L);

#include "engine/bootstrap.h"
#include "diagnostics/native_exceptions.h"

namespace {
static_assert(sizeof(void*) == 4);
std::wstring root;
std::string profile;
std::uintptr_t image = 0;
bool initialized = false;
bool isolated = true;
bool installed = false;
isaac::engine::GameLua gameLua;
isaac::configuration::Settings settings;
std::filesystem::path settingsPath;
// A lab focus driver can temporarily join Win32 input queues. GLFW must never
// dereference a window property belonging to the other game process.
HWND WINAPI localActiveWindow() {
    HWND window = GetActiveWindow();
    DWORD process = 0;
    if (window)
        GetWindowThreadProcessId(window, &process);
    return process == GetCurrentProcessId() ? window : nullptr;
}
using GetProc = FARPROC(WINAPI*)(HMODULE, LPCSTR);
GetProc originalGetProc = GetProcAddress;

void log(const std::string& line) {
    isaac::logging::write(line);
}

void observeNativeLog(const char* name) {
    const auto error = GetLastError();
    try {
        if (name) {
            const auto length = MultiByteToWideChar(CP_ACP, 0, name, -1, nullptr, 0);
            if (length > 0) {
                std::wstring path(length, L'\0');
                MultiByteToWideChar(CP_ACP, 0, name, -1, path.data(), length);
                isaac::logging::nativeFileOpened(path.c_str());
            }
        }
    } catch (...) {
        // Observing a log path must never alter a successful native file open.
    }
    SetLastError(error);
}
HANDLE WINAPI nativeOpenFile(LPCSTR name, DWORD access, DWORD sharing,
                             LPSECURITY_ATTRIBUTES attributes, DWORD creation, DWORD flags,
                             HANDLE templateFile) {
    const auto handle =
        CreateFileA(name, access, sharing, attributes, creation, flags, templateFile);
    if (handle != INVALID_HANDLE_VALUE && (access & (GENERIC_WRITE | FILE_APPEND_DATA)))
        observeNativeLog(name);
    return handle;
}

std::string utf8(const std::wstring& s) {
    int size = WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0,
                                   nullptr, nullptr);
    std::string out(size, '\0');
    WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), size, nullptr,
                        nullptr);
    return out;
}
std::wstring wide(const std::string& text) {
    const auto size =
        MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0);
    std::wstring result(size, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), result.data(),
                        size);
    return result;
}
using StartupCode = isaac::startup::Code;
DWORD fail(StartupCode code, std::wstring path = {}, std::error_code systemError = {},
           std::wstring detail = {}) {
    return isaac::diagnostics::startupFailure(
        {code, std::move(path), systemError, std::move(detail)});
}

BOOL WINAPI privateUserProfile(HANDLE, LPSTR buffer, LPDWORD size) {
    const DWORD required = static_cast<DWORD>(profile.size() + 1);
    if (!size) {
        SetLastError(ERROR_INVALID_PARAMETER);
        return FALSE;
    }
    if (!buffer || *size < required) {
        *size = required;
        SetLastError(ERROR_INSUFFICIENT_BUFFER);
        return FALSE;
    }
    memcpy(buffer, profile.c_str(), required);
    *size = required;
    log("profile_redirect=" + profile);
    return TRUE;
}

FARPROC WINAPI privateGetProc(HMODULE module, LPCSTR name) {
    if (isolated && reinterpret_cast<std::uintptr_t>(name) > 0xFFFF &&
        strcmp(name, "GetUserProfileDirectoryA") == 0) {
        FARPROC result;
        auto function = privateUserProfile;
        static_assert(sizeof(function) == sizeof(result));
        memcpy(&result, &function, sizeof(result));
        return result;
    }
    return isaac::input::resolve(module, name, originalGetProc(module, name));
}

// Test instances are started explicitly, never redirected into the user's main
// Steam game directory. Steam authentication itself is left unchanged.
bool __cdecl noSteamRelaunch(unsigned int) {
    return false;
}

bool replaceImport(const char* name, void* replacement, void** original = nullptr) {
    return isaac::engine::imports::replace(image, name, replacement, original) ==
           isaac::engine::imports::Result::replaced;
}

isaac::lua::API lua{};
int menuSettings(lua_State* L) {
    lua.createTable(L, 0, 0);
    for (const auto& [key, value] : isaac::configuration::menuValues(settings)) {
        lua.pushString(L, value.c_str());
        lua.setField(L, -2, key);
    }
    return 1;
}
int saveSetting(lua_State* L) {
    size_t keyLength = 0, valueLength = 0;
    const auto* k = lua.checkString(L, 1, &keyLength);
    const auto* v = lua.checkString(L, 2, &valueLength);
    const std::string_view key(k, keyLength), value(v, valueLength);
    using isaac::configuration::Update;
    try {
        auto result = isaac::configuration::update(settingsPath, settings, key, value);
        if (result != Update::saved) {
            lua.pushBoolean(L, false);
            lua.pushString(L, result == Update::invalid ? "invalid" : "write");
            return 2;
        }
        if (key.starts_with("network."))
            isaac::runtime::configureNetwork(settings.inputHz, settings.syncMode);
        if (key == "logging.level")
            isaac::logging::configure(settings.logLevel);
        if (key.starts_with("diagnostics."))
            isaac::diagnostics::configure(settings);
        if (key == "players.others_opacity")
            isaac::presentation::player_opacity::configure(settings.otherPlayersOpacity);
        if (key == "chat.toggle_key")
            isaac::chat_input::setToggleKey(settings.chatToggleKey);
        if (key.starts_with("chat.") && key != "chat.toggle_key") {
            const auto background = isaac::presentation::prepareChatBackground(
                settingsPath.parent_path(), settings.chat.backgroundImage);
            isaac::frontend::configureChat(settings.chat, background);
            lua.pushBoolean(L, true);
            isaac::frontend::pushChatStyle(L);
            lua.pushBoolean(L, !background.warning.empty());
            return 3;
        }
        lua.pushBoolean(L, true);
        return 1;
    } catch (const std::exception& e) {
        log("settings_error=" + std::string(e.what()));
        lua.pushBoolean(L, false);
        return 1;
    }
}
int diagnosticsBegin(lua_State* L) {
    const auto seed = lua.checkString(L, 1, nullptr);
    const auto role = lua.checkString(L, 2, nullptr);
    const auto continued = lua.checkInteger(L, 3) != 0;
    const bool ok = isaac::logging::beginRun(seed, role, continued);
    if (ok)
        isaac::diagnostics::beginRun();
    lua.pushBoolean(L, ok);
    return 1;
}
int diagnosticsEnd(lua_State*) {
    isaac::diagnostics::endRun();
    isaac::logging::endRun();
    return 0;
}
int diagnosticsEnabled(lua_State* L) {
    lua.pushBoolean(L, isaac::diagnostics::enabled());
    return 1;
}
int diagnosticsSample(lua_State* L) {
    isaac::diagnostics::sample(lua.checkString(L, 1, nullptr), lua.checkNumber(L, 2));
    return 0;
}
int diagnosticsCounter(lua_State* L) {
    const auto name = lua.checkString(L, 1, nullptr);
    const auto value = lua.checkInteger(L, 2);
    if (value >= 0)
        isaac::diagnostics::counter(name, static_cast<std::uint64_t>(value));
    return 0;
}

} // namespace

extern "C" __declspec(dllexport) unsigned __cdecl IsaacLanLoaderABI() {
    return isaac::updates::loaderABI;
}

namespace {
DWORD installNative() {
    gameLua = isaac::engine::resolveGameLua(image);
    if (!gameLua.module)
        return fail(StartupCode::importBinding, {}, {}, L"Lua runtime");
    log(std::string("game_lua=") + isaac::lua::versionName(gameLua.version));
    isaac::diagnostics::observeExceptions(image, isaac::engine::bootstrap::scopeActive);
    if (const auto status = MH_Initialize(); status != MH_OK)
        return fail(StartupCode::hookLibrary, {}, {}, wide(MH_StatusToString(status)));
    if (const auto error = isaac::engine::bootstrap::installUpdates(image, log);
        error != StartupCode::success)
        return fail(error);
    log(std::string("bootstrap=PASS version=") + isaac::build::version() +
        " isolation=" + (isolated ? "profile_redirect" : "installed"));
    log(std::string("installation_mode=") + (installed ? "installed" : "lab"));
    if (!isaac::runtime::install(image, log, isaac::engine::bootstrap::halfUpdate,
                                 isaac::engine::bootstrap::restorePositions))
        return fail(StartupCode::session);
    if (!isaac::engine::items::install(image))
        return fail(StartupCode::items);
    if (!isaac::generated_items::install(image))
        return fail(StartupCode::generatedItems);
    if (!isaac::rooms::install(image, log, gameLua.module))
        return fail(StartupCode::rooms);
    if (!isaac::combat_feedback::install(image))
        return fail(StartupCode::combatFeedback);
    if (!isaac::audio::install(image))
        return fail(StartupCode::audio);
    if (!isaac::presentation::install(image))
        return fail(StartupCode::presentation);
    if (!isaac::presentation::outlines::install(image))
        return fail(StartupCode::playerOutlines);
    if (!isaac::presentation::player_opacity::install(image))
        return fail(StartupCode::playerOpacity);
    if (!isaac::rewind::install(image))
        return fail(StartupCode::rewind);
    if (!isaac::frontend::install(image, root, log, luaopen_isaac_lan_probe, gameLua.module,
                                  installed))
        return fail(StartupCode::frontend);
    if (const auto error = isaac::engine::bootstrap::installRendering();
        error != StartupCode::success)
        return fail(error);
    initialized = true;
    return isaac::startup::value(StartupCode::success);
}
DWORD guardStartup(DWORD (*start)()) noexcept {
    try {
        return start();
    } catch (const std::filesystem::filesystem_error& error) {
        return fail(StartupCode::unexpectedException, error.path1().wstring(), error.code());
    } catch (const std::system_error& error) {
        return fail(StartupCode::unexpectedException, {}, error.code());
    } catch (...) {
        return fail(StartupCode::unexpectedException);
    }
}
void installDeferred() {
    if (const auto code = guardStartup(installNative)) {
        MessageBoxW(nullptr, isaac::diagnostics::startupFailureMessage(), L"Isaac LAN",
                    MB_OK | MB_ICONERROR);
        TerminateProcess(GetCurrentProcess(), code);
    }
}
DWORD initialize() {
    wchar_t env[1024] = {}, executable[1024] = {};
    DWORD size = GetEnvironmentVariableW(L"ISAAC_LAN_LAB_ROOT", env, 1024);
    const auto length = GetModuleFileNameW(nullptr, executable, 1024);
    if (!length || length >= 1024) {
        const auto error = GetLastError();
        return fail(StartupCode::executablePath, {},
                    {static_cast<int>(error), std::system_category()}, L"GetModuleFileNameW");
    }
    const auto directory = std::filesystem::path(executable).parent_path();
    std::ifstream marker(directory / L".isaac-lan-install");
    std::string identity;
    std::getline(marker, identity);
    installed = identity == "IsaacLAN/1";
    if (size >= 1024 && !installed)
        return fail(StartupCode::labEnvironment);
    const std::wstring expected =
        size && size < 1024 ? std::wstring(env) + L"\\game\\isaac-ng.exe" : std::wstring{};
    const bool matchesLab = !expected.empty() && _wcsicmp(executable, expected.c_str()) == 0;
    const bool markedLab =
        matchesLab && GetFileAttributesW((std::wstring(env) + L"\\.isaac-lan-lab").c_str()) !=
                          INVALID_FILE_ATTRIBUTES;
    const auto selected = isaac::bootstrap::profile(installed, size != 0, matchesLab, markedLab);
    if (selected == isaac::bootstrap::Profile::wrongPath)
        return fail(StartupCode::executablePath, executable);
    if (selected == isaac::bootstrap::Profile::missingMarker)
        return fail(StartupCode::installationMarker,
                    matchesLab ? (std::filesystem::path(env) / L".isaac-lan-lab").wstring()
                               : (directory / L".isaac-lan-install").wstring());
    isolated = selected == isaac::bootstrap::Profile::isolated;
    // The loader may unload us on GAME_COMPATIBILITY. Check before changing
    // configuration, starting services or installing any imports or hooks.
    image = reinterpret_cast<std::uintptr_t>(GetModuleHandleW(nullptr));
    auto compatibilityError = isaac::build::checkFile(executable);
    if (compatibilityError.empty())
        compatibilityError = isaac::build::checkMemory(image);
    wchar_t documents[MAX_PATH]{};
    std::filesystem::path logDirectory;
    if (isolated)
        logDirectory = std::filesystem::path(env) / L"profile/Documents/My Games" /
                       std::filesystem::path(isaac::engine::profile().documentsDirectory);
    else {
        const auto result =
            SHGetFolderPathW(nullptr, CSIDL_PERSONAL, nullptr, SHGFP_TYPE_CURRENT, documents);
        if (SUCCEEDED(result))
            logDirectory = std::filesystem::path(documents) / L"My Games" /
                           std::filesystem::path(isaac::engine::profile().documentsDirectory);
        else if (compatibilityError.empty())
            return fail(StartupCode::documentsDirectory, {}, {},
                        L"SHGetFolderPathW HRESULT=" +
                            std::to_wstring(static_cast<unsigned long>(result)));
    }
    if (!compatibilityError.empty()) {
        if (!logDirectory.empty() && isaac::logging::initialize(logDirectory))
            log("game_compatibility=FAILED " + compatibilityError);
        const auto code =
            fail(StartupCode::gameCompatibility, executable, {}, wide(compatibilityError));
        isaac::logging::shutdown();
        return code;
    }
    settingsPath = directory / L"isaac-lan/config.ini";
    const auto config = isaac::configuration::load(settingsPath);
    settings = config.settings;
    isaac::presentation::player_opacity::configure(settings.otherPlayersOpacity);
    isaac::runtime::configureNetwork(settings.inputHz, settings.syncMode);
    isaac::logging::configure(settings.logLevel);
    isaac::diagnostics::configure(settings);
    isaac::logging::InitializationFailure logFailure;
    if (!isaac::logging::initialize(logDirectory, &logFailure))
        return fail(StartupCode::logInitialization, logFailure.path.wstring(), logFailure.error);
    log("startup_extension=" + utf8(isaac::engine::modulePath(&initialized).wstring()));
    if (installed && !isolated) {
        isaac::updates::startupNotice() = isaac::updates::Notice([directory] {
            const auto update = isaac::updates::pending(
                directory, isaac::updates::workshopSource(directory), ISAAC_LAN_VERSION,
                isaac::engine::profile().id, isaac::build::version(), isaac::updates::fileHash);
            return update ? update->version : std::string{};
        });
    }
    for (const auto& warning : config.warnings)
        log("config_warning=" + warning);
    // Isolated lab profiles reach a receiver only through an explicit endpoint.
    auto feedbackEndpoint = settings.feedbackEndpoint;
    if (feedbackEndpoint.empty() && !isolated)
        feedbackEndpoint = isaac::feedback::defaultEndpoint;
    if (!isaac::feedback::configure({directory / L"isaac-lan/config.ini", feedbackEndpoint,
                                     "isaac-lan/" ISAAC_LAN_VERSION,
                                     std::string(isaac::build::version())}))
        log("config_warning=invalid_value=feedback.endpoint");
    const auto chatBackground = isaac::presentation::prepareChatBackground(
        directory / L"isaac-lan", settings.chat.backgroundImage);
    isaac::frontend::configureChat(settings.chat, chatBackground);
    isaac::chat_input::setToggleKey(settings.chatToggleKey);
    isaac::frontend::configureConnection(directory / L"isaac-lan/connection.txt");
    if (!chatBackground.warning.empty())
        log("chat_background_warning=" + chatBackground.warning);
    log("network_input_hz=" + std::to_string(settings.inputHz));
    log("network_transport=udp");
    if (isolated) {
        root = env;
    } else {
        root = (directory / L"isaac-lan").wstring();
        std::error_code error;
        std::filesystem::create_directories(root, error);
        if (error)
            return fail(StartupCode::dataDirectory, root, error);
        if (size) {
            SetEnvironmentVariableW(L"ISAAC_LAN_LAB_ROOT", nullptr);
            SetEnvironmentVariableW(L"ISAAC_LAN_LAB_READY", nullptr);
            SetEnvironmentVariableW(L"ISAAC_LAN_LAB_LOADER_READY", nullptr);
            log("startup_lab_environment=IGNORED foreign_executable");
        }
    }
    log("game_compatibility=PASS build=" + std::string(isaac::build::version()));
    isaac::input::install(image, log, installed);
    if (isolated) {
        profile = utf8(root + L"\\profile");
        if (profile.size() > 800 || profile.find_first_of("\r\n") != std::string::npos)
            return fail(StartupCode::labProfile, root + L"\\profile");
    }
    if (!replaceImport("GetProcAddress", reinterpret_cast<void*>(privateGetProc)))
        return fail(StartupCode::importBinding, {}, {}, L"GetProcAddress");
    if (!replaceImport("CreateFileA", reinterpret_cast<void*>(nativeOpenFile)))
        return fail(StartupCode::importBinding, {}, {}, L"CreateFileA");
    if (const auto error = isaac::engine::native_files::install(image, observeNativeLog);
        !error.empty())
        return fail(StartupCode::importBinding, {}, {}, wide(error));
    if (isolated)
        replaceImport("SteamAPI_RestartAppIfNecessary", reinterpret_cast<void*>(noSteamRelaunch));
    if (!replaceImport("GetActiveWindow", reinterpret_cast<void*>(localActiveWindow)))
        return fail(StartupCode::windowFocus);
    using isaac::engine::bootstrap::HookTiming;
    const auto timing =
        isaac::engine::bootstrap::scheduleGameHooks(image, directory, installDeferred);
    if (timing == HookTiming::missingImport)
        return fail(StartupCode::importBinding, {}, {}, L"platform initialization");
    if (timing == HookTiming::immediate) {
        if (const auto code = installNative())
            return code;
    } else {
        log("game_hooks=waiting_for_platform");
    }
    if (isolated) {
        wchar_t eventName[128]{};
        if (GetEnvironmentVariableW(L"ISAAC_LAN_LAB_READY", eventName, 128)) {
            const auto ready = OpenEventW(EVENT_MODIFY_STATE, FALSE, eventName);
            if (ready) {
                SetEvent(ready);
                CloseHandle(ready);
            }
        }
    }
    return isaac::startup::value(StartupCode::success);
}
} // namespace
extern "C" __declspec(dllexport) DWORD WINAPI IsaacLanBootstrap(void*) {
    return guardStartup(initialize);
}
extern "C" __declspec(dllexport) const wchar_t* __cdecl IsaacLanBootstrapError() {
    return isaac::diagnostics::startupFailureMessage();
}

extern "C" __declspec(dllexport) int __cdecl luaopen_isaac_lan_probe(lua_State* L) {
    if (!initialized)
        return 0;
    const auto module = gameLua.module;
    if (!lua.load(module,
                  {isaac::lua::Symbol::createTable, isaac::lua::Symbol::pushClosure,
                   isaac::lua::Symbol::setField, isaac::lua::Symbol::pushString,
                   isaac::lua::Symbol::checkInteger, isaac::lua::Symbol::checkString,
                   isaac::lua::Symbol::checkNumber, isaac::lua::Symbol::pushBoolean,
                   isaac::lua::Symbol::pushValue, isaac::lua::Symbol::pcall},
                  originalGetProc))
        return 0;
    lua.createTable(L, 0, 1);
    lua.pushBoolean(L, settings.movementPrediction);
    lua.setField(L, -2, "movement_prediction");
    for (const auto& [name, fn] : std::array<std::pair<const char*, isaac::lua::Function>, 7>{
             {{"menu_settings", menuSettings},
              {"menu_setting_save", saveSetting},
              {"diagnostics_begin", diagnosticsBegin},
              {"diagnostics_end", diagnosticsEnd},
              {"diagnostics_enabled", diagnosticsEnabled},
              {"diagnostics_sample", diagnosticsSample},
              {"diagnostics_counter", diagnosticsCounter}}}) {
        lua.pushClosure(L, fn, 0);
        lua.setField(L, -2, name);
    }
    if (!isaac::engine::bootstrap::bind(L, module))
        return 0;
    if (!isaac::lua_state_codec::bind(L, module))
        return 0;
    if (!isaac::entity_fields::bind(L, module))
        return 0;
    if (!isaac::runtime::bind(L, module, gameLua.version))
        return 0;
    if (!isaac::engine::items::bind(L, module))
        return 0;
    if (!isaac::generated_items::bind(L, module))
        return 0;
    if (!isaac::rooms::bind(L, module))
        return 0;
    if (!isaac::combat_feedback::bind(L, module))
        return 0;
    if (!isaac::audio::bind(L, module))
        return 0;
    if (!isaac::presentation::bind(L, module))
        return 0;
    if (!isaac::presentation::player_opacity::bind(L, module))
        return 0;
    if (!isaac::rewind::bind(L, module))
        return 0;
    if (!isaac::input::bind(L, module))
        return 0;
    if (!isaac::feedback::bind(L, module))
        return 0;
    return 1;
}

BOOL WINAPI DllMain(HINSTANCE, DWORD, LPVOID) {
    return TRUE;
}
