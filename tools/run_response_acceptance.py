#!/usr/bin/env python3
"""Validate response changes with one protected pair and one connection."""

import argparse
import json
from pathlib import Path
import shutil
import subprocess

from testing.gameplay import build
from testing.input_response import (
    measure as response_measure,
    passed as response_passed,
    response_profile,
)
from testing import movement, state_motion, camera
from testing.results import finish_run
from testing.engine import configure_interrupts, engine_command, monitor_engine
from lab_profile import validate_labs as validate_owned_labs
from lab_profile import ProtectedLabs, idle
from game_logs import log_path

ROOT = Path(__file__).resolve().parents[1]
CASES = [
    "input-response",
    "motion",
    "local-movement",
    "response-pause",
    "active-edges",
    "weapon-charge",
    "mirror-camera",
]


def main():
    configure_interrupts()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", type=Path, required=True)
    parser.add_argument("--client", type=Path, required=True)
    parser.add_argument("--build", type=Path, default=ROOT / "build-win32")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--port", type=int, default=31120)
    parser.add_argument("--cases", nargs="+", choices=CASES, default=CASES)
    parser.add_argument("--client-input-hz", type=int, choices=(30, 60), default=60)
    parser.add_argument("--record-view", action="store_true")
    parser.add_argument(
        "--weak-network",
        action="store_true",
        help="Use the weak UDP fixture's delay, jitter, loss and duplication, without stalls or rate limits",
    )
    args = parser.parse_args()
    labs = validate_owned_labs(
        [args.host.resolve(), args.client.resolve()], args.output.resolve(), count=None
    )
    idle(labs)
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    script, relay = output / "suite.lua", output / "relay.json"
    phases = build(script, args.cases)
    switch_delay = "input-response" in args.cases
    profile = response_profile(args.weak_network)
    delay = profile["delay_ms"]
    relay.write_text(json.dumps({"delay_ms": 0} if switch_delay else profile))
    request = f"RESPONSE_DELAY requested_one_way_ms={delay}"
    # The fixture requests a delay change; the runner atomically replaces the
    # relay control file. No game writes or partially read JSON are involved.
    delay_tick = next(
        (phase["start"] + 300 for phase in phases if phase["name"] == "input-response"), 0
    )
    switch = f"""
local responseFrame, responseDelayChanged = _IsaacLanFrame, false
function _IsaacLanFrame()
    local status = responseFrame()
    if host and status.verified >= {delay_tick} and not responseDelayChanged then
        responseDelayChanged = true
        Isaac.DebugString("LAN_NETWORK {request}")
    end
    return status
end
"""
    if switch_delay:
        script.write_text(script.read_text() + switch)
    subprocess.run([shutil.which("luac5.3") or "luac", "-p", str(script)], check=True)
    protected = ProtectedLabs(labs, output, roles=("host", "client"))
    command = engine_command(
        labs,
        args.build,
        output / "engine",
        script,
        "LAN_NETWORK PASS continuous gameplay suite",
        "--frontend",
        "--menu-start",
        "--virtual-input",
        "--automatic",
        "--performance",
        "--client-input-hz",
        str(args.client_input_hz),
        "--latency-ms",
        str(delay),
        "--relay-control",
        str(relay),
        "--menu-port",
        str(args.port),
        "--scenario-timeout",
        "420",
    )
    if args.record_view:
        command += ["--native-record-view", "1", "--frame-ms", "500"]
    report = {
        "passed": False,
        "restored": False,
        "phases": phases,
        "command": command,
        "client_input_hz": args.client_input_hz,
    }
    try:
        (output / "backup.json").write_text(json.dumps(protected.report(), indent=2) + "\n")
        changed = False

        def on_poll():
            nonlocal changed
            path = log_path(labs[0])
            if (
                switch_delay
                and not changed
                and path.exists()
                and request in path.read_text(errors="replace")
            ):
                temporary = relay.with_suffix(".tmp")
                temporary.write_text(json.dumps(profile))
                temporary.replace(relay)
                changed = True

        report["returncode"] = monitor_engine(command, output / "engine.log", on_poll)
        report["delay_changed"] = changed
        engine = json.loads((output / "engine/result.json").read_text())
        actual = report["relay_profile"] = engine.get("relay_profile", {})
        assert not switch_delay or changed, "Network profile switch was not reached"
        assert engine["pass"], engine.get("error", "Native response suite failed")
        assert all(actual.get(key) == value for key, value in profile.items()), actual
        if args.weak_network:
            assert actual["dropped_datagrams"] and actual["duplicated_datagrams"], actual
        client = output / "engine/client"
        if "input-response" in args.cases:
            response = response_measure(client / "lan-test-digest-response.csv")
            report["response"] = response
            assert response_passed(response, args.client_input_hz), response
        if "local-movement" in args.cases:
            report["movement"] = movement.measure(client / "lan-test-digest-local-movement.csv")
            if not movement.passed(report["movement"]):
                raise AssertionError(report["movement"])
        if "motion" in args.cases:
            report["motion"] = state_motion.measure(client / "lan-test-digest-motion.csv")
            if not state_motion.passed(report["motion"]):
                raise AssertionError(report["motion"])
        if "mirror-camera" in args.cases:
            report["camera"] = camera.check(client / "lan-test-digest-camera.csv")
            if not report["camera"]["pass"]:
                raise AssertionError(report["camera"])
        report["passed"] = True
    except Exception as error:
        report["error"] = str(error)
        report["error_type"] = type(error).__name__
    finally:
        finish_run(protected, report, output)
    print(
        json.dumps(
            {key: report.get(key) for key in ("passed", "restored", "error")}, ensure_ascii=False
        )
    )
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
