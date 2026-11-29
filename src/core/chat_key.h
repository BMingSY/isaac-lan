#pragma once
#include <charconv>
#include <optional>
#include <string_view>

namespace isaac::chat {
// Resolve both numeric and named config values to Win32 virtual-key codes at startup.
inline constexpr unsigned defaultToggleKey = 0xc0, firstFunctionKey = 0x70, lastFunctionKey = 0x87;
inline constexpr unsigned firstKeyboardKey = 0x08, lastKeyboardKey = 0xfe;
inline constexpr unsigned imeProcessKey = 0xe5, unicodePacketKey = 0xe7;

inline std::optional<unsigned> parseToggleKey(std::string_view name) {
    if (name == "~" || name == "`")
        return defaultToggleKey;
    if (name.size() == 1) {
        auto key = name.front();
        if (key >= 'a' && key <= 'z')
            key -= 'a' - 'A';
        if ((key >= 'A' && key <= 'Z') || (key >= '0' && key <= '9'))
            return static_cast<unsigned>(key);
    }
    const bool hex = name.starts_with("0x") || name.starts_with("0X");
    if (hex) {
        if (name.size() != 4)
            return {};
        name.remove_prefix(2);
    } else if (name.size() >= 2 && (name.front() == 'F' || name.front() == 'f') && name[1] != '0') {
        name.remove_prefix(1);
    } else {
        return {};
    }
    unsigned number = 0;
    const auto end = name.data() + name.size();
    const auto [next, error] = std::from_chars(name.data(), end, number, hex ? 16 : 10);
    if (error != std::errc{} || next != end)
        return {};
    if (!hex && number >= 1 && number <= lastFunctionKey - firstFunctionKey + 1)
        return firstFunctionKey + number - 1;
    // Mouse buttons and synthesized IME/Unicode messages are not keyboard shortcuts.
    if (hex && number >= firstKeyboardKey && number <= lastKeyboardKey && number != imeProcessKey &&
        number != unicodePacketKey)
        return number;
    return {};
}
} // namespace isaac::chat
