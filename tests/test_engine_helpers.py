import json
import os
from pathlib import Path
import subprocess
import sys

import pytest

from testing import camera, movement, state_motion, performance, engine, workshop


@pytest.mark.parametrize("code", [0, -1073741819])
def test_truncated_performance_preserves_exit_evidence(tmp_path, code):
    (tmp_path / "performance.jsonl").write_text('{"elapsed_ms":10}\n{"elapsed_ms":')
    result = {"pass": True, "process_exit": {"client": {"exit_code": code}}}
    performance.write_summary(tmp_path, result)
    engine.finalize_result(result, ["client"])
    assert result["scenario_pass"] and not result["pass"]
    assert result["clean_exit"] == (code == 0)
    assert result["process_exit"]["client"]["exit_code"] == code
    assert not (tmp_path / "performance-summary.json").exists()
    assert "Performance summary" in result["error"]


@pytest.fixture
def copies(tmp_path, monkeypatch):
    monkeypatch.delenv(workshop.OVERRIDE, raising=False)
    apps = tmp_path / "steamapps"
    cache = apps / "workshop/content/250900/42/metadata.xml"
    cache.parent.mkdir(parents=True)
    cache.write_text("<metadata><id>42</id><version>2</version></metadata>")
    manifest = apps / workshop.MANIFEST
    manifest.write_text(""""AppWorkshop" {
       "appid" "250900" "NeedsUpdate" "1"
       "WorkshopItemsInstalled" { "42" { "manifest" "52" } }
       "WorkshopItemDetails" { "42" { "latest_manifest" "52" } }
    }""")
    lab = tmp_path / "lab"
    local = lab / "game/mods/example_42/metadata.xml"
    local.parent.mkdir(parents=True)
    (local.parent / "disable.it").touch()
    local.write_bytes(cache.read_bytes())
    os.utime(local, (1, 1))
    workshop.remember_library(apps / "common/Isaac", lab)
    return lab, local, manifest


def test_frozen_disabled_workshop_and_active_download(copies):
    lab, local, manifest = copies
    workshop.check_workshop([lab])
    local.write_text("<metadata><id>42</id><version>1</version></metadata>")
    os.utime(local, (1, 1))
    before = local.read_bytes()
    with pytest.raises(ValueError, match="example_42.*older"):
        workshop.check_workshop([lab])
    assert local.read_bytes() == before and (local.parent / "disable.it").exists()
    (manifest.parent / "downloads/250900/42").mkdir(parents=True)
    with pytest.raises(ValueError, match="download in progress"):
        workshop.check_workshop([lab])
    local.write_text("<metadata><name>placeholder</name></metadata>")
    workshop.check_workshop([lab])


def test_pending_workshop_is_advisory_and_malformed_override_fails(copies, monkeypatch, capsys):
    lab, _, manifest = copies
    manifest.write_text(
        manifest.read_text().replace('"latest_manifest" "52"', '"latest_manifest" "53"')
    )
    workshop.check_workshop([lab])
    assert "update pending" in capsys.readouterr().err
    invalid = lab / "bad.acf"
    invalid.write_text('"AppWorkshop" {')
    monkeypatch.setenv(workshop.OVERRIDE, str(invalid))
    with pytest.raises(ValueError, match="Incomplete"):
        workshop.check_workshop([lab])


def test_callback_failure_stops_child_before_leaving_log(tmp_path, monkeypatch):
    events = []

    class Fake:
        def __init__(self, cmd, stdout, **kw):
            self.stream = stdout

        def poll(self):
            return None

        def terminate(self):
            events.append("terminate")

        def wait(self, timeout):
            self.stream.write("stopped")
            events.append("wait")

    monkeypatch.setattr(engine.subprocess, "Popen", Fake)

    def abort():
        raise ValueError("control failed")

    with pytest.raises(ValueError, match="control failed"):
        engine.monitor_engine(["unused"], tmp_path / "log", abort)
    assert events == ["terminate", "wait"] and (tmp_path / "log").read_text() == "stopped"


def test_engine_monitor_keeps_exit_status(tmp_path):
    log = tmp_path / "record"
    code = engine.monitor_engine(
        [sys.executable, "-c", "print(42);raise SystemExit(3)"], log, lambda: None
    )
    assert code == 3 and log.read_text().strip() == "42"


def test_analysis_cli_results_match_shared_rules(tmp_path):
    source = Path(__file__).resolve().parents[1] / "tools"

    def cli(script, path):
        out = tmp_path / (script + ".json")
        subprocess.run(
            [sys.executable, source / (script + ".py"), path, "--output", out], check=True
        )
        return json.loads(out.read_text())

    path = tmp_path / "raw.csv"
    path.write_text("".join(f"0,0,{i // 2},{i},0,1\n" for i in range(900)))
    result = state_motion.measure(path)
    assert cli("check_state_motion", path) == {"fixed": result} and state_motion.passed(result)
    assert not state_motion.passed(dict(result, max_reverse_step=2))
    path.write_text(
        "time,tick,x,y,buttons,room\n"
        + "".join(
            f"{i / 60},{i // 2},{min(i, 150)},0,0,{1 if i < 300 else 2}\n" for i in range(420)
        )
    )
    result = movement.measure(path)
    assert cli("check_local_movement", path) == {"fixed": result} and movement.passed(result)
    assert not movement.passed(dict(result, rooms_after_arrival=2))
    path.write_text(
        "".join(
            f"0,{100 + i},{i * sign},0,{-i * sign},0,0,{mirror},{button}\n"
            for mirror, button, sign in (("false", 8, 1), ("true", 8, -1), ("true", 4, 1))
            for i in range(32)
        )
    )
    assert cli("check_mirror_camera", path) == camera.check(path)
    (tmp_path / "performance.jsonl").write_text('{"elapsed_ms":10}\n')
    assert cli("check_performance", tmp_path) == performance.summarize_tree(tmp_path)


def test_network_engine_checks_all_peers_before_launch(copies, tmp_path):
    client, local, _ = copies
    host = tmp_path / "host"
    (host / "game").mkdir(parents=True)
    for lab in (host, client):
        (lab / ".isaac-lan-lab").touch()
        (lab / "game/isaac-ng.exe").touch()
    local.write_text("<metadata><id>42</id><version>1</version></metadata>")
    os.utime(local, (1, 1))
    output = tmp_path / "run"
    result = subprocess.run(
        [
            sys.executable,
            Path(__file__).resolve().parents[1] / "tools/run_network_engine.py",
            "--host",
            host,
            "--client",
            client,
            "--output",
            output,
            "--build",
            tmp_path,
            "--script",
            tmp_path / "missing.lua",
            "--completion",
            "PASS",
        ],
        capture_output=True,
        text=True,
    )
    assert result.returncode and "example_42" in result.stderr and "before launch" in result.stderr
    assert not output.exists()
