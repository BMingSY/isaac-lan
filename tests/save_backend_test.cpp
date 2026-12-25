#include "test_support.h"
#include "engine/save.h"
#ifdef ISAAC_LAN_TEST_REPENTANCE
#include "engine/versions/repentance/entrypoints.h"
#include "engine/versions/repentance/layout.h"
namespace backend = isaac::engine::repentance;
#else
#include "engine/versions/repentance_plus/entrypoints.h"
#include "engine/versions/repentance_plus/layout.h"
namespace backend = isaac::engine::repentance_plus;
#endif
#define WIN32_LEAN_AND_MEAN
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <algorithm>
#include <array>
#include <cstring>
#include <limits>
#include <string_view>

namespace {
using namespace std::string_view_literals;
constexpr unsigned imageSize = 0x900000, stateSize = 0x21000;
constexpr std::uintptr_t previousStream = 0x12345678;
#ifdef ISAAC_LAN_TEST_REPENTANCE
constexpr auto oldestHeader = "ISAACNG_GSR0131"sv, currentHeader = "ISAACNG_GSR0146"sv;
constexpr std::array incompatibleHeaders{"ISAACNG_GSR0130"sv, "ISAACNG_GSR0147"sv,
                                         "ISAACNG_GSR0170"sv, "ISAACNG_GSR146x"sv};
constexpr std::array<unsigned, 4> nativeFileNames{0x1fa60, 0x1fa78, 0x1fa98, 0x1fab0};
#else
constexpr auto oldestHeader = "ISAACNG_GSR0155"sv, currentHeader = "ISAACNG_GSR0171"sv;
constexpr std::array incompatibleHeaders{"ISAACNG_GSR0154"sv, "ISAACNG_GSR0172"sv,
                                         "ISAACNG_GSR0146"sv, "ISAACNG_GSR170x"sv};
constexpr std::array<unsigned, 4> nativeFileNames{0x1fed0, 0x1fee8, 0x1ff24, 0x1ff3c};
#endif
constexpr unsigned previousChecksum = 0x13579bdf;
constexpr auto savedBytes(std::string_view header) {
    std::array<std::uint8_t, 24> bytes{};
    std::copy(header.begin(), header.end(), bytes.begin());
    bytes.back() = 23;
    return bytes;
}
constexpr auto payload = savedBytes(currentHeader);
enum class Mode { normal, reject, shortRead, badSeek, overflow, writeOnRead, throwError };
Mode mode;
unsigned clears, captures, writes, reads;
std::vector<std::uint8_t> manager(backend::layout::manager::saveState + stateSize);
std::vector<std::uint8_t> separate(stateSize);
std::uint8_t* image;
void* expectedState;
std::array<std::uint8_t, 4> game;

template <class T> T& at(void* memory, unsigned offset) {
    return *reinterpret_cast<T*>(static_cast<std::uint8_t*>(memory) + offset);
}
template <class Fn> Fn method(void* stream, unsigned slot) {
    return reinterpret_cast<Fn>(at<void**>(stream, 0)[slot]);
}
using Transfer = unsigned(__attribute__((thiscall)) *)(void*, void*, unsigned, unsigned);
using Tell = long(__attribute__((thiscall)) *)(void*);
using Seek = void(__attribute__((thiscall)) *)(void*, long, int);
using Eof = bool(__attribute__((thiscall)) *)(void*);

void* contextStream(void* state, void* context) {
    require(state == expectedState, "Wrong GameState thiscall receiver");
    const auto stream = at<void*>(context, 0);
    require(reinterpret_cast<std::uintptr_t>(stream) ==
                at<std::uintptr_t>(state, backend::layout::gameState::stream),
            "Context and bound native stream differ");
    require(std::strcmp(at<const char*>(context, 4), "isaac-lan/session") == 0,
            "Context path differs");
    require(at<unsigned>(context, 8) == 0 && at<unsigned>(context, 12) == 0 &&
                at<unsigned>(context, 16) == 0 && at<unsigned>(context, 20) == 0xfedcba76 &&
                at<unsigned>(context, 24) == 1,
            "Native checksum context layout differs");
    return stream;
}
bool __attribute__((thiscall)) writer(void* state, void* context) {
    ++writes;
    const auto stream = contextStream(state, context);
    if (mode == Mode::throwError)
        throw std::runtime_error("fixture failure");
    const auto write = method<Transfer>(stream, 7);
    require(write(stream, const_cast<std::uint8_t*>(payload.data()), 4, payload.size() / 4) == 6,
            "Stream write returns element count");
    require(method<Tell>(stream, 1)(stream) == static_cast<long>(payload.size()) &&
                method<Tell>(stream, 2)(stream) == static_cast<long>(payload.size()),
            "Size and position slots differ");
    if (mode == Mode::overflow)
        require(write(stream, nullptr, std::numeric_limits<unsigned>::max(), 2) == 0,
                "Overflowing write must fail before touching its buffer");
    return mode != Mode::reject;
}
bool readState(void* state, void* context) {
    ++reads;
    const auto stream = contextStream(state, context);
#ifdef ISAAC_LAN_TEST_REPENTANCE
    // Model the mandatory Repentance disk-save checksum comparison independently
    // of its production layout. The reader must still reject invalid bytes.
    std::uint32_t trailer;
    std::memcpy(&trailer, payload.data() + payload.size() - sizeof(trailer), sizeof(trailer));
    require(at<unsigned>(manager.data(), 0xf28) == (trailer ^ 0x96696996),
            "Memory restore compared against the unrelated last disk save");
#endif
    for (const auto offset : nativeFileNames)
        require(at<char>(state, offset) == 0 && at<unsigned>(state, offset + 16) == 0 &&
                    at<unsigned>(state, offset + 20) == 15,
                "Native error handler must not see local or Steam save filenames");
    if (mode == Mode::throwError)
        throw std::runtime_error("fixture failure");
    std::array<std::uint8_t, payload.size() + 1> actual{};
    const auto read = method<Transfer>(stream, 5);
    const auto count = mode == Mode::shortRead ? actual.size() : payload.size();
    require(read(stream, actual.data(), 1, count) == payload.size(), "Unexpected read count");
    if (!std::equal(payload.begin(), payload.end(), actual.begin()))
        return false;
    require(method<Eof>(stream, 4)(stream), "EOF vtable slot differs");
    const auto seek = method<Seek>(stream, 3);
    seek(stream, -4, 2);
    require(method<Tell>(stream, 2)(stream) == 20, "Relative-to-end seek differs");
    if (mode == Mode::badSeek)
        seek(stream, -25, 2);
    if (mode == Mode::writeOnRead)
        require(method<Transfer>(stream, 7)(stream, actual.data(), 1, 1) == 0,
                "Read stream must reject writes");
    return mode != Mode::reject;
}
#ifdef ISAAC_LAN_TEST_REPENTANCE
bool __attribute__((thiscall)) reader(void* state, void* context) {
    return readState(state, context);
}
#else
bool __attribute__((thiscall)) reader(void* state, void* context, bool checkProgress) {
    require(!checkProgress, "LAN reader must not reject host progress");
    return readState(state, context);
}
#endif
void __attribute__((thiscall)) clear(void* state) {
    ++clears;
    require(state == expectedState, "Clear received another state");
    require(at<std::uintptr_t>(state, backend::layout::gameState::stream) == previousStream,
            "Native Clear must precede borrowing the stream slot");
}
#ifdef ISAAC_LAN_TEST_REPENTANCE
void __attribute__((thiscall)) capture(void* object, void* state) {
#else
void __attribute__((thiscall)) capture(void* object, void* state, std::uint32_t reserved) {
    require(reserved == 0, "Uninitialized capture argument");
#endif
    ++captures;
    require(object == game.data() && state == expectedState, "Capture receivers differ");
}
void jump(unsigned rva, auto fn) {
    const auto target = reinterpret_cast<std::uintptr_t>(fn);
    image[rva] = 0xe9;
    at<std::uint32_t>(image, rva + 1) =
        static_cast<std::uint32_t>(target - reinterpret_cast<std::uintptr_t>(image + rva + 5));
}
void prepare(void* state, Mode next = Mode::normal) {
    mode = next;
    expectedState = state;
    clears = reads = writes = captures = 0;
    std::memset(state, 0xa5, stateSize);
    at<std::uintptr_t>(state, backend::layout::gameState::stream) = previousStream;
#ifdef ISAAC_LAN_TEST_REPENTANCE
    at<unsigned>(manager.data(), 0xf28) = previousChecksum;
#endif
    // Exact-byte restoration includes strings with heap storage and embedded
    // nulls; the extension must neither allocate nor free those native buffers.
    for (const auto offset : nativeFileNames)
        at<unsigned>(state, offset + 20) = 32;
}
void checkRestored(const std::vector<std::uint8_t>& before) {
    require(std::memcmp(expectedState, before.data(), stateSize) == 0,
            "Borrowed native stream/filename fields were not restored");
#ifdef ISAAC_LAN_TEST_REPENTANCE
    require(at<unsigned>(manager.data(), 0xf28) == previousChecksum,
            "Memory restore retained a checkpoint's checksum in native disk-save state");
#endif
}
void contract() {
    const auto base = reinterpret_cast<std::uintptr_t>(image);
    auto* native = manager.data() + backend::layout::manager::saveState;
    for (auto* state : {native, separate.data()}) {
        prepare(state);
        const std::vector<std::uint8_t> before(state, state + stateSize);
        const auto encoded =
            state == native ? isaac::save::capture(base)
                            : isaac::save::encodeAt(base, reinterpret_cast<std::uintptr_t>(state));
        require(encoded == std::vector<std::uint8_t>(payload.begin(), payload.end()),
                "Save encoding differs from native output");
        require(writes == 1 && captures == (state == native ? 1u : 0u), "Capture order differs");
        checkRestored(before);
        for (unsigned repeat = 0; repeat < 3; ++repeat) {
            const bool ok =
                state == native
                    ? isaac::save::decode(base, encoded)
                    : isaac::save::decodeAt(base, reinterpret_cast<std::uintptr_t>(state), encoded);
            require(ok && clears == repeat + 1 && reads == repeat + 1,
                    "Repeated decode did not clear and read exactly once");
            checkRestored(before);
        }
        for (auto next : {Mode::reject, Mode::shortRead, Mode::badSeek, Mode::writeOnRead}) {
            mode = next;
            require(!isaac::save::decodeAt(base, reinterpret_cast<std::uintptr_t>(state), encoded),
                    "Native/stream read failure was ignored");
            checkRestored(before);
        }
        mode = Mode::normal;
        auto damaged = encoded;
        damaged[16] ^= 1;
        require(!isaac::save::decodeAt(base, reinterpret_cast<std::uintptr_t>(state), damaged),
                "Memory restore ignored native rejection of a damaged body with the same trailer");
        checkRestored(before);
        for (auto next : {Mode::reject, Mode::overflow}) {
            mode = next;
            require(isaac::save::encodeAt(base, reinterpret_cast<std::uintptr_t>(state)).empty(),
                    "Native/stream write failure was ignored");
            checkRestored(before);
        }
        mode = Mode::throwError;
        rejects(
            [&] { isaac::save::decodeAt(base, reinterpret_cast<std::uintptr_t>(state), encoded); },
            "Read fixture exception was lost");
        checkRestored(before);
        rejects([&] { isaac::save::encodeAt(base, reinterpret_cast<std::uintptr_t>(state)); },
                "Write fixture exception was lost");
        checkRestored(before);
        mode = Mode::normal;
        clears = reads = 0;
        require(isaac::save::supportsFormat(savedBytes(oldestHeader)) &&
                    isaac::save::supportsFormat(encoded),
                "Supported native save versions were rejected");
#ifndef ISAAC_LAN_TEST_REPENTANCE
        require(isaac::save::supportsFormat(savedBytes("ISAACNG_GSR0170")),
                "Existing Repentance+ run rejected");
#endif
        for (const auto header : incompatibleHeaders)
            require(!isaac::save::decodeAt(base, reinterpret_cast<std::uintptr_t>(state),
                                           savedBytes(header)),
                    "Incompatible native save header was accepted");
        for (const auto index : {0, 15}) {
            auto malformed = encoded;
            malformed[index] = 'X';
            require(!isaac::save::supportsFormat(malformed),
                    "Malformed native header was accepted");
        }
        const std::vector<std::uint8_t> oversized(8 * 1024 * 1024 + 1);
        require(
            !isaac::save::decodeAt(base, reinterpret_cast<std::uintptr_t>(state),
                                   std::span(payload).first(19)) &&
                !isaac::save::decodeAt(base, reinterpret_cast<std::uintptr_t>(state), oversized),
            "Unbounded save was accepted");
        require(clears == 0 && reads == 0, "Rejected headers or sizes touched native state");
        checkRestored(before);
    }
}
} // namespace
int main(int argc, char** argv) {
    image = static_cast<std::uint8_t*>(
        VirtualAlloc(nullptr, imageSize, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE));
    if (!image)
        return 2;
    at<void*>(image, backend::globals::manager) = manager.data();
    at<void*>(image, backend::globals::game) = game.data();
    jump(backend::entry::engineSaveWrite, writer);
    jump(backend::entry::engineSaveRead, reader);
    jump(backend::entry::runtimeNetClear, clear);
    jump(backend::entry::runtimeNetCapture, capture);
    FlushInstructionCache(GetCurrentProcess(), image, imageSize);
    const auto result = runTests(argc, argv, {{"save-contract", contract}});
    VirtualFree(image, 0, MEM_RELEASE);
    return result;
}
