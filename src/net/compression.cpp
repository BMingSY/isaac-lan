#include "net/compression.h"
#include "net/protocol.h"
#include "core/deflate.h"
#include "core/record_delta.h"
#include "core/zstd.h"
#include <windows.h>
#include <cstring>
#include <string>

namespace isaac::lan {
struct StateCompression::Impl {
    std::size_t limit = maxWorldSize;
    compression::Zstd zstd;
    HMODULE module = nullptr;
    HANDLE compressor = nullptr, decompressor = nullptr;
    using Create = BOOL(WINAPI*)(DWORD, void*, HANDLE*);
    using Close = BOOL(WINAPI*)(HANDLE);
    using Transform = BOOL(WINAPI*)(HANDLE, LPCVOID, SIZE_T, PVOID, SIZE_T, PSIZE_T);
    Create createCompressor = nullptr, createDecompressor = nullptr;
    Close closeCompressor = nullptr, closeDecompressor = nullptr;
    Transform compress = nullptr, decompress = nullptr;
    template <class T> void bind(T& target, const char* name) {
        const auto proc = GetProcAddress(module, name);
        static_assert(sizeof(target) == sizeof(proc));
        std::memcpy(&target, &proc, sizeof(proc));
        if (!target)
            throw std::runtime_error("Windows Compression API unavailable");
    }
    void initialize() {
        if (compressor && decompressor)
            return;
        wchar_t system[MAX_PATH]{};
        if (!GetSystemDirectoryW(system, MAX_PATH))
            throw std::runtime_error("Cannot locate Windows compression library");
        module = LoadLibraryW((std::wstring(system) + L"\\cabinet.dll").c_str());
        if (!module)
            throw std::runtime_error("Cannot load Windows compression library");
        bind(createCompressor, "CreateCompressor");
        bind(createDecompressor, "CreateDecompressor");
        bind(closeCompressor, "CloseCompressor");
        bind(closeDecompressor, "CloseDecompressor");
        bind(compress, "Compress");
        bind(decompress, "Decompress");
        // COMPRESS_ALGORITHM_XPRESS_HUFF, buffer mode (no raw flag).
        if (!createCompressor(4, nullptr, &compressor) ||
            !createDecompressor(4, nullptr, &decompressor))
            throw std::runtime_error("Cannot initialize state compression");
    }
    ~Impl() {
        if (compressor && closeCompressor)
            closeCompressor(compressor);
        if (decompressor && closeDecompressor)
            closeDecompressor(decompressor);
        if (module)
            FreeLibrary(module);
    }
};
StateCompression::StateCompression() : StateCompression(maxWorldSize) {}
StateCompression::StateCompression(std::size_t limit) : impl(std::make_unique<Impl>()) {
    if (!limit || limit > maxSnapshotSize)
        throw std::runtime_error("Invalid compression limit");
    impl->limit = limit;
}
StateCompression::~StateCompression() = default;
std::vector<std::uint8_t> StateCompression::compress(std::span<const std::uint8_t> bytes,
                                                     std::span<const std::uint8_t> baseline,
                                                     compression::Effort effort) {
    if (bytes.empty() || bytes.size() > impl->limit || baseline.size() > impl->limit)
        throw std::runtime_error("Invalid state compression size");
    const auto compressed = impl->zstd.compress(bytes, impl->limit, baseline, effort);
    const bool packed = compressed.size() < bytes.size();
    const auto payload = packed ? std::span<const std::uint8_t>(compressed) : bytes;
    std::vector<std::uint8_t> result(payload.size() + headerSize);
    result[0] = packed ? (baseline.empty() ? Mode::zstd : Mode::zstdPrefix) : Mode::raw;
    for (unsigned i = 0; i < 4; ++i)
        result[1 + i] = static_cast<std::uint8_t>(bytes.size() >> (24 - i * 8));
    std::memcpy(result.data() + headerSize, payload.data(), payload.size());
    return result;
}
std::vector<std::uint8_t> StateCompression::compressWorld(std::span<const std::uint8_t> bytes,
                                                          std::span<const std::uint8_t> baseline,
                                                          RecordPreference* preference,
                                                          core::record_delta::RowCache* cache,
                                                          compression::Effort effort) {
    std::vector<std::uint8_t> ordinary;
    const auto fallback = [&]() {
        if (preference)
            *preference = {};
        return ordinary.empty() ? compress(bytes, baseline) : std::move(ordinary);
    };
    if (bytes.size() > impl->limit || baseline.size() > impl->limit ||
        !core::record_delta::framed(bytes) ||
        (!baseline.empty() && !core::record_delta::framed(baseline)))
        return fallback();
    // Predictable records can save bytes even when the ordinary frame already
    // fits a datagram. Skip tiny updates and unmarked dependency bundles.
    constexpr std::size_t minimumRecordCandidate = 256;
    if (!preference || !preference->prefer(bytes.size(), baseline.size())) {
        ordinary = compress(bytes, baseline);
        if (ordinary.size() < minimumRecordCandidate)
            return fallback();
    }
    std::vector<std::uint8_t> patch;
    try {
        patch = core::record_delta::encode(bytes, baseline, cache);
    } catch (const std::runtime_error&) {
        // Opaque rows with a different key layout can still use the ordinary
        // encoding. A receiver that was sent a record patch validates it strictly.
        return fallback();
    }
    if (patch.empty() || patch.size() > impl->limit)
        return fallback();
    auto packed = compress(patch, baseline, effort);
    const auto length = packed.size() + headerSize;
    if (ordinary.empty() && !preference->comparable(length))
        ordinary = compress(bytes, baseline);
    if (!ordinary.empty() && length >= ordinary.size())
        return fallback();
    if (preference)
        preference->observe(length, ordinary.size());
    packed.insert(packed.begin(), headerSize, 0);
    packed.front() = baseline.empty() ? Mode::records : Mode::recordsPrefix;
    for (unsigned i = 0; i < 4; ++i)
        packed[1 + i] = static_cast<std::uint8_t>(bytes.size() >> (24 - i * 8));
    return packed;
}
std::vector<std::uint8_t> StateCompression::expandWorld(std::span<const std::uint8_t> bytes,
                                                        std::span<const std::uint8_t> baseline) {
    if (bytes.empty() || (bytes.front() != Mode::records && bytes.front() != Mode::recordsPrefix))
        return expand(bytes, baseline);
    Reader reader(bytes);
    const auto mode = reader.u8();
    const auto size = reader.u32();
    if (bytes.size() <= 2 * headerSize || bytes.size() > impl->limit + headerSize || !size ||
        size > impl->limit || (mode == Mode::recordsPrefix) != !baseline.empty())
        throw std::runtime_error("Invalid compressed record header");
    const auto inner = bytes[headerSize];
    if (inner != Mode::raw && inner != (baseline.empty() ? Mode::zstd : Mode::zstdPrefix))
        throw std::runtime_error("Invalid record compression mode");
    const auto patch = expand(bytes.subspan(headerSize), baseline);
    return core::record_delta::expand(patch, baseline, size);
}
std::vector<std::uint8_t> StateCompression::expand(std::span<const std::uint8_t> bytes,
                                                   std::span<const std::uint8_t> baseline) {
    Reader reader(bytes);
    const auto mode = reader.u8();
    const auto size = reader.u32();
    if (mode > Mode::zstdPrefix || !size || size > impl->limit || bytes.size() <= headerSize ||
        bytes.size() > impl->limit + headerSize || baseline.size() > impl->limit ||
        (mode == Mode::zstdPrefix && baseline.empty()) ||
        (mode != Mode::zstdPrefix && mode != Mode::raw && !baseline.empty()))
        throw std::runtime_error("Invalid compressed state header");
    if (mode == Mode::zstd || mode == Mode::zstdPrefix)
        return impl->zstd.expand(bytes.subspan(headerSize), size, impl->limit, baseline);
    if (mode == Mode::raw) {
        if (bytes.size() - headerSize != size)
            throw std::runtime_error("Invalid plain state size");
        return {bytes.begin() + headerSize, bytes.end()};
    }
    if (mode == Mode::deflate)
        return compression::inflate(bytes.subspan(headerSize), size, impl->limit);
    impl->initialize();
    std::vector<std::uint8_t> result(size);
    SIZE_T written = 0;
    if (!impl->decompress(impl->decompressor, bytes.data() + headerSize, bytes.size() - headerSize,
                          result.data(), result.size(), &written) ||
        written != size)
        throw std::runtime_error("Invalid compressed world state");
    return result;
}
} // namespace isaac::lan
