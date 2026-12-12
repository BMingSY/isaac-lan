import json
import os
from pathlib import Path
import subprocess
import sys
import pytest

from testing.artifacts import relocate, scan


def make_run(root, name, *, passed=True, port=1, delay=0, binary=b"build"):
    run = root / name
    engine = run / "engine"
    frames = engine / "host/frames"
    frames.mkdir(parents=True)
    (frames / "frames.csv").write_text("file,time_ms\n1.png,100\n2.png,150\n")
    (frames / "1.png").write_bytes(b"first")
    (frames / "2.png").write_bytes(b"second")
    (frames / "key.png").write_bytes(b"unindexed screenshot")
    (engine / "client-recording.mkv").write_bytes(b"video")
    (engine / "tested-probe.dll").write_bytes(binary)
    (run / "report.json").write_text(json.dumps({"passed": passed, "restored": True}))
    (engine / "result.json").write_text(
        json.dumps(
            {
                "pass": True,
                "clean_exit": True,
                "source_script_sha256": "script",
                "dll_sha256": binary.decode(),
                "one_way_latency_ms": delay,
                "scenario_config": {"host": {"port": port}, "client": {"port": port}},
                "runs": [{"role": r, "game_sha256": "game"} for r in ["host", "client"]],
            }
        )
    )
    return run


def test_preview_and_verified_archive(tmp_path):
    root, target = tmp_path / "runs", tmp_path / "cold"
    old = make_run(root, "first")
    for file in old.rglob("*"):
        os.utime(file, (1, 1))
    new = make_run(root, "last", port=2)
    assert not scan(root, 7)["candidates"]
    cli = Path(__file__).parents[1] / "tools/manage_test_runs.py"
    before = {p: p.read_bytes() for p in root.rglob("*") if p.is_file()}
    output = subprocess.check_output(
        [sys.executable, cli, "--root", root, "--min-age-days", "0", "--json"]
    )
    report = json.loads(output)
    assert before == {p: p.read_bytes() for p in root.rglob("*") if p.is_file()}
    assert {item["kind"] for item in report["candidates"]} == {"frames", "build", "video"}
    assert all(item["keep"].startswith("last/") for item in report["candidates"])
    assert report["bytes"] == sum(map(len, before.values()))
    assert all(row["status"] == "passed" for row in report["runs"])
    with pytest.raises(ValueError):
        relocate(root, 0, root / "bad", report["confirmation"])
    relocate(root, 0, target, report["confirmation"])
    assert (target / "archive.json").exists()
    assert (old / "engine/host/frames/key.png").exists() and (old / "report.json").exists()
    assert (new / "engine/host/frames/1.png").exists()
    assert not (old / "engine/host/frames/1.png").exists()
    for path, content in before.items():
        archived = target / path.relative_to(root)
        assert (path if path.exists() else archived).read_bytes() == content
    assert not scan(root, 0)["candidates"]


def test_failure_release_comparison_active_and_untrusted_evidence_are_protected(tmp_path):
    tmp_path = tmp_path / "runs"
    for name in ("v0.14.3", "pre-release", "pressure", "baseline", "manual-dual", "performance"):
        make_run(tmp_path, name)
    make_run(tmp_path, "failure", passed=False)
    make_run(tmp_path, "bad").joinpath("report.json").write_text("{")
    make_run(tmp_path, "partial").joinpath("engine/result.json").write_text('{"pass":true}')
    for marker in (".keep", "processes.json", "fault.dmp", "report.json.tmp"):
        make_run(tmp_path, "run-" + marker).joinpath(marker).touch()
    make_run(tmp_path, "linked").joinpath("link").symlink_to(tmp_path)
    make_run(tmp_path, "only-good")
    report = scan(tmp_path, 0)
    assert not report["candidates"]
    assert [r["path"] for r in report["runs"] if not r["blocked"]] == ["only-good"]


def test_different_conditions_and_same_size_different_build(tmp_path):
    make_run(tmp_path, "one")
    make_run(tmp_path, "two", binary=b"other")
    assert not scan(tmp_path, 0)["candidates"]
    make_run(tmp_path, "three", delay=50)
    assert [c["kind"] for c in scan(tmp_path, 0)["candidates"]] == ["build"]


def test_stale_preview_and_unsafe_index(tmp_path):
    root = tmp_path / "runs"
    first = make_run(root, "a")
    second = make_run(root, "b")
    for run in (first, second):
        (run / "engine/host/frames/frames.csv").write_text("file\n../../../report.json\n")
    plan = scan(root, 0)
    assert {i["kind"] for i in plan["candidates"]} == {"video", "build"}
    (first / ".keep").touch()
    with pytest.raises(ValueError, match="preview"):
        relocate(root, 0, tmp_path / "cold", plan["confirmation"])
    assert (first / "engine/tested-probe.dll").exists()
    assert not (tmp_path / "cold").exists()


def test_copy_corruption_removes_no_originals(tmp_path, monkeypatch):
    root = tmp_path / "runs"
    make_run(root, "one")
    make_run(root, "two")
    preview = scan(root, 0)
    monkeypatch.setattr("testing.artifacts.shutil.copy2", lambda src, dst: dst.write_bytes(b"bad"))
    with pytest.raises(ValueError, match="Changed"):
        relocate(root, 0, tmp_path / "cold", preview["confirmation"])
    assert scan(root, 0) == preview


def test_nested_failure_and_marked_folder_block_children(tmp_path):
    root = tmp_path / "runs"
    make_run(root / "pinned", "child")
    (root / "pinned/.keep").touch()
    make_run(root / "failed", "child")
    (root / "failed/report.json").write_text('{"passed":false}')
    make_run(root, "good")
    assert not scan(root, 0)["candidates"]
