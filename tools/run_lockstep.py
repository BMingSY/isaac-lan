"""Run lockstep with automatic gathering or independent exploration in two protected instances."""

import argparse
import json
import time
from pathlib import Path
from game_logs import log_path, probe_text
from game_profiles import build_profile
from testing.challenges import completion_evidence
from testing.profiles import profile_fixture
from lab_profile import ProtectedLabs, idle, validate_labs
from testing.engine import ROOT, configure_interrupts, engine_command, monitor_engine, run_engine
from testing.lua import literal
from testing.lockstep import check_lockstep
from testing.results import finish_run


def run_interruption(command, labs, output, *, stall=False):
    control = output / "relay.json"
    control.write_text("{}")
    command.extend(("--relay-control", str(control)))
    dropped, restored = None, False

    def poll():
        nonlocal dropped, restored
        if restored:
            return
        if dropped is None:
            log = log_path(labs[1])
            if not log.exists() or "LAN_NETWORK LOCKSTEP_DROP_LINK" not in log.read_text(
                errors="replace"
            ):
                return
            dropped = time.monotonic()
        elif (
            time.monotonic() - dropped >= 1.5
            if stall
            else "network_failure=" in probe_text(labs[1])
        ):
            restored = True
        else:
            return
        # Apply the new profile atomically while the relay keeps reading it.
        pending = control.with_suffix(".tmp")
        pending.write_text(json.dumps({"loss_percent": 0 if restored else 100}))
        pending.replace(control)

    result = monitor_engine(command, output / "engine.log", poll)
    if not result and not restored:
        raise RuntimeError("No network interruption was completed")
    return result


def main():
    configure_interrupts()
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("host", "client", "build", "output"):
        parser.add_argument("--" + option, type=Path, required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--latency-ms", type=int, default=0, help="One-way relay delay")
    interruption = parser.add_mutually_exclusive_group()
    interruption.add_argument(
        "--stall-link",
        action="store_true",
        help="Drop all UDP traffic for 1.5 seconds without closing the guest connection",
    )
    interruption.add_argument(
        "--drop-link",
        action="store_true",
        help="Drop all UDP traffic until the guest detects a disconnect",
    )
    parser.add_argument(
        "--explore",
        action="store_true",
        help="Split up through doors, regroup and recover separate rooms",
    )
    parser.add_argument(
        "--replay-mismatch",
        action="store_true",
        help="Corrupt one replay digest and require a shared restore from the host's clear room",
    )
    parser.add_argument(
        "--challenges",
        action="store_true",
        help="Play each built-in challenge through its trophy in one lobby",
    )
    parser.add_argument("--mod", type=Path, action="append", default=[])
    parser.add_argument(
        "--goodtrip",
        type=Path,
        help="Load GoodTrip and test shared actions and chat commands after reconnect",
    )
    parser.add_argument(
        "--goodtrip-bot",
        action="store_true",
        help="Add a permanent third seat to the two-peer GoodTrip test",
    )
    parser.add_argument(
        "--check-common-mods",
        action="store_true",
        help="Check EID player context, Mod Config Menu and Planetarium Chance after each start",
    )
    parser.add_argument(
        "--soak-frames",
        type=int,
        default=0,
        help="Exercise movement, shooting and room changes after the second reconnect",
    )
    parser.add_argument(
        "--takeover",
        action="store_true",
        help="Exercise in-game settings and temporary host controls through both reconnects",
    )
    parser.add_argument("--heap-check", action="store_true")
    parser.add_argument(
        "--record", action="store_true", help="Record one native view per second on both peers"
    )
    args = parser.parse_args()
    if args.goodtrip_bot and not args.goodtrip:
        parser.error("--goodtrip-bot requires --goodtrip")
    if args.takeover and (args.challenges or args.replay_mismatch or args.goodtrip):
        parser.error("Takeover requires the ordinary two-reconnect scenario")
    if args.challenges and any(
        (
            args.explore,
            args.drop_link,
            args.stall_link,
            args.replay_mismatch,
            args.goodtrip,
            args.soak_frames,
            args.check_common_mods,
        )
    ):
        parser.error("The challenge suite owns its run sequence")
    if args.explore and (args.goodtrip or args.soak_frames):
        parser.error("GoodTrip and soak scenarios use automatic gathering in all rooms")
    interrupt = args.drop_link or args.stall_link
    if args.replay_mismatch and (args.explore or args.soak_frames or args.goodtrip):
        parser.error(
            "Replay mismatch ends with a shared restore instead of exploration, soak or actions"
        )
    if args.soak_frames and not 900 <= args.soak_frames <= 864000:
        parser.error("The soak requires 900 to 864000 simulation frames")
    output = args.output.resolve()
    labs = validate_labs([args.host, args.client], output)
    idle(labs)
    output.mkdir(parents=True, exist_ok=False)
    guard = ProtectedLabs(labs, output)
    report = {"passed": False, "restored": False, "soak_frames": args.soak_frames}
    try:
        (output / "backup.json").write_text(json.dumps(guard.report(), indent=2))
        script = ROOT / "tests/state_lockstep.lua"
        marker = (
            "LAN_NETWORK PASS split-room lockstep"
            if args.explore
            else "LAN_NETWORK PASS same-room lockstep"
        )
        if args.challenges:
            ids = [1001, 1002, 1003, 1004, 1005, 1006, 1007]
            if build_profile(args.build)["backend"] == "repentance_plus":
                ids.extend((1008, 1009))
            for lab in labs:
                profile = log_path(lab).parent / "persistentgamedata1.dat"
                profile.write_bytes(profile_fixture(profile.read_bytes()))
            script = output / "challenges.lua"
            fixture = ROOT / "tests/state_lockstep_challenges.lua"
            script.write_text(
                f"local challengeIds = {literal(ids)}\n" + fixture.read_text(encoding="utf-8"),
                encoding="utf-8",
            )
            marker = "LAN_NETWORK PASS lockstep challenges"
        if args.goodtrip:
            args.mod.append(args.goodtrip)
        if (
            args.replay_mismatch
            or args.takeover
            or interrupt
            or args.explore
            or args.soak_frames
            or args.check_common_mods
            or args.goodtrip
        ):
            body = script.read_text(encoding="utf-8")
            if args.takeover:
                body = (
                    (ROOT / "tests/support/lockstep_takeover.lua").read_text(encoding="utf-8")
                    + "\n"
                    + body
                )
            if args.explore:
                fixture = ROOT / "tests/state_lockstep_rooms.lua"
                body = fixture.read_text(encoding="utf-8") + "\n" + body
            if args.goodtrip:
                fixture = ROOT / "tests/state_lockstep_actions.lua"
                body = fixture.read_text(encoding="utf-8") + "\n" + body
            script = output / "lockstep.lua"
            script.write_text(
                f"local _IsaacLanGoodTripBot = {literal(args.goodtrip_bot)}\n"
                f"local _IsaacLanReplayMismatch = {literal(args.replay_mismatch)}\n"
                f"local _IsaacLanTestDropLink = {literal(interrupt)}\n"
                f"local _IsaacLanCheckCommonMods = {literal(args.check_common_mods)}\n"
                f"local _IsaacLanSoakFrames = {args.soak_frames}\n" + body,
                encoding="utf-8",
            )
        command = engine_command(
            labs,
            args.build,
            output / "engine",
            script,
            marker,
            "--frontend",
            "--menu-start",
            "--automatic",
            "--lockstep",
            "--menu-port",
            str(args.port),
            "--latency-ms",
            str(max(1, args.latency_ms) if interrupt else args.latency_ms),
            "--scenario-timeout",
            str(
                (150 if interrupt or args.replay_mismatch else 90)
                + (600 if args.challenges else 0)
                + (45 if args.explore else 0)
                + args.soak_frames // 10
                + (90 if args.goodtrip else 0)
            ),
        )
        if args.explore or args.challenges:
            command.append("--virtual-input")
        if args.replay_mismatch:
            command.append("--expect-replay-mismatch")
        if args.record:
            command.extend(("--native-record-both", "--frame-ms", "1000"))
        for mod in args.mod:
            command.extend(("--mod", str(mod.resolve())))
        if args.heap_check:
            command.append("--heap-check")
        report["command"] = command
        result = (
            run_interruption(command, labs, output, stall=args.stall_link)
            if interrupt
            else run_engine(command).returncode
        )
        report["passed"] = result == 0
        check_lockstep(
            output,
            report,
            drop_link=args.drop_link,
            replay=not args.challenges,
            expected_runs=len(ids) if args.challenges else None,
            actions=bool(args.goodtrip),
            mismatch=args.replay_mismatch,
            stall=args.stall_link,
        )
        if args.challenges:
            report["challenges"] = {}
            for ordinal, role in enumerate(("host", "client")):
                path = output / "engine" / role / "probe.log"
                evidence = completion_evidence(
                    path.read_text(errors="replace") if path.exists() else "",
                    ordinal=ordinal,
                    players=len(labs),
                    expected=len(ids),
                )
                report["challenges"][role] = evidence
                report["passed"] = report["passed"] and evidence["passed"]
    finally:
        finish_run(guard, report, output)
    print(json.dumps({key: report[key] for key in ("passed", "restored")}, indent=2))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
