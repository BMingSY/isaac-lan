"""Regression tests for packaging and the game-independent test harness."""

import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch as mock_patch
import pytest
from zipfile import ZIP_DEFLATED, ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))

from testing.gameplay import CASES, CHECKPOINTS, build as build_suite
from build_package import build
from game_profiles import build_profile, loader_versions, source_profile
from build_release import release
from check_release import FILES, LEGACY_FILES, check
from extension_package import prepare_update
from game_logs import freeze_crash_dumps, freeze_probe_logs, probe_path, probe_text
from check_performance import summarize
from testing.engine import finalize_result
from progress_fixture import LAYOUTS, MAGIC, PROFILE, checksum, patch, prepare
from testing.special_routes import lanbot_behavior_passed, lanbot_greed_result, lanbot_run_result

ROOT = Path(__file__).resolve().parents[1]
BINARIES = ("winmm.dll", "isaac_lan_probe.dll", "isaac_lan_check.exe")


def test_response_suite_selects_only_requested_cases(tmp_path):
    output = tmp_path / "response.lua"
    phases = build_suite(output, ["input-response", "local-movement", "weapon-charge"])
    assert [phase["name"] for phase in phases] == [
        "input-response",
        "local-movement",
        "weapon-charge",
    ]
    with pytest.raises(ValueError):
        build_suite(output, ["motion", "motion"])
    with pytest.raises(ValueError):
        build_suite(output, ["unknown"])


def test_lanbot_behavior_requires_all_successes():
    names = [
        "exit-pickup",
        "arrival",
        "buttons",
        "cleared-spikes",
        "timed-spikes",
        "crossing-projectiles",
        "door-transfer",
        "poop-obstacle",
        "brown-fire-obstacle",
        "red-fire-obstacle",
        "follow-party",
        "moving-target",
        "brimstone",
        "tech-x",
        "knife",
        "boss",
        "guest-stoney",
        "guest-stonehead",
        "follow-shop",
    ]
    checks = ["LANBOT_CASE " + name + " passed=true detail" for name in names]
    assert lanbot_behavior_passed(checks)
    assert not lanbot_behavior_passed(checks[:-1])
    assert not lanbot_behavior_passed(checks[:-1] + [checks[0]])
    assert not lanbot_behavior_passed(
        [line.replace("passed=true", "passed=false") for line in checks]
    )
    assert not lanbot_behavior_passed(checks + [checks[0]])


@pytest.mark.parametrize("outcome", ["win", "death", "stalled", "timeout", "bot_error"])
def test_lanbot_greed_distinguishes_valid_attempt_from_victory(outcome):
    line = (
        f"LAN_NETWORK LANBOT_GREED RESULT outcome={outcome} cleared={str(outcome == 'win').lower()} "
        "stage=7 wave=0 wall_s=123.5 simulation_s=120.0 shots0=500 shots1=450 hits0=3 hits1=5 native_ending=true"
    )
    result = lanbot_greed_result([line, "LAN_NETWORK LANBOT_GREED PASS challenge observed"])
    assert result["cleared"] == (outcome == "win")
    assert result["outcome"] == outcome and result["shots1"] == 450
    assert result["wall_s"] == 123.5 and result["native_ending"]
    with pytest.raises(ValueError):
        lanbot_greed_result([line, line])
    with pytest.raises(ValueError):
        lanbot_greed_result([])
    if outcome == "win":
        for invalid in (
            line.replace("stage=7", "stage=1"),
            line.replace("native_ending=true", "native_ending=false"),
            line.replace("cleared=true", "cleared=false"),
        ):
            with pytest.raises(ValueError):
                lanbot_greed_result([invalid])


def test_lanbot_run_requires_a_single_authoritative_result_and_input_evidence():
    result = (
        "LAN_NETWORK LANBOT_RUN RESULT outcome=win cleared=true stage=11 rooms=80 "
        "cleared_rooms=63 shots0=1010 shots1=995 hits0=7 hits1=3 simulation_s=943.5 native_ending=true"
    )
    host = "LAN_NETWORK LANBOT_RUN PASS attempt observed move_inputs=715 shoot_inputs=830"
    client = "LAN_NETWORK LANBOT_RUN PASS attempt observed move_inputs=504 shoot_inputs=713"
    run = lanbot_run_result([result, host], [client])
    assert run["cleared"] and run["native_ending"] and run["simulation_s"] == 943.5
    assert run["cleared_rooms"] == 63 and run["rooms"] == 80
    metrics = " max_stall_s=21.8 split_s=12.4 deaths=1 coin_drops=3"
    measured = lanbot_run_result([result + metrics, host], [client])
    assert measured["max_stall_s"] == 21.8 and measured["coin_drops"] == 3
    for invalid in (
        " deaths=0",
        metrics.replace("12.4", "999"),
        metrics.replace("21.8", "nan"),
        metrics.replace("deaths=1", "deaths=-1"),
    ):
        with pytest.raises(ValueError):
            lanbot_run_result([result + invalid, host], [client])
    assert run["host"]["move_inputs"] == 715 and run["client"]["shoot_inputs"] == 713
    for incomplete in (
        ([host], [client]),
        ([result, host, result], [client]),
        ([result], [client]),
        ([result, host], []),
        ([result, host], [client, client]),
        ([result, host], [result, client]),
        ([result, host], [client.replace("shoot_inputs=713", "shoot_inputs=0")]),
    ):
        with pytest.raises(ValueError):
            lanbot_run_result(*incomplete)
    for invalid in (
        result.replace("native_ending=true", "native_ending=false"),
        result.replace("outcome=win", "outcome=death"),
        result.replace("cleared_rooms=63", "cleared_rooms=81"),
        result.replace("hits0=7", "hits0=-1"),
        result.replace("simulation_s=943.5", "simulation_s=nan"),
        result + " outcome=death",
    ):
        with pytest.raises(ValueError):
            lanbot_run_result([invalid, host], [client])


class ProgressFixtureTests(unittest.TestCase):
    def baseline(self):
        source = (
            MAGIC
            + struct.pack("<4I", 0x10203040, 1, 642, 642)
            + bytes(i % 2 for i in range(642))
            + struct.pack("<3I", 2, 523 * 4, 523)
            + struct.pack("<523I", *range(523))
            + b"opaque native sections" * 30
            + struct.pack("<I", 17)
        )
        return source + struct.pack("<I", checksum(source[16:]))

    def test_checksum_matches_native_table_vector(self):
        self.assertEqual(checksum(b""), 0xFEDCBA76)
        self.assertEqual(checksum(bytes(range(256))), 0xE3797CD9)

    def test_original_save_preserves_opaque_tail_and_uses_its_own_marker(self):
        layout = LAYOUTS["repentance"]
        data = layout.magic + struct.pack("<4I", 4, 1, 638, 638) + bytes(638)
        data += struct.pack("<3I", 2, 1984, 496) + bytes(1984) + bytes(range(200))
        source = data + struct.pack("<I", checksum(data[16:]))
        for host in (True, False):
            result = patch(source, backend="repentance", host=host, endings=True, completion=True)
            self.assertEqual(result[32 + 637], int(host))
            counters = 32 + layout.achievements + 12
            self.assertEqual(
                struct.unpack_from("<I", result, counters + 173 * 4)[0], 0 if host else 1
            )
            self.assertEqual(
                struct.unpack_from("<I", result, counters + 27 * 4)[0], 1 if host else 2
            )
            self.assertEqual(
                struct.unpack_from("<I", result, 32 + 638 + 12 + 495 * 4)[0], 98765 if host else 321
            )
            self.assertEqual(source[-204:-4], result[-204:-4])
            self.assertEqual(len(source), len(result))
        with self.assertRaisesRegex(ValueError, "selected game build"):
            patch(source, backend="repentance_plus", host=True)
        with self.assertRaisesRegex(ValueError, "selected game build"):
            patch(self.baseline(), backend="repentance", host=True)

    def test_completion_fixture_keeps_distinct_personal_and_online_marks(self):
        source = self.baseline()
        for host in (True, False):
            value = patch(source, host=host, completion=True)
            expected = (1 if host else 2) | (8 if host else 4)
            self.assertEqual(struct.unpack_from("<I", value, 686 + 27 * 4)[0], expected)
            self.assertEqual(value[32:672], source[32:672])
            self.assertEqual(
                struct.unpack_from("<I", value, len(value) - 4)[0], checksum(value[16:-4])
            )

    def test_host_unlocks_are_ready_before_native_menu_initialization(self):
        source = self.baseline()
        result = patch(source, host=True, endings=True, alt_path=True, hush=True)
        expected = bytearray([1] * 642)
        expected[412] = 0
        self.assertEqual(result[32:674], expected)
        self.assertEqual(struct.unpack_from("<I", result, 686 + 522 * 4)[0], 98765)
        self.assertEqual(struct.unpack_from("<I", result, 686 + 158 * 4)[0], 3)
        self.assertEqual(result[:32], source[:32])
        self.assertEqual(result[2778:-4], source[2778:-4])
        self.assertEqual(
            struct.unpack_from("<I", result, len(result) - 4)[0], checksum(result[16:-4])
        )

    def test_guest_history_and_ascent_pool_are_preserved(self):
        source = self.baseline()
        guest = patch(source, host=False, endings=True, alt_path=True, hush=True)
        flags = bytearray(source[32:674])
        for identifier in (640, 407, 412, 320):
            flags[identifier] = 0
        self.assertEqual(guest[32:674], flags)
        self.assertEqual(guest[2778:-4], source[2778:-4])
        ascent = patch(source, host=True, ascent=True)
        flags = bytearray(source[32:674])
        for identifier in (4, 57, 635, 640):
            flags[identifier] = 1
        self.assertEqual(ascent[32:674], flags)

    def test_character_fixture_changes_only_the_guests_required_unlock(self):
        source = self.baseline()
        ordinary = patch(source, host=False)
        for option, identifier in (("lazarus", 482), ("knife", 79)):
            with self.subTest(fixture=option):
                guest = patch(source, host=False, **{option: True})
                flags = bytearray(ordinary[32:674])
                flags[identifier] = 1
                self.assertEqual(guest[32:674], flags)
                self.assertEqual(guest[674:-4], ordinary[674:-4])
                self.assertEqual(guest[:32], ordinary[:32])
                self.assertEqual(
                    struct.unpack_from("<I", guest, len(guest) - 4)[0], checksum(guest[16:-4])
                )
                self.assertEqual(
                    patch(source, host=True, **{option: True}), patch(source, host=True)
                )

    def test_invalid_baselines_are_rejected_before_writing(self):
        source = self.baseline()
        corrupted = bytearray(source)
        corrupted[33] ^= 1
        with self.assertRaisesRegex(ValueError, "checksum"):
            patch(corrupted, host=True)
        for offset, value in ((20, 3), (24, 641), (674, 7), (32, 2)):
            with self.subTest(offset=offset):
                invalid = bytearray(source)
                struct.pack_into("<I", invalid, offset, value)
                struct.pack_into("<I", invalid, len(invalid) - 4, checksum(invalid[16:-4]))
                with self.assertRaises(ValueError):
                    patch(invalid, host=True)

    def test_only_marked_lab_file_is_prepared(self):
        with tempfile.TemporaryDirectory() as directory:
            lab = Path(directory)
            path = lab / PROFILE / "persistentgamedata1.dat"
            path.parent.mkdir(parents=True)
            source = self.baseline()
            path.write_bytes(source)
            with self.assertRaisesRegex(ValueError, "owned"):
                prepare(lab, host=True)
            self.assertEqual(path.read_bytes(), source)
            (lab / ".isaac-lan-lab").touch()
            (lab / "game-profile.json").write_text(json.dumps(source_profile()))
            prepare(lab, host=True, endings=True)
            self.assertEqual(path.read_bytes(), patch(source, host=True, endings=True))
            self.assertEqual(list(path.parent.glob(".lan-progress-*")), [])


class EngineExitTests(unittest.TestCase):
    def test_completed_scenario_with_heap_crash_fails_acceptance(self):
        result = {
            "pass": True,
            "process_exit": {
                "host": {"exit_code": -1073740940, "exit_hex": "C0000374"},
                "client": {"exit_code": 0, "exit_hex": "00000000"},
            },
        }
        finalize_result(result, ("host", "client"))
        self.assertTrue(result["scenario_pass"])
        self.assertFalse(result["clean_exit"])
        self.assertFalse(result["pass"])
        self.assertIn("host: process exited with C0000374", result["close_errors"])

    def test_normal_exit_and_missing_exit_evidence(self):
        for status in ({"exit_code": 0, "exit_hex": "00000000"}, None):
            with self.subTest(status=status):
                result = {"pass": True, "process_exit": {"host": status} if status else {}}
                finalize_result(result, ("host",))
                self.assertEqual(result["pass"], status is not None)
                self.assertEqual(result["clean_exit"], status is not None)

    def test_cleanup_errors_and_earlier_failures_remain_failures(self):
        for result in (
            {"pass": False, "error": "scenario failed"},
            {"pass": True, "close_errors": ["owned cleanup failed"]},
        ):
            with self.subTest(result=result):
                finalize_result(result, ())
                self.assertFalse(result["pass"])
                self.assertTrue(result["clean_exit"])


class GameLogTests(unittest.TestCase):
    def test_isolated_game_and_extension_dumps(self):
        with tempfile.TemporaryDirectory() as directory:
            lab = Path(directory)
            profile = lab / "profile/Documents/My Games/Binding of Isaac Repentance+"
            native = profile / "crash_dumps"
            native.mkdir(parents=True)
            game = "isaacv1.7.9b.J835-20261230-163802-42-91.dmp"
            (profile / game).write_bytes(b"game")
            (profile / game.replace("-42-", "-142-")).write_bytes(b"other")
            (profile / "isaacv1-20261230-42-184-91.dmp").write_bytes(b"other")
            (native / "native-42-1.dmp").write_bytes(b"native")
            (native / "native-43-1.dmp").write_bytes(b"other")
            frozen = lab / "frozen"
            freeze_crash_dumps(lab, frozen, 42)
            self.assertEqual(
                {p.name: p.read_bytes() for p in (frozen / "crash_dumps").iterdir()},
                {game: b"game", "native-42-1.dmp": b"native"},
            )

    def test_launch_run_merge_and_pid_isolation(self):
        with tempfile.TemporaryDirectory() as directory:
            lab = Path(directory)
            base = lab / "profile/Documents/My Games/Binding of Isaac Repentance+/isaac-lan/logs"
            launch = base / "20261011-120000-000-p42"
            game = launch / "001-YV039KQF-host"
            game.mkdir(parents=True)
            (launch / "startup.log").write_text(
                "[2026-10-11 12:00:00] startup\n[2026-10-11 12:02:00] shutdown\n"
            )
            (game / "runtime.log").write_text("[2026-10-11 12:01:00] game\n")
            (game / "performance.jsonl").write_text("{}\n")
            newer = base / "20261011-130000-000-p43"
            newer.mkdir()
            (newer / "startup.log").write_text("other peer")
            text = probe_text(lab, 42)
            self.assertLess(text.index("startup"), text.index("game"))
            self.assertLess(text.index("game"), text.index("shutdown"))
            self.assertNotIn("other peer", text)
            self.assertEqual(probe_text(lab, 44), "")
            destination = lab / "frozen"
            freeze_probe_logs(lab, destination, 42)
            self.assertEqual((destination / "probe.log").read_text(), text)
            self.assertEqual(
                (destination / "logs" / launch.name / game.name / "performance.jsonl").read_text(),
                "{}\n",
            )

    def test_profile_and_frozen_build_log_locations(self):
        with tempfile.TemporaryDirectory() as directory:
            lab = Path(directory)
            current = (
                lab / "profile/Documents/My Games/Binding of Isaac Repentance+/isaac-lan/probe.log"
            )
            self.assertEqual(probe_path(lab), current)
            current.parent.mkdir(parents=True)
            current.write_text("new")
            self.assertEqual(probe_path(lab), current)
            old = lab / "probe.log"
            old.write_text("baseline")
            os.utime(old, ns=(200, 200))
            os.utime(current, ns=(100, 100))
            self.assertEqual(probe_path(lab), old)
            os.utime(current, ns=(300, 300))
            self.assertEqual(probe_path(lab), current)


class PackagingTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.build = self.root / "build"
        self.build.mkdir()
        (self.build / "game-profile.json").write_text(json.dumps(source_profile()))
        for name in BINARIES:
            (self.build / name).write_bytes(b"fixture:" + name.encode())
        self.strip_tool = str(self.root / "toolchain with spaces" / "strip.exe")
        (self.build / "CMakeCache.txt").write_text(f"CMAKE_STRIP:FILEPATH={self.strip_tool}\n")
        self.vanilla = self.root / "vanilla"
        self.vanilla.mkdir()
        (self.vanilla / "game-profile.json").write_text(json.dumps(source_profile("repentance")))
        (self.vanilla / "CMakeCache.txt").write_text(f"CMAKE_STRIP:FILEPATH={self.strip_tool}\n")
        for name in BINARIES:
            (self.vanilla / name).write_bytes(b"fixture:repentance-" + name.encode())
        self.builds = [self.vanilla, self.build]
        self.write_loader_versions()
        self.tag = "v" + (ROOT / "VERSION").read_text().strip()

    def write_loader_versions(self):
        targets = loader_versions(build_profile(directory) for directory in self.builds)
        (self.build / "loader-versions.json").write_text(json.dumps(targets))

    def strip_binary(self, command, *, check):
        self.assertTrue(check)
        self.assertEqual(command[:3], [self.strip_tool, "--strip-all", "--preserve-dates"])
        destination = Path(command[3])
        self.assertNotEqual(destination.parent, self.build)
        destination.write_bytes(destination.read_bytes().removeprefix(b"fixture:"))

    def archive(self, directory="dist"):
        with mock_patch("build_package.subprocess.run", side_effect=self.strip_binary):
            result = release(self.builds, self.root / directory, self.tag)
        return Path(result["archive"])

    def rewrite_archive(self, archive, transform):
        with ZipFile(archive) as zipped:
            contents = {name: zipped.read(name) for name in zipped.namelist()}
        transform(contents)
        with ZipFile(archive, "w", compression=ZIP_DEFLATED) as zipped:
            for name, data in contents.items():
                zipped.writestr(name, data)
        self.checksum(archive)

    def checksum(self, archive):
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        archive.with_suffix(".zip.sha256").write_text(
            f"{digest}  {archive.name}\n", encoding="ascii"
        )

    def test_package_manifest_and_contents(self):
        output = self.root / "package"
        payload = build(self.build, output)
        self.assertEqual(payload["format"], 1)
        self.assertEqual(
            payload["game_build"],
            json.loads((self.build / "game-profile.json").read_text())["game_build"],
        )
        self.assertEqual(payload["extension_version"], self.tag[1:])
        self.assertEqual(json.loads((output / "payload.json").read_text()), payload)
        self.assertEqual(
            {p.relative_to(output).as_posix() for p in output.rglob("*") if p.is_file()},
            LEGACY_FILES,
        )
        for name in BINARIES:
            original = (self.build / name).read_bytes()
            self.assertEqual((output / name).read_bytes(), original)
            self.assertEqual(payload["files"][name], hashlib.sha256(original).hexdigest())
        for document in (ROOT / "README.md", ROOT / "docs/i18n/README.en.md", ROOT / "LICENSE"):
            self.assertEqual((output / document.name).read_bytes(), document.read_bytes())
        self.assertEqual((output / "FAQ.md").read_bytes(), (ROOT / "docs/faq.md").read_bytes())
        self.assertEqual(
            (output / "install.ps1").read_bytes(), (ROOT / "package/install.ps1").read_bytes()
        )
        for mode in ("Install", "Uninstall"):
            data = (output / f"{mode}.cmd").read_bytes()
            self.assertIn(b'"%~dp0install.ps1"', data)
            self.assertIn(f"-Mode {mode}\r\n".encode(), data)
            self.assertNotIn(b"\n", data.replace(b"\r\n", b""))

    def test_package_preserves_existing_output(self):
        output = self.root / "existing"
        output.mkdir()
        sentinel = output / "keep"
        sentinel.write_bytes(b"untouched")
        with self.assertRaises(FileExistsError):
            build(self.build, output)
        self.assertEqual(sentinel.read_bytes(), b"untouched")

    def test_package_requires_all_binaries(self):
        (self.build / BINARIES[-1]).unlink()
        with self.assertRaises(FileNotFoundError):
            build(self.build, self.root / "package")

    def test_release_archive_and_checksum(self):
        archive = self.archive()
        self.assertEqual(archive.name, f"Isaac-LAN-{self.tag}-windows-x86.zip")
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        self.assertEqual(
            archive.with_suffix(".zip.sha256").read_text(), f"{digest}  {archive.name}\n"
        )
        with ZipFile(archive) as zipped:
            self.assertIsNone(zipped.testzip())
            self.assertEqual(zipped.namelist(), sorted(zipped.namelist()))
            self.assertEqual(set(zipped.namelist()), {archive.stem + "/" + name for name in FILES})
            for document in (ROOT / "LICENSE", ROOT / "docs/i18n/README.en.md"):
                self.assertEqual(
                    zipped.read(archive.stem + "/" + document.name), document.read_bytes()
                )
            self.assertEqual(
                zipped.read(archive.stem + "/FAQ.md"), (ROOT / "docs/faq.md").read_bytes()
            )

    def test_faq_describes_every_script_in_the_installer(self):
        archive = self.archive()
        root = archive.stem + "/"
        with ZipFile(archive) as zipped:
            scripts = {
                name.removeprefix(root)
                for name in zipped.namelist()
                if name.endswith((".cmd", ".ps1", ".py"))
            }
            faq = zipped.read(root + "FAQ.md").decode("utf-8")
        for name in sorted(scripts):
            with self.subTest(script=name):
                self.assertTrue(name.isascii(), name)
                self.assertIn(f"`{name}`", faq)

    def test_one_release_selects_distinct_backend_payloads(self):
        archive = self.archive()
        self.assertEqual(list(archive.parent.glob("*.zip")), [archive])
        with ZipFile(archive) as zipped:
            root = archive.stem + "/"
            index = json.loads(zipped.read(root + "payload.json"))
            self.assertEqual(index["format"], 3)
            self.assertEqual(index["backends"], ["repentance_plus", "repentance"])
            self.assertEqual(
                index["files"]["winmm.dll"],
                hashlib.sha256(zipped.read(root + "winmm.dll")).hexdigest(),
            )
            for backend in index["backends"]:
                prefix = root + f"backends/{backend}/"
                manifest = json.loads(zipped.read(prefix + "payload.json"))
                self.assertEqual(manifest["backend"], backend)
                self.assertEqual(manifest["game_build"], source_profile(backend)["game_build"])
                self.assertEqual(
                    index["files"][f"isaac-lan/backends/{backend}/isaac_lan_probe.dll"],
                    hashlib.sha256(zipped.read(prefix + "isaac_lan_probe.dll")).hexdigest(),
                )
                for name in BINARIES:
                    source = (
                        self.build
                        if backend == "repentance_plus" or name == "winmm.dll"
                        else self.vanilla
                    )
                    self.assertEqual(
                        zipped.read((root if name == "winmm.dll" else prefix) + name),
                        (source / name).read_bytes().removeprefix(b"fixture:"),
                    )
            wrong = zipped.read(root + "backends/repentance/payload.json")
        self.rewrite_archive(
            archive,
            lambda files: files.update({root + "backends/repentance_plus/payload.json": wrong}),
        )
        with self.assertRaisesRegex(ValueError, "manifest"):
            check(archive, self.tag)

    def test_release_checks_optional_uninstall_hashes(self):
        archive = self.archive()
        path = archive.stem + "/payload.json"
        with ZipFile(archive) as zipped:
            index = json.loads(zipped.read(path))
        index["files"]["winmm.dll"] = "0" * 64
        self.rewrite_archive(
            archive, lambda files: files.update({path: json.dumps(index).encode()})
        )
        # These packaging fixtures use short byte strings in place of PE images.
        with mock_patch("check_release.check_payload", return_value={}):
            with self.assertRaisesRegex(ValueError, "Uninstall file hashes"):
                check(archive, self.tag)
            del index["files"]
            self.rewrite_archive(
                archive, lambda files: files.update({path: json.dumps(index).encode()})
            )
            check(archive, self.tag)

    def test_release_requires_each_backend_once(self):
        for builds in ([self.build], [self.vanilla, self.vanilla]):
            with self.subTest(builds=builds), self.assertRaises(ValueError):
                release(builds, self.root / "dist", self.tag)
            self.assertFalse(any((self.root / "dist").glob("*.zip*")))

    def test_bundle_refuses_a_loader_built_for_a_different_patch(self):
        for field, value in (("game_build", "1.7.9b.J999"), ("version_rva", 12345)):
            with self.subTest(field=field):
                registry = self.build / "loader-versions.json"
                targets = json.loads(registry.read_text())
                targets["repentance"][field] = value
                registry.write_text(json.dumps(targets))
                with self.assertRaisesRegex(ValueError, "Rebuild the shared loader"):
                    self.archive()
                self.assertFalse(any((self.root / "dist").glob("*.zip*")))
                self.write_loader_versions()

    def test_workshop_uses_both_release_dlls(self):
        archive = self.archive()
        content = self.root / "workshop"
        prepare_update(archive, content)
        root = content / "isaac-lan-update"
        with ZipFile(archive) as zipped:
            for backend in ("repentance_plus", "repentance"):
                build = source_profile(backend)["game_build"]
                directory = root / backend
                dll = zipped.read(archive.stem + f"/backends/{backend}/isaac_lan_probe.dll")
                self.assertEqual((directory / "isaac_lan_probe.dll").read_bytes(), dll)
                manifest = (directory / "manifest.txt").read_text().splitlines()
                self.assertIn("game_build=" + build, manifest)
                self.assertIn("sha256=" + hashlib.sha256(dll).hexdigest(), manifest)
                marker = (directory / "manifest-v2.txt").read_text().splitlines()
                self.assertEqual(
                    marker,
                    [
                        "IsaacLANUpdate/2",
                        *manifest[1:],
                        "backend=" + backend,
                        "version_rva=" + str(source_profile(backend)["version_rva"]),
                    ],
                )

    def test_workshop_legacy_paths_are_limited_to_the_loaders_that_use_them(self):
        for build_dir, marker in ((self.build, "1.9.7.19.J510"), (self.vanilla, "1.7.9b.J835")):
            snapshot = build_dir / "game-profile.json"
            profile = json.loads(snapshot.read_text())
            profile["game_build"] = marker
            snapshot.write_text(json.dumps(profile))
        self.write_loader_versions()
        archive = self.archive()
        root = self.root / "old" / "isaac-lan-update"
        prepare_update(archive, root.parent)
        for edition, legacy in (("repentance_plus", root), ("repentance", root / "1.7.9b.J835")):
            for name in ("manifest.txt", "isaac_lan_probe.dll"):
                self.assertEqual((root / edition / name).read_bytes(), (legacy / name).read_bytes())
            self.assertFalse((legacy / "manifest-v2.txt").exists())
        for build_dir, marker in ((self.build, "1.9.7.20.J999"), (self.vanilla, "1.7.9b.J998")):
            snapshot = build_dir / "game-profile.json"
            profile = json.loads(snapshot.read_text())
            profile["game_build"] = marker
            snapshot.write_text(json.dumps(profile))
        self.write_loader_versions()
        archive = self.archive("next-dist")
        root = self.root / "next" / "isaac-lan-update"
        prepare_update(archive, root.parent)
        self.assertEqual({path.name for path in root.iterdir()}, {"repentance", "repentance_plus"})

        self.assertIn(
            "game_build=1.9.7.20.J999", (root / "repentance_plus/manifest-v2.txt").read_text()
        )
        self.assertIn("game_build=1.7.9b.J998", (root / "repentance/manifest-v2.txt").read_text())

    def test_workshop_build_marker_requires_matching_release_profile(self):
        archive = self.archive()
        directory = archive.stem + "/backends/repentance_plus/"

        def change_marker(files):
            profile = json.loads(files[directory + "game-profile.json"])
            profile["version_rva"] = profile["minimum_image_size"]
            files[directory + "game-profile.json"] = json.dumps(profile).encode()

        self.rewrite_archive(archive, change_marker)
        with self.assertRaisesRegex(ValueError, "profile differs"):
            prepare_update(archive, self.root / "workshop")
        self.assertFalse((self.root / "workshop").exists())

        def rehash(files):
            payload = json.loads(files[directory + "payload.json"])
            payload["linux_files"]["game-profile.json"] = hashlib.sha256(
                files[directory + "game-profile.json"]
            ).hexdigest()
            files[directory + "payload.json"] = json.dumps(payload).encode()

        self.rewrite_archive(archive, rehash)
        with self.assertRaisesRegex(ValueError, "build marker"):
            prepare_update(archive, self.root / "workshop")
        self.assertFalse((self.root / "workshop").exists())

    def test_release_strips_copies_before_hashing_and_preserves_build(self):
        originals = {name: (self.build / name).read_bytes() for name in BINARIES}
        archive = self.archive()
        with ZipFile(archive) as zipped:
            prefix = archive.stem + "/backends/repentance_plus/"
            payload = json.loads(zipped.read(prefix + "payload.json"))
            for name, original in originals.items():
                final = zipped.read((archive.stem + "/" if name == "winmm.dll" else prefix) + name)
                self.assertEqual(final, original.removeprefix(b"fixture:"))
                self.assertEqual(payload["files"][name], hashlib.sha256(final).hexdigest())
                self.assertEqual((self.build / name).read_bytes(), original)

    def test_release_requires_configured_stripper(self):
        for cache in ("", "CMAKE_STRIP:FILEPATH=", "CMAKE_STRIP:FILEPATH=CMAKE_STRIP-NOTFOUND"):
            with self.subTest(cache=cache):
                (self.build / "CMakeCache.txt").write_text(cache)
                with self.assertRaisesRegex(ValueError, "CMAKE_STRIP"):
                    release(self.builds, self.root / "dist", self.tag)
                self.assertFalse(any((self.root / "dist").glob("*.zip*")))

    def test_release_propagates_strip_failure_without_publishing_archive(self):
        failure = subprocess.CalledProcessError(1, [self.strip_tool])
        with mock_patch("build_package.subprocess.run", side_effect=failure):
            with self.assertRaises(subprocess.CalledProcessError):
                release(self.builds, self.root / "dist", self.tag)
        self.assertFalse(any((self.root / "dist").glob("*.zip*")))
        for name in BINARIES:
            self.assertEqual((self.build / name).read_bytes(), b"fixture:" + name.encode())

    def test_release_tag_must_match_version(self):
        for tag in ("latest", "v999.0.0", self.tag + "-test", self.tag[1:]):
            with self.subTest(tag=tag), self.assertRaisesRegex(ValueError, "match VERSION"):
                release(self.builds, self.root / "dist", tag)
        self.assertFalse((self.root / "dist").exists())

    def test_release_preserves_existing_outputs(self):
        for suffix in ("", ".zip", ".zip.sha256"):
            with self.subTest(suffix=suffix):
                output = self.root / ("dist" + str(len(suffix)))
                output.mkdir()
                existing = output / (f"Isaac-LAN-{self.tag}-windows-x86" + suffix)
                existing.write_bytes(b"untouched")
                with self.assertRaises(FileExistsError):
                    release(self.builds, output, self.tag)
                self.assertEqual(existing.read_bytes(), b"untouched")

    def test_check_rejects_invalid_tag_and_filename(self):
        archive = self.archive()
        with self.assertRaisesRegex(ValueError, "version tag"):
            check(archive, "latest")
        with self.assertRaisesRegex(ValueError, "archive name"):
            check(archive, "v999.0.0")

    def test_check_rejects_changed_archive(self):
        archive = self.archive()
        archive.write_bytes(archive.read_bytes() + b"tampered")
        with self.assertRaisesRegex(ValueError, "checksum"):
            check(archive, self.tag)

    def test_check_rejects_missing_and_extra_files(self):
        archive = self.archive()
        self.rewrite_archive(archive, lambda files: files.pop(archive.stem + "/README.md"))
        with self.assertRaisesRegex(ValueError, "missing or unexpected"):
            check(archive, self.tag)
        self.rewrite_archive(archive, lambda files: files.update({"unexpected.txt": b"extra"}))
        with self.assertRaisesRegex(ValueError, "missing or unexpected"):
            check(archive, self.tag)

    def test_check_rejects_missing_faq(self):
        archive = self.archive()
        self.rewrite_archive(archive, lambda files: files.pop(archive.stem + "/FAQ.md"))
        with self.assertRaisesRegex(ValueError, "missing or unexpected"):
            check(archive, self.tag)

    def test_historical_zip_can_omit_only_the_whole_startup_diagnostic(self):
        archive = self.archive()
        root = archive.stem + "/"
        self.rewrite_archive(
            archive, lambda files: files.pop(root + "startup-diagnostics/IsaacLAN.pmc")
        )
        for legacy in (False, True):
            with (
                self.subTest(allow_legacy=legacy),
                self.assertRaisesRegex(ValueError, "missing or unexpected"),
            ):
                check(archive, self.tag, allow_legacy=legacy)

        def omit_diagnostic(files):
            del files[root + "Diagnose-Startup.cmd"], files[root + "Analyze-Startup-Trace.cmd"]
            for name in list(files):
                if name.startswith(root + "startup-diagnostics/"):
                    del files[name]

        self.rewrite_archive(archive, omit_diagnostic)
        with self.assertRaisesRegex(ValueError, "missing or unexpected"):
            check(archive, self.tag)
        with mock_patch("check_release.check_payload", return_value={}):
            self.assertEqual(check(archive, self.tag, allow_legacy=True)["tag"], self.tag)

    def test_check_accepts_older_readme_layout_only_in_legacy_mode(self):
        archive = self.archive()
        self.rewrite_archive(archive, lambda files: files.pop(archive.stem + "/LICENSE"))
        for allow_legacy in (False, True):
            with self.assertRaisesRegex(ValueError, "missing or unexpected"):
                check(archive, self.tag, allow_legacy=allow_legacy)
        self.rewrite_archive(archive, lambda files: files.pop(archive.stem + "/README.en.md"))
        with self.assertRaisesRegex(ValueError, "missing or unexpected"):
            check(archive, self.tag)
        # These package fixtures contain stand-ins for the native binaries.
        with mock_patch("check_release.check_payload", return_value={}):
            result = check(archive, self.tag, allow_legacy=True)
        self.assertEqual(set(result["imports"]), {"repentance", "repentance_plus"})

    def test_check_rejects_duplicate_members(self):
        archive = self.archive()
        import warnings

        with warnings.catch_warnings(), ZipFile(archive, "a") as zipped:
            warnings.simplefilter("ignore", UserWarning)
            name = archive.stem + "/README.md"
            zipped.writestr(name, zipped.read(name))
        self.checksum(archive)
        with self.assertRaisesRegex(ValueError, "missing or unexpected"):
            check(archive, self.tag)

    def test_check_rejects_manifest_changes(self):
        archive = self.archive()
        name = archive.stem + "/backends/repentance_plus/payload.json"
        with ZipFile(archive) as zipped:
            original = json.loads(zipped.read(name))
        for field, wrong in (
            ("format", 2),
            ("game_build", "unsupported"),
            ("extension_version", "999.0.0"),
            ("files", {}),
        ):
            with self.subTest(field=field):
                payload = dict(original)
                payload[field] = wrong
                self.rewrite_archive(
                    archive, lambda files: files.update({name: json.dumps(payload).encode()})
                )
                with self.assertRaisesRegex(ValueError, "manifest"):
                    check(archive, self.tag)

    def test_check_rejects_binary_tampering(self):
        archive = self.archive()
        name = archive.stem + "/backends/repentance_plus/isaac_lan_check.exe"
        self.rewrite_archive(archive, lambda files: files.update({name: b"tampered"}))
        with self.assertRaisesRegex(ValueError, "file hash"):
            check(archive, self.tag)


class PerformanceReportTests(unittest.TestCase):
    def test_weighted_costs_and_resource_ranges(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "performance.jsonl"
            samples = [
                {
                    "elapsed_ms": 1000,
                    "private_bytes": 1024,
                    "handles": 10,
                    "costs": {
                        "apply": {"count": 10, "mean_ms": 2, "max_ms": 3, "p95_ms": 3, "p99_ms": 3}
                    },
                    "counters": {"lua_heap_bytes": 512},
                },
                {
                    "elapsed_ms": 1000,
                    "private_bytes": 1024,
                    "handles": 10,
                    "costs": {
                        "apply": {"count": 30, "mean_ms": 4, "max_ms": 8, "p95_ms": 7, "p99_ms": 8}
                    },
                    "counters": {"lua_heap_bytes": 768},
                },
            ]
            path.write_text("\n".join(json.dumps(sample) for sample in samples))
            report = summarize(path)
            self.assertEqual(report["costs"]["apply"]["mean_ms"], 3.5)
            self.assertEqual(report["costs"]["apply"]["worst_window_p95_ms"], 7)
            self.assertEqual(report["private_bytes"]["first"], report["private_bytes"]["last"])
            self.assertEqual(report["counters"]["lua_heap_bytes"]["max"], 768)


class GameplaySuiteTests(unittest.TestCase):
    def test_suite_preserves_fixtures_and_schedule(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "suite.lua"
            phases = build_suite(output)
            metadata = json.loads(output.with_suffix(".json").read_text())
            lua = output.read_text()
        self.assertNotIn("-- BUNDLED_FIXTURES", lua)
        self.assertEqual(metadata["phases"], phases)
        self.assertEqual(metadata["game_starts"], 1)
        self.assertEqual(metadata["clients"], 2)
        tick = 60
        for phase, (name, script, duration) in zip(phases, CASES, strict=True):
            source = (ROOT / "tests" / script).read_text()
            self.assertIn(source, lua)
            self.assertEqual(phase["name"], name)
            self.assertEqual(phase["start"], tick)
            self.assertEqual(phase["sha256"], hashlib.sha256(source.encode()).hexdigest())
            self.assertEqual(phase["checkpoints"], CHECKPOINTS[name])
            self.assertTrue(all(0 <= offset < duration for offset in phase["checkpoints"].values()))
            tick += duration + 90
        self.assertEqual(metadata["end_tick"], tick)


if __name__ == "__main__":
    unittest.main()
