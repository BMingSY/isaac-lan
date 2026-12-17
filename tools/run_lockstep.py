"""Run the experimental input mode in two protected native instances."""

import argparse
import json
from pathlib import Path
from lab_profile import ProtectedLabs, idle, validate_labs
from testing.engine import ROOT, configure_interrupts, engine_command, run_engine


def main():
    configure_interrupts()
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("host", "client", "build", "output"):
        parser.add_argument("--" + option, type=Path, required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--latency-ms", type=int, default=0, help="One-way relay delay")
    args = parser.parse_args()
    output = args.output.resolve()
    labs = validate_labs([args.host, args.client], output)
    idle(labs)
    output.mkdir(parents=True, exist_ok=False)
    guard = ProtectedLabs(labs, output)
    try:
        (output / "backup.json").write_text(json.dumps(guard.report(), indent=2))
        command = engine_command(
            labs,
            args.build,
            output / "engine",
            ROOT / "tests/state_lockstep.lua",
            "LAN_NETWORK PASS same-room lockstep",
            "--frontend",
            "--menu-start",
            "--automatic",
            "--lockstep",
            "--menu-port",
            str(args.port),
            "--latency-ms",
            str(args.latency_ms),
            "--scenario-timeout",
            "90",
        )
        return run_engine(command).returncode
    finally:
        restored = guard.restore()
        (output / "restored.json").write_text(json.dumps(restored, indent=2))


if __name__ == "__main__":
    raise SystemExit(main())
