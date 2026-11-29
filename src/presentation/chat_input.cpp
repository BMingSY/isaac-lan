#include "presentation/chat_input.h"
#include "engine/emotes.h"
#include "engine/input.h"
#include "engine/lua_api.h"
#include "core/chat.h"
#include "core/chat_key.h"
#include "core/input_actions.h"
#include "net/host_address.h"
#include <imm.h>
#include <bcrypt.h>
#include <array>
#include <string>

namespace isaac::chat_input {
namespace {
lua::API lua;
chat::Editor editor;
chat::Editor fieldEditor;
std::optional<TextField> field;
int fieldResult = 0;
chat::Editor& activeEditor() {
    return field ? fieldEditor : editor;
}
void insertText(std::string value) {
    if (field) {
        std::string filtered;
        for (unsigned char c : value) {
            const bool digit = c >= '0' && c <= '9';
            const bool letter = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
            if (*field == TextField::address ? lan::hostAddressCharacter(c)
                                             : digit || (*field == TextField::seed && letter))
                filtered += *field == TextField::seed && c >= 'a' && c <= 'z' ? c - 'a' + 'A' : c;
        }
        if (filtered.empty() && !value.empty())
            return;
        value = std::move(filtered);
    }
    activeEditor().insert(std::move(value));
}
bool available = false, opened = false, composing = false, wheel = false;
bool submit = false, complete = false;
static_assert(chat::defaultToggleKey == VK_OEM_3 && chat::firstFunctionKey == VK_F1 &&
              chat::lastFunctionKey == VK_F24 && chat::firstKeyboardKey == VK_BACK &&
              chat::lastKeyboardKey == VK_OEM_CLEAR && chat::imeProcessKey == VK_PROCESSKEY &&
              chat::unicodePacketKey == VK_PACKET);
WPARAM toggleKey = VK_OEM_3;
std::optional<LPARAM> heldToggleScan;
std::optional<LPARAM> toggleCharScan;
// WM_CHAR carries the scan code of the key that TranslateMessage translated.
constexpr LPARAM scanCodeMask = 0x1ff0000;
void clearTogglePress() {
    heldToggleScan.reset();
    toggleCharScan.reset();
}
bool matchesToggleChar(WPARAM character, LPARAM data) {
    if (!toggleCharScan)
        return false;
    if (const auto scan = data & scanCodeMask)
        return scan == *toggleCharScan;
    // Posted character messages can omit the scan code.
    if (toggleKey == VK_OEM_3 && (character == '`' || character == '~'))
        return true;
    if (character >= 'a' && character <= 'z')
        character -= 'a' - 'A';
    return character == MapVirtualKeyW(static_cast<UINT>(toggleKey), MAPVK_VK_TO_CHAR);
}
unsigned short surrogate = 0;
int scroll = 0;
HWND window = nullptr;
std::string composition;
std::array<bool, 256> consumedKeys{};
std::string utf8(std::wstring_view input) {
    const int count = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, input.data(), input.size(),
                                          nullptr, 0, nullptr, nullptr);
    std::string result(count > 0 ? count : 0, '\0');
    if (count > 0)
        WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, input.data(), input.size(),
                            result.data(), count, nullptr, nullptr);
    return result;
}
std::wstring wide(std::string_view input) {
    const int count =
        MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, input.data(), input.size(), nullptr, 0);
    std::wstring result(count > 0 ? count : 0, L'\0');
    if (count > 0)
        MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, input.data(), input.size(),
                            result.data(), count);
    return result;
}
bool copyText(std::string_view text) {
    auto value = wide(text);
    if (value.empty() || !OpenClipboard(window))
        return false;
    bool copied = false;
    const auto bytes = (value.size() + 1) * sizeof(wchar_t);
    auto memory = GlobalAlloc(GMEM_MOVEABLE, bytes);
    if (memory) {
        auto* target = GlobalLock(memory);
        if (target) {
            std::memcpy(target, value.c_str(), bytes);
            GlobalUnlock(memory);
            if (EmptyClipboard() && SetClipboardData(CF_UNICODETEXT, memory)) {
                memory = nullptr;
                copied = true;
            }
        }
        if (memory)
            GlobalFree(memory);
    }
    CloseClipboard();
    return copied;
}
void clipboard(bool cut) {
    if (copyText(activeEditor().selection()) && cut)
        insertText("");
}
int copy(lua_State* L) {
    std::size_t length = 0;
    const auto* value = lua.checkString(L, 1, &length);
    const std::string_view text(value, length);
    lua.pushBoolean(L, available && opened && window && GetForegroundWindow() == window &&
                           length <= chat::maxCommandBytes && chat::boundaries(text) &&
                           copyText(text));
    return 1;
}
void paste() {
    if (!OpenClipboard(window))
        return;
    auto memory = GetClipboardData(CF_UNICODETEXT);
    constexpr std::size_t maxClipboardBytes =
        chat::maxCommandBytes * sizeof(wchar_t) + sizeof(wchar_t);
    if (memory && GlobalSize(memory) <= maxClipboardBytes) {
        const auto* source = static_cast<const wchar_t*>(GlobalLock(memory));
        if (source) {
            const auto capacity = GlobalSize(memory) / sizeof(wchar_t);
            std::size_t length = 0;
            while (length < capacity && source[length])
                ++length;
            if (length < capacity)
                insertText(utf8({source, length}));
            GlobalUnlock(memory);
        }
    } else if (memory)
        activeEditor().limit = true;
    CloseClipboard();
}
void cancelComposition() {
    if (window && composing) {
        if (auto context = ImmGetContext(window)) {
            ImmNotifyIME(context, NI_COMPOSITIONSTR, CPS_CANCEL, 0);
            ImmReleaseContext(window, context);
        }
    }
    composition.clear();
    composing = false;
    surrogate = 0;
}
int configure(lua_State* L) {
    const bool next = lua.toBoolean(L, 1);
    if (!next) {
        clearTogglePress();
        opened = wheel = false;
        submit = complete = false;
        if (!field)
            cancelComposition();
    }
    available = next;
    return 0;
}
int state(lua_State* L) {
    lua.createTable(L, 0, 10);
    auto boolean = [&](const char* key, bool value) {
        lua.pushBoolean(L, value);
        lua.setField(L, -2, key);
    };
    auto integer = [&](const char* key, long long value) {
        lua.pushInteger(L, value);
        lua.setField(L, -2, key);
    };
    boolean("open", opened);
    boolean("composing", composing);
    boolean("submit", submit);
    boolean("complete", complete);
    boolean("limit", editor.limit);
    integer("cursor", editor.cursor);
    integer("anchor", editor.anchor);
    integer("scroll", scroll);
    lua.pushLString(L, editor.text.data(), editor.text.size());
    lua.setField(L, -2, "text");
    lua.pushLString(L, composition.data(), composition.size());
    lua.setField(L, -2, "composition");
    submit = complete = false;
    scroll = 0;
    return 1;
}
int accept(lua_State*) {
    editor.accept();
    return 0;
}
int assign(lua_State* L) {
    std::size_t length = 0;
    const auto* value = lua.checkString(L, 1, &length);
    if (chat::validInput({value, length}))
        editor.assign({value, length});
    return 0;
}
int open(lua_State* L) {
    if (available && !field) {
        opened = lua.toBoolean(L, 1);
        wheel = false;
        if (!opened)
            cancelComposition();
    }
    return 0;
}
int modal(lua_State* L) {
    wheel = available && !field && lua.toBoolean(L, 1);
    return 0;
}
int pointer(lua_State* L) {
    const auto width = lua.checkNumber(L, 1), height = lua.checkNumber(L, 2);
    POINT point{};
    RECT client{};
    const bool active = window && opened && GetForegroundWindow() == window &&
                        GetCursorPos(&point) && ScreenToClient(window, &point) &&
                        GetClientRect(window, &client) && client.right > 0 && client.bottom > 0;
    lua.createTable(L, 0, 3);
    lua.pushNumber(L, active ? point.x * width / client.right : -1000);
    lua.setField(L, -2, "x");
    lua.pushNumber(L, active ? point.y * height / client.bottom : -1000);
    lua.setField(L, -2, "y");
    lua.pushBoolean(L, active && (GetAsyncKeyState(VK_LBUTTON) & 0x8000));
    lua.setField(L, -2, "down");
    return 1;
}
int caret(lua_State* L) {
    if (!window || !opened)
        return 0;
    const auto x = lua.checkNumber(L, 1), y = lua.checkNumber(L, 2), width = lua.checkNumber(L, 3),
               height = lua.checkNumber(L, 4);
    if (width <= 0 || height <= 0)
        return 0;
    RECT rect{};
    GetClientRect(window, &rect);
    if (auto context = ImmGetContext(window)) {
        POINT position{static_cast<LONG>(x * rect.right / width),
                       static_cast<LONG>(y * rect.bottom / height)};
        COMPOSITIONFORM form{CFS_POINT, position, {}};
        ImmSetCompositionWindow(context, &form);
        CANDIDATEFORM candidate{0, CFS_CANDIDATEPOS, position, {}};
        ImmSetCandidateWindow(context, &candidate);
        ImmReleaseContext(window, context);
    }
    return 0;
}
int clear(lua_State*) {
    reset();
    return 0;
}
int roll(lua_State* L) {
    const auto sides = lua.checkInteger(L, 1);
    if (sides < 1 || sides > chat::maxDice)
        return 0;
    const auto bound = static_cast<std::uint32_t>(sides);
    const auto threshold = static_cast<std::uint32_t>(-bound) % bound;
    std::uint32_t value = 0;
    do {
        if (BCryptGenRandom(nullptr, reinterpret_cast<PUCHAR>(&value), sizeof(value),
                            BCRYPT_USE_SYSTEM_PREFERRED_RNG) < 0)
            return 0;
    } while (value < threshold);
    lua.pushInteger(L, 1 + value % bound);
    return 1;
}
int limits(lua_State* L) {
    lua.createTable(L, 0, 4);
    for (const auto& [key, value] : {std::pair{"characters", chat::maxCharacters},
                                     {"commandBytes", chat::maxCommandBytes},
                                     {"history", chat::maxHistory},
                                     {"dice", static_cast<std::size_t>(chat::maxDice)}}) {
        lua.pushInteger(L, value);
        lua.setField(L, -2, key);
    }
    return 1;
}
} // namespace
void setToggleKey(unsigned virtualKey) {
    toggleKey = virtualKey;
    clearTogglePress();
}
std::optional<LRESULT> event(HWND hwnd, UINT message, WPARAM key, LPARAM data) {
    window = hwnd;
    if (message == WM_KILLFOCUS) {
        emotes::reset();
        cancelComposition();
        clearTogglePress();
        opened = wheel = false;
        submit = complete = false;
        if (field)
            fieldResult = VK_ESCAPE;
        consumedKeys = {};
        return {};
    }
    const bool keyUp = message == WM_KEYUP || message == WM_SYSKEYUP;
    if (key < consumedKeys.size()) {
        if (keyUp && consumedKeys[key]) {
            consumedKeys[key] = false;
            return 0;
        }
        if ((message == WM_KEYDOWN || message == WM_SYSKEYDOWN) && consumedKeys[key] && !opened &&
            !field)
            return 0;
    }
    const auto scan = data & scanCodeMask;
    if (heldToggleScan && keyUp &&
        (key == toggleKey || (key == VK_PROCESSKEY && scan == *heldToggleScan))) {
        heldToggleScan.reset();
        return 0;
    }
    // Windows delivers even an unmodified F10 as a system key. Leave Alt chords alone.
    const bool keyDown =
        message == WM_KEYDOWN || (message == WM_SYSKEYDOWN && !(data & (1ll << 29)));
    const auto virtualKey = keyDown && key == VK_PROCESSKEY ? ImmGetVirtualKey(hwnd) : key;
    if (!field && available && keyDown && virtualKey == toggleKey) {
        const bool repeat = (data & (1ll << 30)) != 0;
        const bool functionKey = toggleKey >= VK_F1 && toggleKey <= VK_F24;
        // Only tilde and function keys toggle a chat that is already open.
        // Other bindings keep their normal text-editing action on the next press.
        if (!opened || functionKey || toggleKey == VK_OEM_3 || (repeat && heldToggleScan)) {
            if (!repeat) {
                heldToggleScan = scan;
                opened = !opened;
                if (!opened)
                    cancelComposition();
                wheel = false;
                submit = complete = false;
            }
            if (!functionKey)
                toggleCharScan = scan;
            return 0;
        }
        clearTogglePress();
    }
    if ((message == WM_CHAR || message == WM_DEADCHAR) && matchesToggleChar(key, data)) {
        toggleCharScan.reset();
        return 0;
    }
    if (!field && (!opened || !available))
        return {};
    if (message == WM_SETCURSOR && LOWORD(data) == HTCLIENT) {
        SetCursor(LoadCursor(nullptr, IDC_ARROW));
        return TRUE;
    }
    if (message == WM_LBUTTONDOWN || message == WM_LBUTTONUP)
        return 0;
    if (message == WM_IME_SETCONTEXT)
        return DefWindowProcW(hwnd, message, key, data & ~ISC_SHOWUICOMPOSITIONWINDOW);
    if (message == WM_IME_STARTCOMPOSITION) {
        composing = true;
        return 0;
    }
    if (message == WM_IME_ENDCOMPOSITION) {
        composing = false;
        composition.clear();
        return 0;
    }
    if (message == WM_IME_COMPOSITION) {
        if (auto context = ImmGetContext(hwnd)) {
            auto read = [&](DWORD flag) {
                const auto bytes = ImmGetCompositionStringW(context, flag, nullptr, 0);
                if (bytes <= 0 ||
                    bytes > static_cast<LONG>(chat::maxCommandBytes * sizeof(wchar_t)))
                    return std::string{};
                std::wstring text(bytes / sizeof(wchar_t), L'\0');
                ImmGetCompositionStringW(context, flag, text.data(), bytes);
                return utf8(text);
            };
            if (data & GCS_RESULTSTR) {
                insertText(read(GCS_RESULTSTR));
                composition.clear();
            }
            if (data & GCS_COMPSTR)
                composition = read(GCS_COMPSTR);
            ImmReleaseContext(hwnd, context);
        }
        return 0;
    }
    if (composing)
        return DefWindowProcW(hwnd, message, key, data);
    if (field && message == WM_SYSCHAR)
        return 0;
    if (message == WM_CHAR) {
        if (key < 0x20)
            return 0;
        if (key >= 0xd800 && key <= 0xdbff)
            surrogate = static_cast<unsigned short>(key);
        else {
            std::wstring value;
            if (surrogate)
                value.push_back(static_cast<wchar_t>(surrogate));
            surrogate = 0;
            value.push_back(static_cast<wchar_t>(key));
            auto text = utf8(value);
            if (!text.empty())
                insertText(text);
        }
        return 0;
    }
    if (message == WM_MOUSEWHEEL) {
        scroll += static_cast<short>(HIWORD(key)) / WHEEL_DELTA;
        return 0;
    }
    if (message == WM_KEYDOWN || (field && message == WM_SYSKEYDOWN)) {
        // Leave window-manager shortcuts (Alt+F4/Tab) to the OS.
        if (message == WM_SYSKEYDOWN && (key == VK_F4 || key == VK_TAB))
            return {};
        if (key < consumedKeys.size())
            consumedKeys[key] = true;
        auto& input = activeEditor();
        const bool control = GetKeyState(VK_CONTROL) < 0, shift = GetKeyState(VK_SHIFT) < 0;
        if (control && key == 'A') {
            input.anchor = 0;
            input.cursor = input.text.size();
        } else if (control && (key == 'C' || key == 'X'))
            clipboard(key == 'X');
        else if (control && key == 'V')
            paste();
        else if (key == VK_LEFT || key == VK_RIGHT)
            input.move(key == VK_LEFT ? -1 : 1, shift);
        else if (key == VK_HOME || key == VK_END)
            input.move(key == VK_HOME ? -1 : 1, shift, true);
        else if (key == VK_BACK || key == VK_DELETE)
            input.erase(key == VK_BACK ? -1 : 1);
        else if (!field && (key == VK_UP || key == VK_DOWN))
            editor.recall(key == VK_UP ? -1 : 1);
        else if (!field && (key == VK_PRIOR || key == VK_NEXT))
            scroll += key == VK_PRIOR ? 5 : -5;
        else if (key == VK_ESCAPE) {
            if (field)
                fieldResult = VK_ESCAPE;
            else {
                opened = false;
                submit = complete = false;
            }
        } else if (!(data & (1ll << 30))) {
            if (key == VK_RETURN) {
                if (field)
                    fieldResult = VK_RETURN;
                else
                    submit = true;
            }
            if (!field && key == VK_TAB)
                complete = true;
        }
        return 0;
    }
    // Releases of keys held before opening must still clear the game's state.
    // Releases paired with captured presses were consumed above.
    return {};
}
void beginField(TextField kind, std::string_view value) {
    cancelComposition();
    clearTogglePress();
    opened = wheel = submit = complete = false;
    field = kind;
    fieldResult = 0;
    fieldEditor.reset();
    fieldEditor.characterLimit = kind == TextField::address ? lan::maxHostAddressLength
                                 : kind == TextField::port  ? 5
                                                            : 8;
    insertText(std::string(value));
}
void endField() {
    if (field)
        cancelComposition();
    field.reset();
    fieldResult = 0;
    fieldEditor.reset();
}
bool fieldActive() {
    return field.has_value();
}
std::string_view fieldText() {
    return fieldEditor.text;
}
int fieldKey() {
    const auto value = fieldResult;
    fieldResult = 0;
    return value;
}
bool capturesInput() {
    return field || (available && (opened || wheel));
}
void reset() {
    endField();
    cancelComposition();
    clearTogglePress();
    editor.reset();
    opened = wheel = available = submit = complete = false;
    scroll = 0;
    consumedKeys = {};
}
bool bind(lua_State* L, HMODULE module) {
    if (!lua.load(module,
                  {lua::Symbol::pushClosure, lua::Symbol::setField, lua::Symbol::createTable,
                   lua::Symbol::pushBoolean, lua::Symbol::pushInteger, lua::Symbol::pushNumber,
                   lua::Symbol::pushLString, lua::Symbol::toBoolean, lua::Symbol::checkString,
                   lua::Symbol::checkNumber, lua::Symbol::checkInteger}))
        return false;
    for (const auto& [name, function] :
         {std::pair<const char*, lua::Function>{"chat_ui_available", configure},
          {"chat_ui_state", state},
          {"chat_ui_accept", accept},
          {"chat_ui_text", assign},
          {"chat_ui_open", open},
          {"chat_ui_modal", modal},
          {"chat_ui_caret", caret},
          {"chat_ui_pointer", pointer},
          {"chat_ui_copy", copy},
          {"chat_ui_reset", clear},
          {"chat_limits", limits},
          {"chat_roll", roll}}) {
        lua.pushClosure(L, function, 0);
        lua.setField(L, -2, name);
    }
    return true;
}
} // namespace isaac::chat_input
