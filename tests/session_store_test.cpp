#include "runtime/session_store.h"
#include "runtime/session_state.h"
#include <chrono>
#include <fstream>
#include <iostream>
#include <stdexcept>

namespace {
void require(bool value, const char* message) {
    if (!value)
        throw std::runtime_error(message);
}
} // namespace
int main() {
    const auto root = std::filesystem::temp_directory_path() /
                      ("isaac-session-store-" +
                       std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    const auto path = root / "slot/session.bin";
    try {
        isaac::runtime::LanRejoin retry;
        const auto now = isaac::runtime::LanRejoin::Clock::now();
        retry.retry(now, true);
        require(!retry.due, "Unscheduled retry outside automatic recovery");
        retry.begin(now, true);
        retry.retry(now, true);
        require(retry.due == now + std::chrono::milliseconds(250), "Duplicate rejoin scheduled");
        retry.due.reset();
        retry.retry(now, false);
        require(!retry.due, "Game restore failure retried automatically");
        for (auto seconds : {1, 3}) {
            retry.retry(now, true);
            require(retry.due == now + std::chrono::seconds(seconds), "Wrong retry backoff");
            retry.due.reset();
        }
        retry.retry(now, true);
        require(!retry.due, "LAN retry limit ignored");
        retry.begin(now, false);
        require(retry.due == now, "Manual request was delayed");
        retry.due.reset();
        retry.retry(now, true);
        require(!retry.due, "Manual retry restarted the automatic loop");
        retry.onExit(now, true, false);
        retry.due.reset();
        retry.onExit(now, false, true);
        require(retry.due == now + std::chrono::seconds(1), "Loading lost the retry budget");
        retry.due.reset();
        retry.onExit(now, false, true);
        require(retry.due == now + std::chrono::seconds(3), "Loading restarted the budget");
        retry.due.reset();
        retry.onExit(now, false, true);
        require(!retry.due, "Repeated loading loss caused a reconnect loop");
        retry.onExit(now, true, false);
        retry.onExit(now, false, false);
        retry.retry(now, true);
        require(!retry.due, "Leaving allowed a later reconnect");
        isaac::runtime::SessionView view;
        view.repairing = true;
        view.committedSinceRender = true;
        view.simulatedPeers = 1;
        require(view.recipients(3, 3) == 1, "Stand-in frame sent to a newly ready guest");
        view.simulatedPeers = 3;
        require(view.recipients(3, 3) == 3 && view.recipients(3, 1) == 1 &&
                    view.recipients(1, 3) == 1,
                "Roster change ignored during half frame");
        view.stop();
        require(!view.committedSinceRender, "First render inherited an old view commit");
        require(!view.repairing, "Room recovery leaked through stop");
        require(!view.recipients(3, 3), "Old input stream leaked through stop");
        isaac::runtime::SessionStore store(path);
        require(!store.read(), "Missing save was accepted");
        isaac::lan::Archive archive;
        archive.fingerprint = "test";
        archive.settings.seed = "YV039KQF";
        archive.settings.characters = {0, 1, 0, 0};
        archive.locations = {{0, 84, 10.f, 20.f}, {0, 85, 20.f, 30.f}};
        archive.game = {1, 2, 3};
        const auto checkpoint = archive.encode();
        store.write(archive);
        require(!store.read()->roster && store.read()->encode() == checkpoint,
                "Checkpoint changed on disk");
        archive.roster = isaac::lan::PlayerRoster{isaac::lan::IdentitySource::localFile,
                                                  {std::string(32, 'a'), std::string(32, 'b')}};
        store.write(archive);
        require(store.read()->roster == archive.roster && store.read()->encode() == checkpoint,
                "The host must retain identities without sending them in checkpoints");
        // Frozen output of the save/10 writer for the same two players and native bytes.
        // Continuing the run must not modify this file until the host saves again.
        const std::vector<std::uint8_t> oldSave = {
            10, 0,   16,  73,  115, 97,  97, 99, 76,  65, 78, 47, 115, 97,  118, 101, 47, 49, 48,
            0,  4,   116, 101, 115, 116, 0,  8,  89,  86, 48, 51, 57,  75,  81,  70,  0,  0,  0,
            0,  0,   255, 255, 255, 0,   0,  0,  0,   0,  0,  0,  0,   0,   0,   0,   0,  0,  0,
            0,  0,   0,   2,   0,   0,   0,  1,  0,   0,  0,  0,  0,   2,   0,   0,   0,  0,  0,
            0,  0,   84,  65,  32,  0,   0,  65, 160, 0,  0,  0,  0,   0,   0,   0,   0,  0,  85,
            65, 160, 0,   0,   65,  240, 0,  0,  1,   0,  32, 97, 97,  97,  97,  97,  97, 97, 97,
            97, 97,  97,  97,  97,  97,  97, 97, 97,  97, 97, 97, 97,  97,  97,  97,  97, 97, 97,
            97, 97,  97,  97,  97,  0,   32, 98, 98,  98, 98, 98, 98,  98,  98,  98,  98, 98, 98,
            98, 98,  98,  98,  98,  98,  98, 98, 98,  98, 98, 98, 98,  98,  98,  98,  98, 98, 98,
            98, 0,   0,   0,   3,   1,   2,  3,  179, 15, 82, 83, 132, 179, 243, 139,
        };
        store.writeBytes(oldSave);
        const auto previousPath = path.parent_path() / "session.previous.bin";
        isaac::runtime::SessionStore backup(previousPath);
        store.backupPrevious();
        std::ifstream legacy(previousPath, std::ios::binary);
        require(std::vector<std::uint8_t>(std::istreambuf_iterator<char>(legacy), {}) == oldSave,
                "Backup rewrote legacy format");
        legacy.close();
        const auto saved = store.read();
        require(saved && saved->mode == isaac::SyncMode::state && saved->roster == archive.roster &&
                    saved->encode() == checkpoint,
                "Unmarked saves must continue in state sync with the original party");
        const auto upgraded = isaac::lan::Archive::decode(saved->encodeCheckpoint("updated-build"));
        std::ifstream original(path, std::ios::binary);
        const std::vector<std::uint8_t> unchanged(std::istreambuf_iterator<char>(original), {});
        original.close();
        require(unchanged == oldSave && upgraded.fingerprint == "updated-build" &&
                    upgraded.game == saved->game && !upgraded.roster &&
                    store.read()->encodeForStorage() == archive.encodeForStorage(),
                "Continuing after an update must only retag the outgoing checkpoint");
        // save/11 prepends the mode and roster flag to the save/10 body.
        using isaac::lan::Message;
        using isaac::lan::Writer;
        Writer header(Message::snapshot);
        header.string("IsaacLAN/save/10");
        Writer legacyLockstep(Message::snapshot);
        legacyLockstep.string("IsaacLAN/save/11");
        legacyLockstep.u8(static_cast<std::uint8_t>(isaac::SyncMode::lockstep));
        legacyLockstep.u8(1);
        legacyLockstep.bytes.insert(legacyLockstep.bytes.end(),
                                    oldSave.begin() + header.bytes.size(),
                                    oldSave.end() - sizeof(std::uint64_t));
        legacyLockstep.u64(isaac::lan::snapshotHash(legacyLockstep.bytes));
        const auto prior = isaac::lan::Archive::decode(legacyLockstep.bytes);
        require(prior.mode == isaac::SyncMode::lockstep && prior.roster == archive.roster &&
                    prior.game == archive.game,
                "Bot metadata changed existing lockstep saves");
        auto invalid = archive;
        invalid.roster->players[1] = invalid.roster->players[0];
        bool rejected = false;
        try {
            store.write(invalid);
        } catch (const std::exception&) {
            rejected = true;
        }
        require(rejected && store.read()->roster == archive.roster, "Invalid roster replaced save");
        auto bytes = archive.encodeForStorage();
        auto& guestId = archive.roster->players[1];
        auto at = std::search(bytes.begin(), bytes.end(), guestId.begin(), guestId.end());
        require(at != bytes.end(), "Disk archive has no guest ID");
        *at = 'z';
        isaac::lan::Writer checksum(isaac::lan::Message::snapshot);
        checksum.u64(isaac::lan::snapshotHash(std::span(bytes).first(bytes.size() - 8)));
        std::copy(checksum.bytes.end() - 8, checksum.bytes.end(), bytes.end() - 8);
        rejected = false;
        try {
            isaac::lan::Archive::decode(bytes);
        } catch (const std::exception&) {
            rejected = true;
        }
        require(rejected, "Disk reader accepted a malformed player identity");
        archive.game = {4, 5};
        store.write(archive);
        require(store.read()->game == archive.game, "Existing archive was not replaced");
        const auto floor = path.parent_path() / "session.floor.bin";
        archive.mode = isaac::SyncMode::lockstep;
        archive.game = {6, 7};
        store.writeFloor(archive.encodeForStorage());
        require(store.read()->game == archive.game && store.read()->roster == archive.roster &&
                    std::filesystem::exists(path),
                "Floor checkpoint did not take precedence over the manual save");
        std::filesystem::create_directory(previousPath.string() + ".tmp");
        bool blockedBackup = false;
        try {
            store.backupPrevious();
        } catch (const std::exception&) {
            blockedBackup = true;
        }
        require(blockedBackup && backup.read()->mode == isaac::SyncMode::state &&
                    store.read()->mode == isaac::SyncMode::lockstep,
                "Failed backup damaged current or previous run");
        std::filesystem::remove(previousPath.string() + ".tmp");
        store.backupPrevious();
        require(backup.read()->mode == archive.mode && backup.read()->game == archive.game,
                "Backup ignored newest floor snapshot");
        const auto resumed = isaac::lan::Archive::decode(store.read()->encodeCheckpoint("rejoin"));
        require(store.read()->mode == isaac::SyncMode::lockstep &&
                    resumed.mode == store.read()->mode && !resumed.roster &&
                    resumed.game == archive.game,
                "Rejoin dropped the new floor's mode or disclosed seat identities");
        std::filesystem::create_directory(floor.string() + ".tmp");
        auto next = archive;
        next.game = {8};
        bool floorFailed = false;
        try {
            store.backupPrevious();
            require(backup.read()->game == archive.game, "Corruption replaced previous backup");
            store.writeFloor(next.encode());
        } catch (const std::exception&) {
            floorFailed = true;
        }
        require(floorFailed && store.read()->game == archive.game,
                "Failed floor write lost the last floor");
        std::filesystem::remove(floor.string() + ".tmp");
        std::ofstream(floor, std::ios::binary | std::ios::trunc) << "broken floor";
        require(store.read()->mode == isaac::SyncMode::state &&
                    store.read()->game == std::vector<std::uint8_t>({4, 5}),
                "Damaged floor shadowed the manual save");
        store.writeFloor(archive.encode());
        store.write(next);
        require(store.read()->mode == isaac::SyncMode::lockstep &&
                    store.read()->game == next.game && !std::filesystem::exists(floor),
                "Manual save did not supersede the floor checkpoint");
        // Interrupt the second rename of an explicit save. Continue should
        // already see its new contents and a later retry should finish it.
        std::filesystem::remove(path);
        std::filesystem::create_directory(path);
        bool promotionFailed = false;
        try {
            store.write(archive);
        } catch (const std::exception&) {
            promotionFailed = true;
        }
        require(promotionFailed && store.read()->game == archive.game,
                "Interrupted manual promotion lost its new snapshot");
        std::filesystem::remove(path);
        store.write(archive);
        require(!std::filesystem::exists(floor) && store.read()->game == archive.game,
                "Retry did not finish the manual save");
        const auto previous = store.read()->encode();
        // A blocked staging path cannot destroy the committed save.
        std::filesystem::create_directory(path.string() + ".tmp");
        bool failed = false;
        try {
            store.write(archive);
        } catch (const std::exception&) {
            failed = true;
        }
        require(failed && store.read()->encode() == previous,
                "Failed write damaged committed save");
        std::ofstream(path, std::ios::binary | std::ios::trunc) << "truncated";
        failed = false;
        try {
            failed = !store.read();
        } catch (const std::exception&) {
            failed = true;
        }
        require(failed, "Corrupt archive was accepted");
        store.writeFloor(next.encode());
        store.discard();
        store.backupPrevious();
        require(backup.read()->game == archive.game, "Ending removed previous run");
        require(!store.read() && !std::filesystem::exists(floor),
                "Ending retained a continuable floor");
        std::filesystem::remove_all(root);
        std::cout << "PASS session store replacement, corruption and failed-write protection\n";
        return 0;
    } catch (const std::exception& error) {
        std::filesystem::remove_all(root);
        std::cerr << error.what() << '\n';
        return 1;
    }
}
