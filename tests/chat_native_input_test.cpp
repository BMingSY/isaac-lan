#include "presentation/chat_input.h"
#include "core/config.h"
#include "engine/lua_api.h"
#include "test_support.h"
#include <map>
#include <string>

// Exercise the public Lua bindings and Windows event boundary without a game.
struct lua_State {
    std::map<std::string, isaac::lua::Function> functions;
    std::map<std::string, bool> booleans;
    isaac::lua::Function function = nullptr;
    bool boolean = false;
    std::map<std::string, std::string> strings;
    std::optional<std::string> stringValue;
};
extern "C" {
__declspec(dllexport) void lua_pushcclosure(lua_State* L, isaac::lua::Function fn, int) {
    L->function = fn;
}
__declspec(dllexport) void lua_setfield(lua_State* L, int, const char* name) {
    if (L->function) {
        L->functions[name] = L->function;
        L->function = nullptr;
    } else if (L->stringValue) {
        L->strings[name] = std::move(*L->stringValue);
        L->stringValue.reset();
    } else
        L->booleans[name] = L->boolean;
}
__declspec(dllexport) void lua_createtable(lua_State*, int, int) {}
__declspec(dllexport) void lua_pushboolean(lua_State* L, int value) {
    L->boolean = value;
}
__declspec(dllexport) int lua_toboolean(lua_State* L, int) {
    return L->boolean;
}
__declspec(dllexport) void lua_pushinteger(lua_State*, long long) {}
__declspec(dllexport) void lua_pushnumber(lua_State*, double) {}
__declspec(dllexport) const char* lua_pushlstring(lua_State* L, const char* text, std::size_t len) {
    L->stringValue.emplace(text, len);
    return text;
}
__declspec(dllexport) const char* luaL_checklstring(lua_State*, int, std::size_t* size) {
    *size = 0;
    return "";
}
__declspec(dllexport) double luaL_checknumber(lua_State*, int) {
    return 0;
}
__declspec(dllexport) long long luaL_checkinteger(lua_State*, int) {
    return 0;
}
}
namespace isaac::emotes {
void reset() {}
} // namespace isaac::emotes

int main() {
    namespace chat = isaac::chat_input;
    lua_State state;
    require(chat::bind(&state, GetModuleHandleW(nullptr)), "Chat bindings did not load");
    auto call = [&](const char* name, bool value = false) {
        state.boolean = value;
        state.functions.at(name)(&state);
    };
    // No foreground window or actual user's input context is touched.
    auto event = [&](UINT message, WPARAM key = 0, LPARAM data = 0) {
        return chat::event(nullptr, message, key, data);
    };
    chat::reset();
    call("chat_ui_available", true);
    event(WM_KEYDOWN, VK_OEM_3);
    require(chat::capturesInput(), "Toggle did not open chat");
    event(WM_KEYUP, VK_OEM_3);
    require(event(WM_KEYDOWN, VK_TAB).has_value(), "Completion Tab leaked to gameplay");
    call("chat_ui_state");
    require(state.booleans.at("complete"), "Tab did not request completion");
    call("chat_ui_state");
    require(!state.booleans.at("complete"), "Completion was delivered twice");
    event(WM_KEYDOWN, VK_TAB, 1ll << 30);
    call("chat_ui_state");
    require(!state.booleans.at("complete"), "Held Tab repeated completion");
    require(event(WM_KEYUP, VK_TAB).has_value(), "Captured Tab release leaked to gameplay");
    event(WM_IME_STARTCOMPOSITION);
    call("chat_ui_state");
    require(state.booleans.at("composing"), "IME composition did not start");
    event(WM_KEYDOWN, VK_OEM_3);
    require(!chat::capturesInput(), "IME composition prevented the close toggle");
    call("chat_ui_state");
    require(!state.booleans.at("composing"), "Closing retained the IME composition");
    event(WM_KEYDOWN, VK_OEM_3, 1ll << 30);
    require(!chat::capturesInput(), "Held toggle reopened chat");
    require(event(WM_CHAR, '~').has_value(), "Closing leaked its character to the game");
    event(WM_KEYUP, VK_OEM_3);
    event(WM_KEYDOWN, VK_OEM_3);
    require(chat::capturesInput(), "Toggle could not reopen chat");
    event(WM_KEYUP, VK_OEM_3);
    event(WM_KILLFOCUS);
    require(!chat::capturesInput(), "Focus loss retained chat input capture");
    call("chat_ui_available", false);
    require(!event(WM_KEYDOWN, VK_OEM_3), "Inactive chat consumed a game key");
    chat::reset();

    chat::beginField(chat::TextField::address, "");
    call("chat_ui_available", false);
    require(chat::capturesInput() && chat::fieldActive(), "Idle menu lost its text capture");
    require(!event(WM_KEYUP, VK_RETURN), "Opening key release was not returned to the game");
    for (const char key : std::string("MF")) {
        require(event(WM_KEYDOWN, key).has_value(), "Mute/fullscreen key reached the game");
        require(event(WM_CHAR, key + 'a' - 'A').has_value(), "Hotkey text reached the game");
        require(event(WM_KEYUP, key).has_value(), "Mute/fullscreen release reached the game");
    }
    require(chat::fieldText() == "mf", "Hotkey suppression also suppressed hostname text");
    event(WM_KEYDOWN, VK_BACK);
    event(WM_KEYUP, VK_BACK);
    event(WM_KEYDOWN, VK_BACK);
    event(WM_KEYUP, VK_BACK);
    for (const char c : std::string("192.168.1.20")) {
        const WPARAM key = c == '.' ? VK_OEM_PERIOD : c;
        require(event(WM_KEYDOWN, key).has_value(), "Address key leaked to game shortcuts");
        require(event(WM_CHAR, c).has_value(), "Address text leaked to the native editor");
        require(event(WM_KEYUP, key).has_value(), "Captured key release leaked");
    }
    require(chat::fieldText() == "192.168.1.20", "Address typing lost text");
    event(WM_KEYDOWN, VK_LEFT);
    event(WM_KEYUP, VK_LEFT);
    event(WM_KEYDOWN, VK_DELETE);
    event(WM_KEYUP, VK_DELETE);
    require(chat::fieldText() == "192.168.1.2", "Field cursor editing failed");
    for (auto key : {VK_SPACE, VK_UP, VK_F2, VK_OEM_3}) {
        require(event(WM_KEYDOWN, key).has_value(), "Text editing leaked a menu shortcut");
        event(WM_KEYUP, key);
    }
    event(WM_CHAR, '~');
    event(WM_CHAR, ' ');
    require(chat::fieldKey() == 0 && chat::fieldText() == "192.168.1.2",
            "Non-text shortcut changed or committed the field");
    event(WM_KEYDOWN, VK_RETURN);
    require(chat::fieldKey() == VK_RETURN && chat::fieldKey() == 0,
            "Field confirmation must be consumed exactly once");
    chat::endField();
    require(event(WM_KEYDOWN, VK_RETURN, 1ll << 30).has_value(), "Closing leaked a held key");
    require(event(WM_KEYUP, VK_RETURN).has_value(), "Closing leaked its key release");
    require(!event(WM_KEYDOWN, '1'), "Closed field kept suppressing native input");

    chat::beginField(chat::TextField::address, "");
    for (const char c : std::string("[fe80::abcd%12]"))
        require(event(WM_CHAR, c).has_value(), "IPv6 typing leaked into the game");
    require(chat::fieldText() == "[fe80::abcd%12]", "IPv6 address characters were filtered out");
    chat::beginField(chat::TextField::address, std::string(253, 'a'));
    require(chat::fieldText().size() == 253, "Address inherited the chat's 60-character limit");
    event(WM_CHAR, 'b');
    require(chat::fieldText().size() == 253, "Address exceeded its bound");
    event(WM_KEYDOWN, VK_BACK);
    event(WM_KEYUP, VK_BACK);
    require(chat::fieldText().size() == 252, "Long address could not be edited");
    chat::beginField(chat::TextField::port, "29506");
    event(WM_CHAR, '1');
    event(WM_CHAR, 'A');
    require(chat::fieldText() == "29506", "Port accepted excess digits or letters");
    chat::beginField(chat::TextField::seed, "yv03");
    event(WM_CHAR, '9');
    event(WM_CHAR, 'k');
    require(chat::fieldText() == "YV039K", "Seed filtering lost uppercase conversion");
    event(WM_KILLFOCUS);
    require(chat::fieldKey() == VK_ESCAPE, "Focus loss did not cancel field editing");
    chat::endField();
    require(!chat::capturesInput(), "Finished field retained capture");
    call("chat_ui_available", true);
    event(WM_KEYDOWN, VK_OEM_3);
    require(chat::capturesInput(), "Lobby chat could not open after editing a field");
    event(WM_KEYUP, VK_OEM_3);
    chat::reset();

    auto setKey = [](unsigned code) {
        const auto parsed =
            isaac::configuration::parse("[chat]\ntoggle_key=" + std::to_string(code));
        require(parsed.warnings.empty(), "Test chat key was not parsed");
        chat::setToggleKey(parsed.settings.chatToggleKey);
    };
    setKey(119); // F8
    require(!event(WM_KEYDOWN, VK_F8), "Custom shortcut was captured outside multiplayer");
    call("chat_ui_available", true);
    require(!event(WM_KEYDOWN, VK_OEM_3) && !event(WM_CHAR, '~') && !event(WM_KEYUP, VK_OEM_3),
            "Rebinding did not release the entire tilde keystroke to other consoles");
    require(event(WM_KEYDOWN, VK_F8).has_value() && chat::capturesInput(),
            "Configured F8 did not open chat");
    event(WM_KEYDOWN, VK_F8, 1ll << 30);
    require(chat::capturesInput() && event(WM_KEYUP, VK_F8).has_value(),
            "Function key repeat or release leaked");
    event(WM_CHAR, 'x');
    call("chat_ui_state");
    require(state.strings.at("text") == "x", "Function key swallowed the next typed character");
    event(WM_IME_STARTCOMPOSITION);
    event(WM_KEYDOWN, VK_F8);
    call("chat_ui_state");
    require(!state.booleans.at("open") && !state.booleans.at("composing"),
            "Configured key did not close chat and its IME composition");
    event(WM_KEYUP, VK_F8);
    chat::reset();
    call("chat_ui_available", true);
    event(WM_KEYDOWN, VK_F8);
    require(chat::capturesInput(), "Session reset lost the local key binding");
    event(WM_KEYUP, VK_F8);
    event(WM_KILLFOCUS);

    setKey(84); // T
    chat::beginField(chat::TextField::address, "");
    event(WM_KEYDOWN, 'T');
    event(WM_CHAR, 't');
    event(WM_KEYUP, 'T');
    require(chat::fieldText() == "t", "The shortcut intercepted text in a lobby field");
    chat::endField();
    const LPARAM textScan = MapVirtualKeyW('T', MAPVK_VK_TO_VSC) << 16;
    event(WM_KEYDOWN, 'T', textScan);
    event(WM_CHAR, L'τ', textScan); // The layout may produce a different glyph for this key.
    const LPARAM otherScan = MapVirtualKeyW('J', MAPVK_VK_TO_VSC) << 16;
    require(!event(WM_KEYUP, VK_PROCESSKEY, otherScan),
            "An unrelated IME key release was captured");
    event(WM_KEYDOWN, 'T', textScan | (1ll << 30));
    event(WM_CHAR, 't', textScan);
    event(WM_KEYUP, 'T', textScan);
    call("chat_ui_state");
    require(state.booleans.at("open") && state.strings.at("text").empty(),
            "Opening with a letter or holding it echoed the shortcut into the draft");
    event(WM_KEYDOWN, 'T', textScan);
    event(WM_CHAR, 't', textScan);
    event(WM_KEYUP, 'T', textScan);
    call("chat_ui_state");
    require(state.booleans.at("open") && state.strings.at("text") == "t",
            "Bound letter could not be typed in chat");
    event(WM_KEYDOWN, VK_ESCAPE);
    event(WM_KEYUP, VK_ESCAPE);
    require(!chat::capturesInput(), "Escape did not close a letter-bound chat");

    setKey(121); // F10
    require(!event(WM_SYSKEYDOWN, VK_F10, 1ll << 29), "Alt+F10 was captured as plain F10");
    require(event(WM_SYSKEYDOWN, VK_F10).has_value() && chat::capturesInput() &&
                event(WM_SYSKEYUP, VK_F10).has_value(),
            "Unmodified F10 was passed to the system menu");
    chat::reset();
}
