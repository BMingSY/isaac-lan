"""Exercise the Defender release gate with real ZIPs and simulated Windows commands."""

import hashlib
import json
from pathlib import Path
import subprocess
from zipfile import ZipFile

import pytest

import scan_release


MEMBER = "installer/backends/repentance/isaac_lan_check.exe"


class Defender:
    def __init__(self):
        self.status = {
            "AMServiceEnabled": True,
            "AntivirusEnabled": True,
            "AMEngineVersion": "1.2.3.4",
            "AntivirusSignatureVersion": "1.2.3.5",
            "DefenderSignaturesOutOfDate": False,
            "AntivirusSignatureAge": 0,
        }
        self.update_code = 0
        self.targets = []
        self.results = {}
        self.change = None

    def run(self, args):
        if args[0] == "powershell.exe":
            assert "Update-MpSignature" in args[-1]
            return subprocess.CompletedProcess(args, self.update_code, json.dumps(self.status))
        assert args[0].name == "MpCmdRun.exe"
        assert args[args.index("-ScanType") + 1] == "3"
        assert "-DisableRemediation" in args
        target = args[args.index("-File") + 1]
        self.targets.append(target)
        if target.is_dir():
            assert (target / MEMBER).read_bytes() == b"test checker"
            if self.change:
                self.change(target / MEMBER)
            name = "extracted"
        else:
            assert target.is_file()
            name = "zip"
        result = self.results.get(name, (0, "No threats"))
        if isinstance(result, Exception):
            raise result
        return subprocess.CompletedProcess(args, *result)


@pytest.fixture
def installer(tmp_path, monkeypatch):
    archive = tmp_path / "test installer.zip"
    with ZipFile(archive, "w") as bundle:
        bundle.writestr(MEMBER, b"test checker")
        bundle.writestr("installer/Install.cmd", b"test installer")
    report = tmp_path / "reports" / "defender.json"
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    defender = Defender()
    monkeypatch.setenv("ProgramFiles", str(tmp_path))
    monkeypatch.setattr(scan_release, "run_command", defender.run)

    def run():
        scan_release.main([str(archive), "--sha256", digest, "--report", str(report)])

    return archive, report, defender, run


def test_scans_both_targets_and_removes_temporary_files(installer):
    archive, report, defender, run = installer
    run()
    result = json.loads(report.read_text())
    assert result["passed"] is True
    assert result["sha256"] == hashlib.sha256(archive.read_bytes()).hexdigest()
    assert result["defender"] == defender.status
    assert result["file_count"] == 2
    assert set(result["scans"]) == {"zip", "extracted"}
    assert defender.targets[0] == archive.resolve()
    assert not defender.targets[1].exists()


@pytest.mark.parametrize("target", ["zip", "extracted"])
@pytest.mark.parametrize("result", [(2, "Threat detected"), (7, "Scan failed"), (0, "")])
def test_blocks_on_detection_error_or_missing_output(installer, target, result):
    archive, report, defender, run = installer
    defender.results[target] = result
    with pytest.raises(RuntimeError, match="Defender"):
        run()
    data = json.loads(report.read_text())
    assert data["passed"] is False
    assert data["scans"][target] == {"exit_code": result[0], "output": result[1]}
    assert archive.is_file() and not defender.targets[1].exists()


@pytest.mark.parametrize(
    "status",
    [
        {"AMServiceEnabled": False},
        {"AntivirusEnabled": False},
        {"AntivirusSignatureVersion": ""},
        {"DefenderSignaturesOutOfDate": True},
        {"AntivirusSignatureAge": 2},
    ],
)
def test_requires_current_active_defender(installer, status):
    _, report, defender, run = installer
    defender.status.update(status)
    with pytest.raises(RuntimeError, match="unavailable"):
        run()
    assert not defender.targets
    assert json.loads(report.read_text())["defender"] == defender.status


def test_failed_update_never_uses_cached_signatures(installer):
    _, report, defender, run = installer
    defender.update_code = 1
    with pytest.raises(RuntimeError, match="update failed"):
        run()
    assert not defender.targets
    assert not json.loads(report.read_text())["passed"]


def test_timeout_retains_first_scan_and_cleans_up(installer):
    _, report, defender, run = installer
    defender.results["extracted"] = subprocess.TimeoutExpired("scanner", 180)
    with pytest.raises(subprocess.TimeoutExpired):
        run()
    data = json.loads(report.read_text())
    assert "timed out" in data["error"]
    assert not data["passed"] and "zip" in data["scans"]
    assert not defender.targets[1].exists()


def test_only_scans_the_verified_installer(installer):
    archive, report, defender, run = installer
    archive.write_bytes(b"replacement")
    with pytest.raises(ValueError, match="validated build"):
        run()
    assert not defender.targets
    assert not json.loads(report.read_text())["passed"]


@pytest.mark.parametrize("change", ["zip", "extracted", "missing"])
def test_checks_for_changes_even_on_success(installer, change):
    archive, report, defender, run = installer
    if change == "missing":
        defender.change = Path.unlink
    else:
        defender.change = lambda entry: (archive if change == "zip" else entry).write_bytes(
            b"other"
        )
    with pytest.raises((ValueError, FileNotFoundError)):
        run()
    assert not json.loads(report.read_text())["passed"]
    assert not defender.targets[1].exists()
