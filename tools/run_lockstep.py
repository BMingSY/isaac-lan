"""Run the experimental input mode in two protected native instances."""

import argparse
import json
from pathlib import Path
from game_logs import log_path, probe_text
from lab_profile import ProtectedLabs, idle, validate_labs
from testing.engine import ROOT, configure_interrupts, engine_command, monitor_engine, run_engine


def run_interruption(command, labs, output):
    control = output / "relay.json"
    control.write_text("{}")
    command.extend(("--relay-control", str(control)))
    dropped = restored = False

    def poll():
        nonlocal dropped, restored
        if restored:
            return
        if not dropped:
            log = log_path(labs[1])
            if not log.exists() or "LAN_NETWORK LOCKSTEP_DROP_LINK" not in log.read_text(
                errors="replace"
            ):
                return
            dropped = True
        elif "network_failure=" in probe_text(labs[1]):
            restored = True
        else:
            return
        # Apply the new profile atomically while the relay keeps reading it.
        pending = control.with_suffix(".tmp")
        pending.write_text(json.dumps({"loss_percent": 0 if restored else 100}))
        pending.replace(control)

    result = monitor_engine(command, output / "engine.log", poll)
    if not result and not restored:
        raise RuntimeError("No real connection loss was observed")
    return result


def main():
    configure_interrupts()
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("host", "client", "build", "output"):
        parser.add_argument("--" + option, type=Path, required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--latency-ms", type=int, default=0, help="One-way relay delay")
    parser.add_argument(
        "--drop-link",
        action="store_true",
        help="Drop all UDP traffic until the guest detects a disconnect",
    )
    args = parser.parse_args()
    output = args.output.resolve()
    labs = validate_labs([args.host, args.client], output)
    idle(labs)
    output.mkdir(parents=True, exist_ok=False)
    guard = ProtectedLabs(labs, output)
    try:
        (output / "backup.json").write_text(json.dumps(guard.report(), indent=2))
        script = ROOT / "tests/state_lockstep.lua"
        if args.drop_link:
            body = script.read_text(encoding="utf-8")
            script = output / "interruption.lua"
            script.write_text("local _IsaacLanTestDropLink = true\n" + body, encoding="utf-8")
        command = engine_command(
            labs,
            args.build,
            output / "engine",
            script,
            "LAN_NETWORK PASS same-room lockstep",
            "--frontend",
            "--menu-start",
            "--automatic",
            "--lockstep",
            "--menu-port",
            str(args.port),
            "--latency-ms",
            str(max(1, args.latency_ms) if args.drop_link else args.latency_ms),
            "--scenario-timeout",
            "150" if args.drop_link else "90",
        )
        if args.drop_link:
            return run_interruption(command, labs, output)
        return run_engine(command).returncode
    finally:
        restored = guard.restore()
        (output / "restored.json").write_text(json.dumps(restored, indent=2))


if __name__ == "__main__":
    raise SystemExit(main())
