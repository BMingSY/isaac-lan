#include "app/configuration.h"
#include <cerrno>
#include <fcntl.h>
#include <fstream>
#include <optional>
#ifdef _WIN32
#include <windows.h>
#include <io.h>
#include <sys/stat.h>
#else
#include <unistd.h>
#endif

namespace isaac::configuration {
namespace {
enum class Written { success, exists, failed };
Written writeExclusive(const std::filesystem::path& path, std::string_view text) {
#ifdef _WIN32
    const int file =
        _wopen(path.c_str(), _O_WRONLY | _O_CREAT | _O_EXCL | _O_BINARY, _S_IREAD | _S_IWRITE);
#else
    const int file = open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0600);
#endif
    if (file < 0)
        return errno == EEXIST ? Written::exists : Written::failed;
    std::size_t written = 0;
    while (written < text.size()) {
#ifdef _WIN32
        const auto count = _write(file, text.data() + written, text.size() - written);
#else
        const auto count = write(file, text.data() + written, text.size() - written);
#endif
        if (count < 0 && errno == EINTR)
            continue;
        if (count <= 0)
            break;
        written += static_cast<std::size_t>(count);
    }
#ifdef _WIN32
    const auto flushed = _commit(file);
    const auto closed = _close(file);
#else
    const auto flushed = fsync(file);
    const auto closed = close(file);
#endif
    return written == text.size() && flushed == 0 && closed == 0 ? Written::success
                                                                 : Written::failed;
}
std::optional<std::string> read(const std::filesystem::path& path) {
    std::ifstream file(path, std::ios::binary);
    if (!file)
        return {};
    // A malformed file must not grow startup memory or be rewritten partially.
    std::string source(65537, '\0');
    file.read(source.data(), source.size());
    source.resize(static_cast<std::size_t>(file.gcount()));
    return file.bad() ? std::nullopt : std::optional(std::move(source));
}
bool replaceFile(const std::filesystem::path& path, const std::string& original,
                 const std::string& text) {
    if (text.size() > 65536)
        return false;
#ifdef _WIN32
    const auto pid = GetCurrentProcessId();
#else
    const auto pid = getpid();
#endif
    auto temporary = path;
    temporary += ".upgrade-" + std::to_string(pid) + ".tmp";
    const auto written = writeExclusive(temporary, text);
    if (written == Written::exists)
        return false;
    struct Cleanup {
        std::filesystem::path path;
        ~Cleanup() {
            std::error_code error;
            std::filesystem::remove(path, error);
        }
    } cleanup{temporary};
    // A second game or editor may have saved since our initial read. Leave its
    // content alone and retry on a future launch rather than replacing it.
    if (written != Written::success || read(path) != original)
        return false;
#ifdef _WIN32
    return MoveFileExW(temporary.c_str(), path.c_str(),
                       MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) != 0;
#else
    std::error_code error;
    std::filesystem::rename(temporary, path, error);
    return !error;
#endif
}
} // namespace
Parsed load(const std::filesystem::path& path) {
    std::error_code error;
    if (!std::filesystem::exists(path, error) && !error) {
        std::filesystem::create_directories(path.parent_path(), error);
        // Exclusive creation preserves a configuration created by another game
        // between exists() and open(). Never truncate an existing config.
        if (!error && writeExclusive(path, defaults) == Written::failed)
            return {{}, {"default_config_write=FAIL"}};
    }
    const auto source = read(path);
    if (!source)
        return {{}, {"config_read=FAIL using_defaults=true"}};
    if (source->size() > 65536)
        return {{}, {"config_size=FAIL using_defaults=true"}};
    auto result = parse(*source);
    const auto additions = missingDefaults(result);
    if (!additions.empty() &&
        !replaceFile(path, *source,
                     *source + (!source->empty() && source->back() != '\n' ? "\n" : "") +
                         additions))
        result.warnings.push_back("config_upgrade=FAIL using_missing_defaults=true");
    return result;
}
std::vector<std::pair<const char*, std::string>> menuValues(const Settings& s) {
    auto rgb = [](unsigned value) {
        std::string text(6, '0');
        for (auto i = text.rbegin(); i != text.rend(); ++i, value >>= 4)
            *i = "0123456789ABCDEF"[value & 15];
        return text;
    };
    const char* levels[] = {"DEBUG", "INFO", "WARN", "ERROR"};
    return {{"network.sync_mode", s.syncMode == SyncMode::lockstep ? "lockstep" : "state"},
            {"network.input_hz", std::to_string(s.inputHz)},
            {"players.others_opacity", std::to_string(s.otherPlayersOpacity)},
            {"players.movement_prediction", s.movementPrediction ? "true" : "false"},
            {"players.disconnect_bot", s.disconnectBot ? "true" : "false"},
            {"logging.level", levels[static_cast<unsigned>(s.logLevel)]},
            {"diagnostics.performance", s.performance ? "true" : "false"},
            {"diagnostics.sample_interval_ms", std::to_string(s.sampleIntervalMs)},
            {"chat.toggle_key", std::to_string(s.chatToggleKey)},
            {"chat.background_opacity", std::to_string(s.chat.opacity)},
            {"chat.background_image", s.chat.backgroundImage},
            {"chat.background_color", rgb(s.chat.background)},
            {"chat.border_color", rgb(s.chat.border)},
            {"chat.text_color", rgb(s.chat.text)}};
}
Update update(const std::filesystem::path& path, Settings& settings, std::string_view key,
              std::string_view value) {
    const auto entries = menuValues(settings);
    if (std::none_of(entries.begin(), entries.end(),
                     [&](const auto& entry) { return entry.first == key; }) ||
        value.size() > 4096 || value.find_first_of("\n\r\0", 0, 3) != value.npos)
        return Update::invalid;
    const auto split = key.find('.');
    const std::string section(key.substr(0, split)), name(key.substr(split + 1));
    const auto assignment = "[" + section + "]\n" + name + " = " + std::string(value) + "\n";
    auto parsed = parse(assignment, settings);
    if (!parsed.warnings.empty())
        return Update::invalid;
    const auto source = read(path);
    if (!source || source->size() > 65536)
        return Update::failed;
    auto revised = *source;
    bool match = false, found = false;
    for (size_t start = source->starts_with("\xef\xbb\xbf") ? 3 : 0; start < source->size();) {
        const auto next = source->find('\n', start);
        auto line = trim(std::string_view(*source).substr(start, next - start));
        if (line.starts_with('[') && line.ends_with(']'))
            match = trim(line.substr(1, line.size() - 2)) == section;
        else if (const auto eq = line.find('=');
                 match && eq != line.npos && trim(line.substr(0, eq)) == name) {
            auto startValue = eq + 1;
            while (startValue < line.size() &&
                   (line[startValue] == ' ' || line[startValue] == '\t'))
                ++startValue;
            const auto offset = static_cast<size_t>(line.data() - source->data()) + startValue;
            revised.replace(offset, line.size() - startValue, value);
            found = true;
            break;
        }
        if (next == source->npos)
            break;
        start = next + 1;
    }
    if (!found)
        revised += "\n" + assignment;
    if (!replaceFile(path, *source, revised))
        return Update::failed;
    // Apply only this key. An editor may have changed unrelated keys on disk.
    settings = std::move(parsed.settings);
    return Update::saved;
}
} // namespace isaac::configuration
