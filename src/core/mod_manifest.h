#pragma once
#include "core/chat.h"
#include <algorithm>
#include <string>
#include <vector>

namespace isaac {
struct ModPackage {
    static constexpr std::size_t maxNameBytes = 160, maxIdBytes = 20;
    std::string digest, workshopId, name;

    static bool validId(std::string_view id) {
        return id.size() <= maxIdBytes && id.find_first_not_of("0123456789") == id.npos;
    }
    static bool validName(std::string_view value) {
        return !value.empty() && value.size() <= maxNameBytes &&
               value.find_first_of("\r\n\t") == value.npos && chat::boundaries(value).has_value();
    }
};
struct ModManifest {
    std::string files, registrations;
    std::vector<ModPackage> packages;
};
struct ModDifference {
    enum class Kind { unchecked, files, registration, order };
    Kind kind = Kind::unchecked;
    std::vector<std::string> missing, extra, changed;
};

// Called only after the ordered fingerprint failed. Display names and Workshop
// identities help explain a rejection but never decide admission.
inline ModDifference compareMods(const ModManifest& host, const ModManifest& guest) {
    ModDifference result;
    if (host.files.empty() || guest.files.empty())
        return result;
    if (host.files == guest.files) {
        if (!host.registrations.empty() && !guest.registrations.empty())
            result.kind = host.registrations == guest.registrations
                              ? ModDifference::Kind::order
                              : ModDifference::Kind::registration;
        return result;
    }

    // Consume exact copies first, even when the enclosing folders differ.
    // Pair the remaining packages by Workshop ID before falling back to names.
    std::vector<bool> paired(host.packages.size()), used(guest.packages.size());
    const auto match = [&](auto same, bool changed) {
        for (std::size_t i = 0; i < host.packages.size(); ++i) {
            if (paired[i])
                continue;
            const auto& expected = host.packages[i];
            for (std::size_t j = 0; j < guest.packages.size(); ++j) {
                const auto& actual = guest.packages[j];
                if (used[j] || !same(expected, actual))
                    continue;
                paired[i] = used[j] = true;
                if (changed)
                    result.changed.push_back(actual.name);
                break;
            }
        }
    };
    match([](const auto& a, const auto& b) { return a.digest == b.digest; }, false);
    match([](const auto& a,
             const auto& b) { return !a.workshopId.empty() && a.workshopId == b.workshopId; },
          true);
    match(
        [](const auto& a, const auto& b) {
            return (a.workshopId.empty() || b.workshopId.empty()) && a.name == b.name;
        },
        true);
    const auto label = [](const ModPackage& item, const ModManifest& other) {
        if (!item.workshopId.empty() &&
            std::any_of(other.packages.begin(), other.packages.end(), [&](const auto& candidate) {
                return candidate.name == item.name && candidate.workshopId != item.workshopId;
            }))
            return item.name + " (#" + item.workshopId + ")";
        return item.name;
    };
    for (std::size_t i = 0; i < paired.size(); ++i)
        if (!paired[i])
            result.missing.push_back(label(host.packages[i], guest));
    for (std::size_t i = 0; i < used.size(); ++i)
        if (!used[i])
            result.extra.push_back(label(guest.packages[i], host));
    for (auto* names : {&result.missing, &result.extra, &result.changed}) {
        if (!names->empty())
            result.kind = ModDifference::Kind::files;
        std::sort(names->begin(), names->end());
    }
    return result;
}
} // namespace isaac
