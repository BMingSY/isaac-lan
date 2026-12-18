#include "net/compatibility.h"
#include "net/mod_mismatch.h"
#include "test_support.h"
using namespace isaac::lan;
namespace {
void contract() {
    const BuildIdentity local{"0.6.0", "dll-fingerprint"};
    require(readCompatibility(compatibilityPacket(local)) == local,
            "Build identity changed on wire");
    // Frozen preflight framing, independent of the current gameplay protocol.
    const std::vector<std::uint8_t> fixture{5,   0,   1,   0, 45, 0,   5,   '0', '.',
                                            '5', '.', '1', 0, 3,  'a', 'b', 'c'};
    require(readCompatibility(fixture) == BuildIdentity{"0.5.1", "abc", 45},
            "Preflight can no longer read a different gameplay protocol");
    require(compatibilityPacket({"0.5.1", "abc", 45}) == fixture,
            "Preflight wire contract changed");
    require(!checkCompatibility(local, local), "Identical builds rejected");
    for (const auto& version : {"0.6.1", "0.6.0-rc.1", "0.6.0+test", "0.6.00"}) {
        const auto failure = checkCompatibility(local, {version, local.fingerprint});
        require(failure && failure->issue == CompatibilityIssue::version &&
                    failure->localVersion == local.version && failure->remoteVersion == version,
                "Different complete version was admitted or lost its version details");
        require(failure->message().find(version) != std::string::npos &&
                    failure->message().find(local.version) != std::string::npos,
                "Failure log lost version details");
    }
    require(checkCompatibility(local, {local.version, "different-dll"})->issue ==
                CompatibilityIssue::fingerprint,
            "Same version bypassed DLL fingerprint check");
    require(
        checkCompatibility(local, {local.version, local.fingerprint, protocolVersion + 1})->issue ==
            CompatibilityIssue::protocol,
        "Same build bypassed protocol check");
}
void runtimes() {
    using isaac::lua::Version;
    require(runtimeFingerprint({}, Version::v54).empty(), "Runtime label accepted an empty build");
    const std::string hash(64, 'a');
    const BuildIdentity original{"0.11.1", runtimeFingerprint(hash, Version::v53)};
    const BuildIdentity alternate{"0.11.1", runtimeFingerprint(hash, Version::v54)};
    require(original.fingerprint == hash, "Original runtime changed the saved build identity");
    require(original.fingerprint != alternate.fingerprint,
            "Cross-runtime archive identity collided");
    for (const auto& build : {original, alternate})
        require(!checkCompatibility(build, readCompatibility(compatibilityPacket(build))),
                "Peers sharing a Lua runtime could not join");
    for (const auto& peers : {std::pair{original, alternate}, std::pair{alternate, original}}) {
        const auto failure =
            checkCompatibility(peers.first, readCompatibility(compatibilityPacket(peers.second)));
        require(failure && failure->issue == CompatibilityIssue::luaRuntime &&
                    failure->localVersion == (peers.first == original ? "5.3" : "5.4") &&
                    failure->remoteVersion == (peers.second == original ? "5.3" : "5.4"),
                "Mixed Lua runtimes were admitted or misreported");
    }
    require(checkCompatibility(alternate,
                               {alternate.version, runtimeFingerprint("other", Version::v54)})
                    ->issue == CompatibilityIssue::fingerprint,
            "Equal Lua versions bypassed the build comparison");
}
void modDiagnostics() {
    using Kind = isaac::ModDifference::Kind;
    const auto hash = [](char c) { return std::string(64, c); };
    isaac::ModManifest host{hash('a'),
                            hash('b'),
                            {
                                {hash('1'), "10", "old name"},
                                {hash('2'), "", "local"},
                                {hash('3'), "30", "same title"},
                                {hash('4'), "", "identical copy"},
                                {hash('4'), "", "identical copy"},
                            }};
    isaac::ModManifest guest{hash('c'),
                             hash('d'),
                             {
                                 {hash('5'), "10", "new name"},
                                 {hash('6'), "", "local"},
                                 {hash('7'), "70", "same title"},
                                 {hash('4'), "", "renamed folder"},
                             }};
    const auto delta = compareMods(host, guest);
    using Names = std::vector<std::string>;
    require(
        delta.kind == Kind::files && delta.missing == Names{"identical copy", "same title (#30)"} &&
            delta.extra == Names{"same title (#70)"} && delta.changed == Names{"local", "new name"},
        "Duplicate, renamed or distinct Workshop packages misclassified");
    require(compareMods(host, {}).kind == Kind::unchecked, "Unknown files presented as order");
    guest = host;
    guest.registrations = hash('a');
    require(compareMods(host, guest).kind == Kind::registration,
            "Different script registrations presented as order");
    guest.registrations = host.registrations;
    require(compareMods(host, guest).kind == Kind::order, "Order-only rejection not identified");
    guest.registrations.clear();
    require(compareMods(host, guest).kind == Kind::unchecked,
            "Missing registration digest ignored");
    host.packages.resize(100, {hash('8'), std::string(20, '3'), std::string(160, 'X')});
    guest.files = hash('e');
    std::vector<std::vector<std::uint8_t>> packets;
    ModMismatch::send(host, [&](const auto& w) {
        require(validMessageSize(w.bytes), "Oversize rejection");
        packets.push_back(w.bytes);
    });
    require(packets.size() > 1, "Did not exercise multiple reliable messages");
    const auto consume = [&](ModMismatch& reader, const auto& bytes) {
        Reader r(bytes);
        require(r.u8() == static_cast<unsigned>(Message::modMismatch), "Wrong rejection type");
        return reader.read(r, guest);
    };
    ModMismatch reader;
    for (const auto& bytes : packets) {
        const auto result = consume(reader, bytes);
        if (&bytes == &packets.back())
            require(result && result->missing.size() == 95, "Incomplete large Mod list");
        else
            require(!result, "Partial Mod report exposed");
    }
    ModMismatch late;
    rejects([&] { consume(late, packets.back()); }, "Out-of-order packet accepted");
    ModMismatch repeated;
    consume(repeated, packets.front());
    rejects([&] { consume(repeated, packets.front()); }, "Duplicate packet accepted");
    for (const auto invalid : {'\0', '\n', static_cast<char>(0xff)}) {
        ModMismatch bad;
        auto bytes = packets.front();
        bytes.back() = invalid;
        rejects([&] { consume(bad, bytes); }, "Invalid remote label accepted");
    }
    ModMismatch shortPacket;
    packets.front().pop_back();
    rejects([&] { consume(shortPacket, packets.front()); }, "Truncated list accepted");
}
void malformed() {
    const auto packet = compatibilityPacket({"0.6.0", "dll-fingerprint"});
    for (std::size_t size = 0; size < packet.size(); ++size)
        rejects([&] { readCompatibility(std::span(packet).first(size)); },
                "Truncated preflight accepted");
    auto changed = packet;
    changed.push_back(0);
    rejects([&] { readCompatibility(changed); }, "Trailing preflight data accepted");
    changed[0] = static_cast<unsigned>(datagram::Envelope::message);
    rejects([&] { readCompatibility(changed); }, "Legacy gameplay envelope accepted as preflight");
    changed = packet;
    changed[2] = compatibilityRevision + 1;
    rejects([&] { readCompatibility(changed); }, "Unknown preflight revision accepted");
    changed.assign(maxCompatibilitySize + 1, 0);
    rejects([&] { readCompatibility(changed); }, "Oversized preflight accepted");
    for (const auto& version :
         {std::string{}, std::string(maxVersionLength + 1, '1'), std::string("0.6.0\nforged log"),
          std::string("0.6.0\0suffix", 12)}) {
        rejects([&] { compatibilityPacket({version, "dll"}); }, "Invalid local version accepted");
        Writer raw(static_cast<Message>(datagram::Envelope::compatibility));
        raw.u16(compatibilityRevision);
        raw.u16(protocolVersion);
        raw.string(version);
        raw.string("dll");
        rejects([&] { readCompatibility(raw.bytes); }, "Invalid remote version accepted");
    }
    for (const auto& fingerprint :
         {std::string{}, std::string(maxFingerprintLength + 1, 'f'), std::string("fingerprint\n")})
        rejects([&] { compatibilityPacket({"0.6.0", fingerprint}); },
                "Invalid fingerprint accepted");
}
} // namespace
int main(int argc, char** argv) {
    return runTests(argc, argv,
                    {{"contract", contract},
                     {"runtimes", runtimes},
                     {"malformed", malformed},
                     {"mod-diagnostics", modDiagnostics}});
}
