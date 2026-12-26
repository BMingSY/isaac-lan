#include "app/configuration.h"
#include "core/performance.h"
#include "test_support.h"
#include <chrono>
#include <filesystem>
#include <fstream>
#include <limits>

namespace {
void defaults() {
    const auto parsed = isaac::configuration::parse(isaac::configuration::defaults);
    require(parsed.warnings.empty(), "Default configuration is invalid");
    require(parsed.settings.syncMode == isaac::SyncMode::state, "Lockstep must be opt-in");
    require(parsed.settings.inputHz == 60, "Default guest input rate changed");
    require(parsed.settings.otherPlayersOpacity == 100, "Default player appearance changed");
    require(parsed.settings.movementPrediction, "Movement prediction must default to enabled");
    require(parsed.settings.chat.backgroundImage.empty() && parsed.settings.chat.opacity == 70,
            "Default chat background is not a translucent solid color");
    require(parsed.settings.chatToggleKey == isaac::chat::defaultToggleKey,
            "Default chat key is not the tilde key");
    require(isaac::configuration::missingDefaults(parsed).empty(),
            "Complete config needs migration");
    require(parsed.settings.logLevel == isaac::logging::Level::info &&
                !parsed.settings.performance && parsed.settings.sampleIntervalMs == 1000,
            "Release defaults enable detailed diagnostics");
}
void validation() {
    using isaac::configuration::parse;
    const auto lockstep = parse("[network]\nsync_mode = lockstep");
    require(lockstep.warnings.empty() && lockstep.settings.syncMode == isaac::SyncMode::lockstep,
            "Lockstep was not selectable in the default build");
    const auto unknown = parse("[network]\nsync_mode = guessed");
    require(!unknown.warnings.empty() && unknown.settings.syncMode == isaac::SyncMode::state,
            "Unknown mode must preserve the default");
    for (const unsigned code : {8u, 48u, 84u, 119u, 192u, 254u}) {
        const auto parsed = parse("[chat]\ntoggle_key = " + std::to_string(code));
        require(parsed.warnings.empty() && parsed.settings.chatToggleKey == code,
                "Decimal keyboard code did not round-trip through configuration");
    }
    for (const auto value : {"", "~", "F8", "T", "0x77", "119x", "119.5", "-1", "0", "7", "229",
                             "231", "255", "99999999999999999999"}) {
        const auto parsed = parse("[chat]\ntoggle_key = " + std::string(value));
        require(parsed.warnings.size() == 1 &&
                    parsed.settings.chatToggleKey == isaac::chat::defaultToggleKey,
                "Invalid chat key did not fall back to tilde");
    }
    const auto disabled = parse("[players]\nmovement_prediction=false\n");
    require(disabled.warnings.empty() && !disabled.settings.movementPrediction &&
                isaac::configuration::missingDefaults(disabled).find("movement_prediction =") ==
                    std::string::npos,
            "Opting out of movement prediction was lost in configuration migration");
    const auto invalidPrediction = parse("[players]\nmovement_prediction=maybe\n");
    require(invalidPrediction.warnings.size() == 1 && invalidPrediction.settings.movementPrediction,
            "Invalid movement prediction setting did not preserve the default");
    for (const auto opacity : {0u, 50u, 100u}) {
        const auto parsed = parse("[players]\nothers_opacity=" + std::to_string(opacity));
        require(parsed.warnings.empty() && parsed.settings.otherPlayersOpacity == opacity,
                "Valid other-player opacity was rejected");
    }
    for (const auto value :
         {"-1", "101", "50.5", "nan", "inf", "50oops", "", "99999999999999999999"}) {
        const auto parsed = parse("[players]\nothers_opacity=" + std::string(value));
        require(parsed.warnings.size() == 1 && parsed.settings.otherPlayersOpacity == 100,
                "Invalid player opacity did not fall back to normal appearance");
    }
    const auto legacy = parse("[network]\ntransport=tcp\ninput_hz=30");
    require(legacy.settings.inputHz == 30 && legacy.warnings.size() == 1 &&
                legacy.warnings[0].find("unknown_key=network.transport") != std::string::npos,
            "Obsolete transport setting must not affect loading the remaining configuration");
    const auto chat =
        parse("[chat]\nbackground_opacity=45\nbackground_color=Ab3400\n"
              "border_color=123456\ntext_color=FFFFFF\nbackground_image=背景/my panel.png\n");
    require(chat.warnings.empty() && chat.settings.chat.opacity == 45 &&
                chat.settings.chat.background == 0xab3400 &&
                chat.settings.chat.border == 0x123456 && chat.settings.chat.text == 0xffffff &&
                chat.settings.chat.backgroundImage == "背景/my panel.png",
            "Custom chat appearance was not preserved");
    require(
        parse("[chat]\nbackground_image=\"C:\\My UI\\背景.png\"").settings.chat.backgroundImage ==
            "C:\\My UI\\背景.png",
        "Quoted absolute image path was not preserved");
    for (const auto opacity : {0u, 100u})
        require(
            parse("[chat]\nbackground_opacity=" + std::to_string(opacity)).settings.chat.opacity ==
                opacity,
            "Chat opacity endpoint was rejected");
    const auto badChat = parse("[chat]\nbackground_opacity=101\nbackground_color=#ffffff\n"
                               "border_color=bad\ntext_color=gggggg\n");
    require(badChat.warnings.size() == 4 && badChat.settings.chat.opacity == 70 &&
                badChat.settings.chat.background == 0x231b18 &&
                badChat.settings.chat.text == 0xe8dfcb,
            "Malformed chat style bypassed readable defaults");
    for (const auto hz : {30u, 60u}) {
        const auto input = parse("[network]\ninput_hz=" + std::to_string(hz));
        require(input.warnings.empty() && input.settings.inputHz == hz,
                "Supported guest input rate was rejected");
    }
    for (const auto value : {"0", "59", "120", "-30", "30.0", "60oops", ""}) {
        const auto invalid = parse("[network]\ninput_hz=" + std::string(value));
        require(invalid.settings.inputHz == 60 && invalid.warnings.size() == 1,
                "Invalid guest input rate bypassed defaults");
    }
    const auto duplicate = parse("[network]\ninput_hz=30\ninput_hz=60\n");
    require(duplicate.settings.inputHz == 30 && duplicate.warnings.size() == 1,
            "Repeated input setting replaced the first value");
    const auto valid = parse("\xef\xbb\xbf[logging]\r\nlevel = DEBUG\r\n"
                             "[diagnostics]\nperformance = true\nsample_interval_ms = 250\n");
    require(valid.warnings.empty() && valid.settings.performance &&
                valid.settings.logLevel == isaac::logging::Level::debug &&
                valid.settings.sampleIntervalMs == 250,
            "Valid BOM/CRLF configuration was rejected");
    for (const auto value : {"0", "99", "60001", "-1", "999999999999", "250oops"}) {
        const auto invalid = parse("[diagnostics]\nsample_interval_ms=" + std::string(value));
        require(invalid.settings.sampleIntervalMs == 1000 && invalid.warnings.size() == 1,
                "Invalid interval bypassed defaults");
    }
    const auto invalid = parse("[logging]\nlevel=broken\nlevel=DEBUG\n"
                               "[diagnostics]\nperformance=TRUE\nunknown=true\nbroken\n");
    require(invalid.warnings.size() == 5 && !invalid.settings.performance &&
                invalid.settings.logLevel == isaac::logging::Level::info,
            "Unknown, duplicate or invalid values were silently accepted");
}
void preservation() {
    const auto root = std::filesystem::temp_directory_path() /
                      ("isaac-lan-config-regression-" +
                       std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    require(std::filesystem::create_directory(root), "Temporary directory is already in use");
    const auto path = root / "config.ini";
    struct Cleanup {
        std::filesystem::path path;
        ~Cleanup() {
            std::filesystem::remove_all(path);
        }
    } cleanup{root};
    require(isaac::configuration::load(path).warnings.empty(), "Default file was not created");
    const std::string custom = "\xef\xbb\xbf[logging]\r\nlevel = ERROR\r\n; keep my comments\r\n"
                               "[custom]\r\nfuture_setting=yes";
    {
        std::ofstream file(path, std::ios::binary);
        file << custom;
    }
    require(isaac::configuration::load(path).settings.logLevel == isaac::logging::Level::error,
            "User configuration did not override defaults");
    require(isaac::configuration::load(path).settings.inputHz == 60,
            "An older configuration did not use the default input rate");
    std::ifstream file(path, std::ios::binary);
    const std::string upgraded(std::istreambuf_iterator<char>(file), {});
    require(upgraded.starts_with(custom) && upgraded.find("input_hz = 60") != std::string::npos,
            "Migration replaced user values/comments or omitted new defaults");
    require(upgraded.find("sync_mode = state") != std::string::npos,
            "Existing configuration did not acquire the default synchronization mode");
    require(upgraded.find("others_opacity = 100") != std::string::npos,
            "Existing configuration did not acquire the other-player opacity setting");
    require(upgraded.find("movement_prediction = true") != std::string::npos,
            "Older configurations did not acquire the movement prediction setting");
    require(upgraded.find("toggle_key = 192") != std::string::npos,
            "Older configurations did not acquire the default chat key");
    const auto parsed = isaac::configuration::parse(upgraded);
    require(isaac::configuration::missingDefaults(parsed).empty() && parsed.warnings.size() == 1,
            "Migration lost a known key or duplicated an existing setting");
    file.close();
    isaac::configuration::load(path);
    file.open(path, std::ios::binary);
    require(std::string(std::istreambuf_iterator<char>(file), {}) == upgraded,
            "Repeated startup duplicated settings or comments");
    file.close();
    {
        std::ofstream file(path, std::ios::binary);
        file << "[network]\ninput_hz=120\ninput_hz=30\n; do not repair my text\n";
    }
    const auto invalid = isaac::configuration::load(path);
    require(invalid.settings.inputHz == 60 && invalid.warnings.size() == 2,
            "Migration silently repaired an invalid or duplicate value");
    file.open(path, std::ios::binary);
    const std::string retained(std::istreambuf_iterator<char>(file), {});
    require(retained.find("input_hz=120\ninput_hz=30\n; do not repair my text") !=
                    std::string::npos &&
                retained.find("input_hz = 60") == std::string::npos,
            "Migration rewrote an existing input setting");
    file.close();
    using namespace isaac::configuration;
    auto live = invalid.settings;
    require(!parse(isaac::configuration::defaults).settings.disconnectBot && !live.disconnectBot,
            "Stand-in must be opt-in on both fresh and existing configurations");
    require(update(path, live, "network.input_hz", "30") == Update::saved && live.inputHz == 30,
            "Save input rate");
    require(update(path, live, "players.disconnect_bot", "true") == Update::saved &&
                load(path).settings.disconnectBot,
            "Optional bot toggle");
    require(update(path, live, "players.others_opacity", "101") == Update::invalid &&
                update(path, live, "chat.toggle_key", "0") == Update::invalid &&
                update(path, live, "chat.background_image", "x\n[network]") == Update::invalid &&
                update(path, live, "feedback.endpoint", "http://invalid") == Update::invalid,
            "Invalid menu write");
    require(update(path, live, "network.sync_mode", "lockstep") == Update::saved &&
                load(path).settings.syncMode == isaac::SyncMode::lockstep,
            "Save sync mode");
    require(update(path, live, "network.sync_mode", "state") == Update::saved &&
                live.syncMode == isaac::SyncMode::state && live.disconnectBot &&
                load(path).settings.syncMode == live.syncMode,
            "Switching back to state sync must also update the running preference");
    file.open(path, std::ios::binary);
    require(std::string(std::istreambuf_iterator<char>(file), {})
                    .find("input_hz=30\ninput_hz=30\n; do not repair my text") != std::string::npos,
            "First assignment and comments");
    file.close();
    const std::string nearLimit = "[logging]\nlevel=ERROR\n;" + std::string(65500, 'a');
    {
        std::ofstream file(path, std::ios::binary);
        file << nearLimit;
    }
    const auto unwritten = isaac::configuration::load(path);
    require(unwritten.settings.logLevel == isaac::logging::Level::error &&
                unwritten.settings.inputHz == 60 && unwritten.warnings.size() == 1,
            "Failed migration discarded runtime settings or failed to report itself");
    file.open(path, std::ios::binary);
    require(std::string(std::istreambuf_iterator<char>(file), {}) == nearLimit,
            "Failed migration changed the original file");
    file.close();
    {
        std::ofstream oversized(path, std::ios::binary);
        oversized << std::string(65537, 'a');
    }
    require(isaac::configuration::load(path).warnings.size() == 1,
            "Oversized configuration was read without a bound");
}
void metrics() {
    isaac::diagnostics::Window window;
    for (unsigned i = 1; i <= 100; ++i)
        window.add(i);
    require(window.percentile(50) == 50 && window.percentile(95) == 95 &&
                window.percentile(99) == 99 && window.maximum == 100,
            "Percentiles hide a latency spike");
    const auto size = sizeof(window);
    for (unsigned i = 0; i < 100000; ++i)
        window.add(2);
    require(sizeof(window) == size && window.count == 100100 && window.percentile(99) == 2,
            "Long diagnostics accumulated samples or kept stale percentiles");
    window.add(-1);
    window.add(std::numeric_limits<double>::infinity());
    window.add(std::numeric_limits<double>::quiet_NaN());
    require(window.count == 100100, "Malformed metrics poisoned the window");
}
} // namespace
int main(int argc, char** argv) {
    return runTests(argc, argv,
                    {{"defaults", defaults},
                     {"validation", validation},
                     {"preservation", preservation},
                     {"bounded-metrics", metrics}});
}
