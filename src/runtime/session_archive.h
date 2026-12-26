#pragma once
#include "core/room_options.h"
#include "net/player_roster.h"
#include "net/protocol.h"
#include "runtime/saved_location.h"
#include <bit>
#include <cmath>

namespace isaac::lan {
struct Archive {
    SyncMode mode = SyncMode::state;
    std::string fingerprint;
    Start settings;
    std::vector<rooms::SavedLocation> locations;
    std::vector<std::uint8_t> game;
    std::optional<PlayerRoster> roster;
    static constexpr std::string_view currentFormat = "IsaacLAN/save/12";
    static constexpr unsigned legacyCharacters = 4;
    // Checkpoints are delivered to all peers. Keep reconnect identities on the host.
    std::vector<std::uint8_t> encode() const {
        return encodeCheckpoint(fingerprint);
    }
    std::vector<std::uint8_t> encodeCheckpoint(std::string_view sessionFingerprint) const {
        return encode(nullptr, sessionFingerprint);
    }
    std::vector<std::uint8_t> encodeForStorage() const {
        return encode(roster ? &*roster : nullptr, fingerprint);
    }

  private:
    std::vector<std::uint8_t> encode(const PlayerRoster* owners, std::string_view build) const {
        Writer w(Message::snapshot);
        if (locations.empty() || locations.size() > maxPlayers)
            throw std::runtime_error("Invalid saved player count");
        if (owners && !owners->valid(locations.size()))
            throw std::runtime_error("Invalid saved player identities");
        if (mode != SyncMode::state && mode != SyncMode::lockstep)
            throw std::runtime_error("Invalid saved synchronization mode");
        w.string(currentFormat);
        w.u8(static_cast<std::uint8_t>(mode));
        w.u8(owners != nullptr);
        w.string(build);
        w.string(settings.seed);
        w.u8(settings.difficulty);
        w.u16(settings.rules.id);
        w.u16(settings.rules.version);
        w.u16(settings.rules.character);
        w.u8(settings.rules.difficulty);
        w.u8(settings.rules.transient);
        w.u64(settings.rules.options);
        w.u64(settings.rules.contract);
        w.u8(static_cast<std::uint8_t>(locations.size()));
        for (unsigned i = 0; i < std::max<std::size_t>(legacyCharacters, locations.size()); ++i)
            w.u16(settings.characters[i]);
        w.progress(settings.progress);
        w.u8(static_cast<std::uint8_t>(locations.size()));
        for (const auto& p : locations) {
            w.u32(p.dimension);
            w.u32(p.index);
            w.u32(std::bit_cast<std::uint32_t>(p.x));
            w.u32(std::bit_cast<std::uint32_t>(p.y));
        }
        if (owners) {
            w.u8(static_cast<std::uint8_t>(owners->source));
            w.u8(owners->bots);
            for (const auto& id : owners->players)
                w.string(id);
        }
        w.blob(game);
        w.u64(snapshotHash(w.bytes));
        // The file reader limits the whole archive, including progression,
        // locations and checksum, rather than only its native game blob.
        if (w.bytes.size() > maxSnapshotSize)
            throw std::runtime_error("Saved session exceeds archive size limit");
        return w.bytes;
    }

  public:
    static Archive decode(std::span<const std::uint8_t> bytes) {
        if (bytes.size() < 8 || bytes.size() > maxSnapshotSize)
            throw std::runtime_error("Invalid saved session size");
        Reader checksum(bytes.last(8));
        if (checksum.u64() != snapshotHash(bytes.first(bytes.size() - 8)))
            throw std::runtime_error("Saved session is damaged");
        Reader r(bytes.first(bytes.size() - 8));
        if (r.u8() != static_cast<unsigned>(Message::snapshot))
            throw std::runtime_error("Unsupported saved session");
        const auto format = r.string();
        const bool hasMetadata = format == currentFormat || format == "IsaacLAN/save/11";
        if (format != "IsaacLAN/save/3" && format != "IsaacLAN/save/4" &&
            format != "IsaacLAN/save/5" && format != "IsaacLAN/save/6" &&
            format != "IsaacLAN/save/7" && format != "IsaacLAN/save/8" &&
            format != "IsaacLAN/save/9" && format != "IsaacLAN/save/10" && !hasMetadata)
            throw std::runtime_error("Unsupported saved session");
        Archive out;
        bool hasRoster = format == "IsaacLAN/save/10";
        if (hasMetadata) {
            out.mode = static_cast<SyncMode>(r.u8());
            const auto rosterFlag = r.u8();
            if ((out.mode != SyncMode::state && out.mode != SyncMode::lockstep) || rosterFlag > 1)
                throw std::runtime_error("Invalid saved session metadata");
            hasRoster = rosterFlag != 0;
        }
        out.fingerprint = r.string();
        out.settings.seed = r.string();
        out.settings.difficulty = r.u8();
        out.settings.rules.id = r.u16();
        out.settings.rules.version = r.u16();
        out.settings.rules.character = r.u16();
        out.settings.rules.difficulty = r.u8();
        const auto transient = r.u8();
        out.settings.rules.transient = transient != 0;
        const bool personalAwards = format == "IsaacLAN/save/9" || hasRoster || hasMetadata;
        const bool expanded = format == "IsaacLAN/save/8" || personalAwards;
        if (format == "IsaacLAN/save/6" || format == "IsaacLAN/save/7" || expanded)
            out.settings.rules.options = roomOptions::normalize(r.u64());
        else if (format != "IsaacLAN/save/3")
            out.settings.rules.options = roomOptions::migrateLegacy(r.u32());
        if (format == "IsaacLAN/save/7" || expanded)
            out.settings.rules.contract = r.u64();
        if (transient > 1 || !out.settings.rules.valid() ||
            !roomOptions::valid(out.settings.rules.options))
            throw std::runtime_error("Invalid saved run rules");
        const unsigned minimumPlayers = format == currentFormat ? 1 : 2;
        const unsigned characterCount = expanded ? r.u8() : legacyCharacters;
        if (expanded &&
            (characterCount < (personalAwards ? minimumPlayers : legacyCharacters + 1) ||
             characterCount > maxPlayers))
            throw std::runtime_error("Invalid saved player count");
        for (unsigned i = 0; i < std::max(legacyCharacters, characterCount); ++i)
            out.settings.characters[i] = r.u16();
        out.settings.progress =
            r.progress(format != "IsaacLAN/save/3" && format != "IsaacLAN/save/4");
        // Legacy team awards have no owner. Their native progress is the saved
        // baseline; replaying those receipts would award another seat on resume.
        if (!personalAwards && out.settings.progress) {
            if (std::ranges::any_of(out.settings.progress->earned.achievements,
                                    [](auto flag) { return flag > 1; }))
                throw std::runtime_error("Invalid legacy earned achievement flag");
            out.settings.progress->earned = {};
        }
        const auto players = r.u8();
        if (players < minimumPlayers || players > characterCount ||
            (expanded && players != characterCount) || out.settings.seed.size() != 8 ||
            out.settings.difficulty > 3)
            throw std::runtime_error("Invalid saved session settings");
        for (unsigned i = 0; i < players; ++i) {
            rooms::SavedLocation p{static_cast<int>(r.u32()), static_cast<int>(r.u32()),
                                   std::bit_cast<float>(r.u32()), std::bit_cast<float>(r.u32())};
            if (p.dimension < 0 || p.dimension > 2 || p.index < -20 || p.index >= 169 ||
                !std::isfinite(p.x) || !std::isfinite(p.y) || std::abs(p.x) > 10000 ||
                std::abs(p.y) > 10000)
                throw std::runtime_error("Invalid saved player location");
            out.locations.push_back(p);
        }
        if (hasRoster) {
            auto& owners = out.roster.emplace();
            owners.source = static_cast<IdentitySource>(r.u8());
            if (format == currentFormat)
                owners.bots = r.u8();
            if (owners.bots >= players)
                throw std::runtime_error("Invalid saved bot count");
            for (unsigned i = 0; i < players - owners.bots; ++i)
                owners.players.push_back(r.string());
            if (!owners.valid(players))
                throw std::runtime_error("Invalid saved player identities");
        }
        out.game = r.blob();
        r.finish();
        return out;
    }
};
} // namespace isaac::lan
