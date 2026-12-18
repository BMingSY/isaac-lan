#pragma once
#include <charconv>
#include <optional>
#include <string>
#include <string_view>

namespace isaac::input {
inline std::optional<std::string_view> consoleArguments(std::string_view command,
                                                        std::string_view name) {
    const auto separator = command.find_first_of(" \t\r\n");
    if (command.substr(0, separator) != name)
        return {};
    return separator == std::string_view::npos ? std::string_view{} : command.substr(separator + 1);
}
// Never forward arbitrary console text from another machine. Rebuild the
// native command from the numeric forms supported by the shared simulation.
inline std::optional<std::string> lockstepConsole(std::string_view command) {
    auto number = [](std::string_view token) -> std::optional<unsigned> {
        unsigned value = 0;
        if (token.empty())
            return {};
        const auto end = token.data() + token.size();
        const auto [next, error] = std::from_chars(token.data(), end, value);
        if (error != std::errc{} || next != end || value > 65535)
            return {};
        return value;
    };
    while (command.ends_with(' '))
        command.remove_suffix(1);
    if (command == "rewind")
        return "rewind";
    const auto separator = command.find(' ');
    if (separator == std::string_view::npos)
        return {};
    const auto verb = command.substr(0, separator);
    auto argument = command.substr(separator + 1);
    while (argument.starts_with(' '))
        argument.remove_prefix(1);
    if (argument.empty())
        return {};
    if (verb == "g" || verb == "giveitem" || verb == "r" || verb == "remove") {
        char type = 'c';
        if (argument.starts_with('c') || argument.starts_with('t')) {
            type = argument.front();
            argument.remove_prefix(1);
        }
        const auto id = number(argument);
        if (!id || !*id)
            return {};
        return std::string(verb == "r" || verb == "remove" ? "remove " : "giveitem ") + type +
               std::to_string(*id);
    }
    if (verb == "stage") {
        const auto suffix = argument.back();
        const bool alternate = suffix >= 'a' && suffix <= 'd';
        if (alternate)
            argument.remove_suffix(1);
        const auto stage = number(argument);
        constexpr unsigned lastStage = 13, lastBranch = 8, cathedral = 10, chest = 11;
        if (!stage || !*stage || *stage > lastStage ||
            (alternate && *stage > lastBranch &&
             !(suffix == 'a' && (*stage == cathedral || *stage == chest))))
            return {};
        return "stage " + std::to_string(*stage) + (alternate ? std::string(1, suffix) : "");
    }
    if (verb == "spawn") {
        std::string result = "spawn ";
        constexpr unsigned fields = 3; // type.variant.subtype
        for (unsigned i = 0; i < fields; ++i) {
            const auto dot = argument.find('.');
            auto value = number(argument.substr(0, dot));
            if (!value || (i == 0 && !*value))
                return {};
            result += std::to_string(*value);
            if (dot == std::string_view::npos)
                return result;
            argument.remove_prefix(dot + 1);
            result += '.';
        }
    }
    return {};
}
} // namespace isaac::input
