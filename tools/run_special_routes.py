#!/usr/bin/env python3
"""Run selected character, route, Greed and LANBOT fixtures with one protected native pair."""

import argparse
import json
from pathlib import Path
import re
import subprocess
from testing.special_routes import (
    CASES,
    DIAGNOSTICS,
    LANBOT_DECISION_ERROR,
    build,
    lanbot_behavior_passed,
    lanbot_greed_result,
    lanbot_run_result,
)
from testing.results import finish_run
from testing.lockstep import check_lockstep
from testing.delivery import (
    analyze_delivery,
    assess_delivery,
    check_clock,
    delivery_costs,
    validate_delivery_limits,
    windows_clock,
)
from testing.input_response import measure as measure_response, passed as response_passed
from testing.engine import configure_interrupts, engine_command, run_engine
from lab_profile import validate_labs as validate_owned_labs
from lab_profile import ProtectedLabs, idle, validate_startup
from game_logs import log_path

ROOT = Path(__file__).resolve().parents[1]


def main():
    configure_interrupts()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--injected",
        action="store_true",
        help="Use the isolated injection backend; skip autoload validation",
    )
    parser.add_argument("--host", type=Path, required=True)
    parser.add_argument("--client", type=Path, required=True)
    parser.add_argument("--build", type=Path, default=ROOT / "build-win32")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--mod", type=Path, action="append", default=[])
    parser.add_argument("--host-mod", type=Path, action="append", default=[])
    parser.add_argument("--client-mod", type=Path, action="append", default=[])
    parser.add_argument(
        "--no-client-movement-prediction",
        action="store_true",
        help="Exercise confirmed guest positions in the protected client",
    )
    parser.add_argument("--case", choices=CASES + DIAGNOSTICS, action="append")
    parser.add_argument(
        "--first-floor",
        action="store_true",
        help="Start the Lamb ending on the first floor within the six-route suite",
    )
    parser.add_argument(
        "--lanbot-characters",
        nargs=2,
        choices=("isaac", "magdalene", "cain", "judas"),
        help="Host and guest characters for --case lanbot-run",
    )
    parser.add_argument("--lanbot-seed", help="Eight-character seed for an unassisted LANBOT run")
    parser.add_argument("--port", type=int, default=30220)
    parser.add_argument("--latency-ms", type=int, default=75)
    parser.add_argument("--client-input-hz", type=int, choices=(30, 60), default=60)
    parser.add_argument(
        "--relay-control",
        type=Path,
        help="Owned JSON profile for delay, jitter, limits and UDP loss/duplication",
    )
    parser.add_argument(
        "--delivery-limits",
        type=Path,
        default=ROOT / "tests/fixtures/weak_network_limits.json",
        help="Explicit freshness budgets for the weak-network case",
    )
    parser.add_argument(
        "--record-relay",
        action="store_true",
        help="Archive timestamped UDP datagrams from the owned relay",
    )
    parser.add_argument(
        "--heap-check",
        action="store_true",
        help="Observe owned games and preserve full crash dumps",
    )
    parser.add_argument(
        "--performance",
        action="store_true",
        help="Enable metrics only in the restored lab configuration",
    )
    parser.add_argument(
        "--record",
        action="store_true",
        help="Opt in to native frame archives for visual regressions",
    )
    parser.add_argument("--record-client", action="store_true", help="Record only the guest view")
    parser.add_argument(
        "--frame-ms", type=int, default=250, help="Recording interval (16..1000 ms)"
    )
    parser.add_argument(
        "--lockstep", action="store_true", help="Run both native simulations in lockstep"
    )
    args = parser.parse_args()
    cases = args.case or CASES
    delivery_limits = None
    if "weak-network" in cases:
        delivery_limits = json.loads(args.delivery_limits.read_text())
        validate_delivery_limits(delivery_limits)
    if not 0 <= args.latency_ms <= 5000:
        parser.error("Latency must be between 0 and 5000 ms")
    if args.record_relay and not args.latency_ms:
        parser.error("Relay recording requires positive latency")
    if args.relay_control and not args.latency_ms:
        parser.error("Relay control requires positive latency")
    if not 16 <= args.frame_ms <= 1000 or args.record and args.record_client:
        parser.error("Choose one recording mode and a frame interval of 16..1000 ms")
    if len(set(cases)) != len(cases):
        parser.error("Each case must appear once")
    if "endings" in cases and cases[-1] != "endings":
        parser.error("The six-route ending diagnostic must run last")
    if args.first_floor and "endings" not in cases:
        parser.error("First-floor coverage requires --case endings")
    if "campaign" in cases and cases[-1] != "campaign":
        parser.error("The first-floor campaign must run last")
    if "lanbot-campaign" in cases and cases[-1] != "lanbot-campaign":
        parser.error("The LANBOT first-floor campaign must run last")
    if "lanbot-greed" in cases and cases[-1] != "lanbot-greed":
        parser.error("The LANBOT Greed challenge must run last")
    if "lanbot-run" in cases and cases[-1] != "lanbot-run":
        parser.error("The LANBOT unassisted run must run last")
    if args.lanbot_characters and "lanbot-run" not in cases:
        parser.error("--lanbot-characters requires --case lanbot-run")
    if args.lanbot_seed is not None and "lanbot-run" not in cases:
        parser.error("--lanbot-seed requires --case lanbot-run")
    if args.lanbot_seed is not None and not re.fullmatch(r"[A-Z0-9]{8}", args.lanbot_seed):
        parser.error("Use eight uppercase seed characters without spaces")
    labs = validate_owned_labs(
        [args.host.resolve(), args.client.resolve()], args.output.resolve(), count=None
    )
    idle(labs, exclusive="pickup-pressure" in cases)
    validate_startup(labs)
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    if delivery_limits is not None:
        (output / "delivery-limits.json").write_text(json.dumps(delivery_limits, indent=2) + "\n")
    script = output / "suite.lua"
    build(
        script,
        cases,
        first_floor=args.first_floor,
        lockstep=args.lockstep,
        lanbot_seed=args.lanbot_seed,
        lanbot_characters=args.lanbot_characters,
    )
    protected = ProtectedLabs(labs, output, roles=("host", "client"))
    command = engine_command(
        labs,
        args.build,
        output / "engine",
        script,
        "LAN_NETWORK PASS all selected character and side routes",
        "--frontend",
        "--menu-start",
        "--virtual-input",
        "--no-luadebug",
        "--progress-fixture",
        "--alt-path-fixture",
        "--hush-fixture",
        "--latency-ms",
        str(args.latency_ms),
        "--client-input-hz",
        str(args.client_input_hz),
        "--menu-port",
        str(args.port),
        "--scenario-timeout",
        "3600"
        if any(
            name in cases
            for name in (
                "endings",
                "ascent-compat",
                "campaign",
                "greed",
                "greedier",
                "lanbot-campaign",
                "lanbot-greed",
                "lanbot-run",
            )
        )
        else "900",
    )
    if args.lockstep:
        command.append("--lockstep")
    if args.no_client_movement_prediction:
        command.append("--no-client-movement-prediction")
    if not args.injected:
        command.append("--automatic")
    if args.record_relay:
        command.append("--record-relay")
    if args.relay_control:
        command.extend(("--relay-control", str(args.relay_control.resolve())))
    if "ascent-compat" in cases:
        command.append("--ascent-fixture")
    if "lazarus" in cases:
        command.append("--lazarus-fixture")
    if "tainted-feedback" in cases:
        command.append("--focus-cycle")
    if any(
        name in cases
        for name in (
            "knife",
            "mirror-camera",
            "abyss-escape",
            "home",
            "home-debug",
            "dogma-warning",
            "beast-layering",
        )
    ):
        command.append("--knife-fixture")
    if any(
        name in cases
        for name in (
            "endings",
            "floor-sources",
            "room-ambience",  # The seed needs the unlocked room pool for wet and dry Dross rooms.
            "hourglass-routes",
            "campaign",
            "victory-lap",
            "victory-no",
            "greed",
            "greedier",
            "lanbot-campaign",
            "lanbot-greed",
            "lanbot-run",
        )
    ):
        command.append("--endings-fixture")
    for option in ("heap-check", "performance"):
        if getattr(args, option.replace("-", "_")):
            command.append("--" + option)
    if any(name.startswith("room-rules") for name in cases):
        command.append("--completion-fixture")
    if args.record:
        command += ["--native-record-both", "--frame-ms", str(args.frame_ms)]
    elif args.record_client:
        command += ["--native-record-view", "1", "--frame-ms", str(args.frame_ms)]
    for option in ("mod", "host_mod", "client_mod"):
        for mod in getattr(args, option):
            command += ["--" + option.replace("_", "-"), str(mod.resolve())]
    report = {"passed": False, "restored": False, "cases": {}, "command": command}
    try:
        (output / "backup.json").write_text(json.dumps(protected.report(), indent=2))
        native_options = {}
        if any(
            name in cases
            for name in (
                "ascent-compat",
                "beast-layering",
                "dogma-warning",
                "campaign",
                "victory-lap",
                "victory-no",
                "greed",
                "greedier",
                "lanbot-campaign",
                "lanbot-greed",
                "lanbot-run",
            )
        ):
            # Prerequisite unlocks can queue native achievement screens and
            # pause world updates. This owned profile is restored in finally.
            native_options["PopUps"] = 0
        if "room-ambience" in cases:
            native_options["SFXVolume"] = 0.2
        if native_options:
            for lab in labs:
                options = log_path(lab).parent / "options.ini"
                text = options.read_text()
                for key, value in native_options.items():
                    pattern = rf"(?m)^{key}=.*$"
                    setting = f"{key}={value}"
                    if re.search(pattern, text):
                        text = re.sub(pattern, setting, text)
                    else:
                        text += f"\n{setting}\n"
                options.write_text(text)
            report["native_options"] = native_options
        anchor = windows_clock() if "weak-network" in cases and args.relay_control else None
        if anchor is not None:
            report["clock_anchor"] = anchor
        with (output / "engine.log").open("w") as log:
            result = run_engine(command, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
        for index, name in enumerate(cases, 1):
            report["cases"][name] = {}
            for role in ("host", "client"):
                path = output / "engine" / role / "log.txt"
                text = path.read_text(errors="replace") if path.exists() else ""
                report["cases"][name][role] = {
                    "passed": "SPECIAL_CASE_PASS index=" + str(index) in text,
                    "checkpoints": [
                        line
                        for line in text.splitlines()
                        if (
                            "SIDE " + name + " " in line
                            or name == "door-prediction"
                            and "LAN_DOORS " in line
                            and ('"movement_ready"' in line or '"arrival_result"' in line)
                            or name
                            in (
                                "home",
                                "home-debug",
                                "beast-layering",
                                "endings",
                                "dogma-warning",
                                "ascent-compat",
                                "campaign",
                                "victory-lap",
                                "victory-no",
                            )
                            and "ENDINGS " in line
                            or name == "lanbot"
                            and "LANBOT_CASE " in line
                            or name == "lanbot-campaign"
                            and "LANBOT_CAMPAIGN " in line
                            or name == "lanbot-spiders"
                            and "LANBOT_SPIDERS " in line
                            or name == "lanbot-greed"
                            and "LANBOT_GREED " in line
                            or name == "lanbot-run"
                            and ("LANBOT_RUN " in line or LANBOT_DECISION_ERROR in line)
                            or name == "shared-curses"
                            and "SHARED_CURSES " in line
                            or name == "shared-deals"
                            and "SHARED_DEALS " in line
                            or name == "party-compat"
                            and "PARTY_COMPAT " in line
                            or name == "death-certificate"
                            and "DEATH_CERTIFICATE " in line
                            or name == "feedback-november"
                            and "FEEDBACK_NOVEMBER " in line
                            or name == "item-generation"
                            and "ITEM_GENERATION " in line
                            or name == "deep-pockets"
                            and "DEEP_POCKETS " in line
                            or name == "pickup-pressure"
                            and "LAN_PICKUP_PRESSURE " in line
                            or name == "feedback-b7fs"
                            and "LAN_B7FS " in line
                            or name == "tainted-feedback"
                            and "TAINTED_FEEDBACK " in line
                            or name == "d-infinity"
                            and "D_INFINITY " in line
                            or name in ("greed", "greedier")
                            and ("GREED mode=" + ("3" if name == "greedier" else "2") + " ") in line
                            or name
                            in (
                                "audio",
                                "motion",
                                "action-prediction",
                                "attached-motion",
                                "item-charge-bars",
                                "weak-network",
                                "entity-fields",
                                "mod-npcs",
                                "mod-npcs-tainted",
                                "entity-size",
                                "floor-items",
                                "mod-integrations",
                            )
                            and "LAN_NETWORK " in line
                            and "SIDE " not in line
                            or name == "lazarus"
                            and "LAN_NETWORK " in line
                            and "SIDE " not in line
                            or name == "rewind"
                            and "LAN_NETWORK " in line
                            and "SIDE " not in line
                        )
                    ],
                }
        report["passed"] = result.returncode == 0 and all(
            peer["passed"] for case in report["cases"].values() for peer in case.values()
        )
        if "weak-network" in cases and all(
            peer["passed"] for peer in report["cases"]["weak-network"].values()
        ):
            engine = output / "engine"
            profile = json.loads((engine / "result.json").read_text()).get("relay_profile")
            if args.relay_control and not profile:
                raise ValueError("Missing weak-network relay evidence")
            if anchor and profile.get("stall_ms"):
                check_clock(report, windows_clock())
            report["delivery"] = analyze_delivery(
                (output / "engine/host/log.txt").read_text(errors="replace"),
                (output / "engine/client/log.txt").read_text(errors="replace"),
                relay=profile,
                anchor=anchor,
            )
            if args.performance and len(cases) == 1:
                report["delivery_costs"] = delivery_costs(engine)
            report["delivery_acceptance"] = assess_delivery(report["delivery"], delivery_limits)
            report["passed"] = report["passed"] and report["delivery_acceptance"]["passed"]
        if "input-response" in cases and all(
            peer["passed"] for peer in report["cases"]["input-response"].values()
        ):
            report["input_response"] = measure_response(output / "engine/client/log.txt")
            report["input_response_passed"] = response_passed(
                report["input_response"], args.client_input_hz
            )
            report["passed"] = report["passed"] and report["input_response_passed"]
        if "victory-lap" in cases:
            lap = report["cases"]["victory-lap"]
            report["victory_lap_passed"] = all(
                any(
                    "VICTORY_LAP_PASS host_decision=true lap=1" in line
                    for line in peer["checkpoints"]
                )
                for peer in lap.values()
            ) and any(
                "VICTORY_LAP_GUEST_INPUT_IGNORED" in line for line in lap["host"]["checkpoints"]
            )
            report["passed"] = report["passed"] and report["victory_lap_passed"]
        if "tainted-feedback" in cases:
            engine = json.loads((output / "engine" / "result.json").read_text())
            report["focus_sets"] = engine.get("focus_sets", [])
            report["passed"] &= report["focus_sets"] == [
                {"request": number, "role": role}
                for number, role in enumerate(("client", "host", "client", "host", "client"), 1)
            ]
        if "victory-no" in cases:
            report["victory_no_passed"] = all(
                any(
                    "VICTORY_NO_PASS host_decision=true lap=0 native_win=true" in line
                    for line in peer["checkpoints"]
                )
                for peer in report["cases"]["victory-no"].values()
            )
            report["passed"] = report["passed"] and report["victory_no_passed"]
        if "lanbot" in cases:
            report["lanbot_behavior_passed"] = lanbot_behavior_passed(
                report["cases"]["lanbot"]["host"]["checkpoints"]
            )
            report["passed"] = report["passed"] and report["lanbot_behavior_passed"]
        if "lanbot-greed" in cases:
            try:
                report["lanbot_greed"] = lanbot_greed_result(
                    report["cases"]["lanbot-greed"]["host"]["checkpoints"]
                )
                report["passed"] = (
                    report["passed"] and report["lanbot_greed"]["outcome"] != "bot_error"
                )
            except (ValueError, KeyError) as error:
                report["passed"] = False
                report["lanbot_greed_error"] = str(error)
        if "lanbot-run" in cases:
            run = report["cases"]["lanbot-run"]
            try:
                report["lanbot_run"] = lanbot_run_result(
                    run["host"]["checkpoints"], run["client"]["checkpoints"]
                )
                report["passed"] = (
                    report["passed"] and report["lanbot_run"]["outcome"] != "bot_error"
                )
            except (ValueError, KeyError) as error:
                report["passed"] = False
                report["lanbot_run_error"] = str(error)
        if all(
            name
            in (
                "greed",
                "greedier",
                "lanbot",
                "lanbot-campaign",
                "lanbot-spiders",
                "lanbot-greed",
                "lanbot-run",
            )
            for name in cases
        ):
            report["native_game_starts"] = {}
            for role in ("host", "client"):
                probe = output / "engine" / role / "probe.log"
                text = probe.read_text(errors="replace") if probe.exists() else ""
                starts = text.rsplit("bootstrap=PASS", 1)[-1].count(
                    "network_engine_start=REQUESTED"
                )
                report["native_game_starts"][role] = starts
                report["passed"] = report["passed"] and starts == len(cases)
        if "pickup-pressure" in cases:
            idle(labs, exclusive=True)
            report["performance_host_exclusive"] = True
        if args.lockstep:
            expected_runs = None
            if set(cases) <= {"greed", "greedier", "knife", "hornfel"}:
                # Hornfel reconnects without restarting either simulation.
                expected_runs = len(cases)
            check_lockstep(output, report, expected_runs=expected_runs)
    finally:
        finish_run(protected, report, output)
    print(
        json.dumps(
            {
                "passed": report["passed"],
                "restored": report["restored"],
                "report": str(output / "report.json"),
            },
            indent=2,
        )
    )
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
