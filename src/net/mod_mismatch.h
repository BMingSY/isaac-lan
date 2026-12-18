#pragma once
#include "core/mod_manifest.h"
#include "net/protocol.h"

namespace isaac::lan {
// Reliable, ordered rejection only. The normal hello and welcome contain
// the original fingerprints, never a list of installed Mods.
class ModMismatch {
    static constexpr std::size_t digestBytes = 64, maxPackages = 1024, batchSize = 15;
    static constexpr std::size_t headerSize =
        1 + 2 * sizeof(std::uint16_t) + 2 * (sizeof(std::uint16_t) + digestBytes);
    static constexpr std::size_t entrySize =
        3 * sizeof(std::uint16_t) + digestBytes + ModPackage::maxIdBytes + ModPackage::maxNameBytes;
    static_assert(headerSize + batchSize * entrySize <= maxMessageSize);
    static bool digest(std::string_view s) {
        return s.size() == digestBytes && s.find_first_not_of("0123456789abcdef") == s.npos;
    }
    static bool valid(const ModPackage& item) {
        return digest(item.digest) && ModPackage::validId(item.workshopId) &&
               ModPackage::validName(item.name);
    }
    ModManifest received;
    std::optional<std::size_t> expected;

  public:
    template <class Send> static void send(const ModManifest& mods, Send emit) {
        const bool available = digest(mods.files) && mods.packages.size() <= maxPackages &&
                               std::all_of(mods.packages.begin(), mods.packages.end(), valid);
        const auto total = available ? mods.packages.size() : 0;
        for (std::size_t offset = 0;; offset += batchSize) {
            Writer w(Message::modMismatch);
            w.u16(total);
            w.u16(offset);
            if (!offset) {
                w.string(available ? mods.files : "");
                w.string(available && digest(mods.registrations) ? mods.registrations : "");
            }
            const auto end = std::min(total, offset + batchSize);
            for (auto i = offset; i < end; ++i) {
                const auto& item = mods.packages[i];
                w.string(item.digest);
                w.string(item.workshopId);
                w.string(item.name);
            }
            emit(w);
            if (end == total)
                return;
        }
    }

    bool started() const {
        return expected.has_value();
    }
    std::optional<ModDifference> read(Reader& r, const ModManifest& local) {
        const std::size_t total = r.u16(), offset = r.u16();
        if (total > maxPackages || offset != received.packages.size() ||
            (expected && (*expected != total || offset >= total)))
            throw std::runtime_error("Invalid Mod manifest sequence");
        if (!expected) {
            received.files = r.string();
            received.registrations = r.string();
            if ((!digest(received.files) && (!received.files.empty() || total)) ||
                (!received.registrations.empty() && !digest(received.registrations)))
                throw std::runtime_error("Invalid Mod manifest fingerprint");
            expected = total;
        }
        for (auto i = offset; i < std::min(total, offset + batchSize); ++i) {
            ModPackage item{r.string(), r.string(), r.string()};
            if (!valid(item))
                throw std::runtime_error("Invalid Mod manifest entry");
            received.packages.push_back(std::move(item));
        }
        r.finish();
        if (received.packages.size() < total)
            return {};
        return compareMods(received, local);
    }
};
} // namespace isaac::lan
