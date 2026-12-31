#!/usr/bin/env python3
"""Measure a single sync mode under consecutive aggregate IPv4 bandwidth limits."""

import argparse
import json
from pathlib import Path
import re

from game_logs import log_path
from lab_profile import ProtectedLabs, idle, validate_labs
from testing import bandwidth, delivery
from testing.engine import ROOT, configure_interrupts, engine_command, monitor_engine
from testing.lockstep import check_lockstep
from testing.lua import literal
from testing.relay_clock import relay_time
from testing.results import finish_run


def main():
    configure_interrupts()
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("host", "client", "build", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--extra-client", type=Path, action="append", default=[])
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--latency-ms", type=int, default=40, help="Added one-way delay")
    parser.add_argument(
        "--measure-delivery",
        action="store_true",
        help="Measure verified views and display updates in ordinary state-sync runs too",
    )
    parser.add_argument(
        "--mixed",
        action="store_true",
        help="First guest on the weak UDP profile by default, other guests on loopback",
    )
    parser.add_argument(
        "--impairment",
        choices=("weak", "jitter", "burst"),
        help="Mixed link profile. Defaults to the periodic weak-network baseline.",
    )
    parser.add_argument("--weak-guests", type=int, default=1, help="Independent links in --mixed")
    parser.add_argument(
        "--loaded",
        action="store_true",
        help="Give each player 32 passive item copies and three familiars",
    )
    parser.add_argument("--injected", action="store_true", help="Use the isolated probe loader")
    parser.add_argument("--lockstep", action="store_true")
    parser.add_argument(
        "--split-party",
        action="store_true",
        help="Measure state capture with two populated rooms, familiars and projectile pressure",
    )
    parser.add_argument("--client-input-hz", type=int, choices=(30, 60), default=60)
    parser.add_argument(
        "--physical-input",
        action="store_true",
        help="Drive each isolated guest's preview and transmitted input with the same virtual gamepad",
    )
    parser.add_argument(
        "--limit-from-start", action="store_true", help="Apply the first cap during connection"
    )
    parser.add_argument(
        "--step",
        nargs=4,
        action="append",
        metavar=("LOAD", "SECONDS", "HOST_KBPS", "GUESTS_KBPS"),
        help="Repeat idle/action/stress stages. Each uplink cap is aggregate. Zero is unlimited.",
    )
    args = parser.parse_args()
    if args.latency_ms < 1:
        parser.error("The recording relay requires positive latency")
    if args.weak_guests != 1 and (
        not args.mixed or not 1 < args.weak_guests <= len(args.extra_client)
    ):
        parser.error("--weak-guests requires --mixed and at least one direct guest")
    if args.impairment and not args.mixed:
        parser.error("--impairment requires --mixed")
    measure = args.mixed or args.measure_delivery
    if args.measure_delivery and (args.lockstep or args.split_party):
        parser.error("--measure-delivery requires a shared-room state-sync run")
    if args.loaded and not measure:
        parser.error("--loaded requires --mixed or --measure-delivery")
    if args.split_party:
        if args.lockstep or args.mixed or not 4 <= len(args.extra_client) + 2 <= 8:
            parser.error("--split-party requires 4 to 8 state-sync peers without --mixed")
        args.step = args.step or [("stress", 16, 0, 0)]
        if any(stage[0] != "stress" for stage in args.step):
            parser.error("--split-party measures stress stages only")
    try:
        stages = bandwidth.plan(
            args.step or [(kind, 20, 0, 0) for kind in ("idle", "action", "stress")]
        )
    except ValueError as e:
        parser.error(str(e))
    if args.physical_input and (not measure or all(step["kind"] == "idle" for step in stages)):
        parser.error("--physical-input needs --mixed or --measure-delivery and a moving stage")
    if args.mixed and (
        args.lockstep
        or not args.extra_client
        or any(s["host_kbps"] or s["guests_kbps"] for s in stages)
    ):
        parser.error("--mixed uses state mode, extra guests and the fixed weak network limits")
    impairment = args.impairment or "weak"
    weak = (
        json.loads((ROOT / f"tests/fixtures/udp_{impairment}_network.json").read_text())
        if args.mixed
        else {}
    )
    output = args.output.resolve()
    labs = validate_labs([args.host, args.client, *args.extra_client], output, count=None)
    roles = ["host", "client", *(f"client{i}" for i in range(2, len(labs)))]
    idle(labs, exclusive=True)
    output.mkdir(parents=True, exist_ok=False)
    guard = ProtectedLabs(labs, output, roles=roles)
    report = {"passed": False, "mode": "lockstep" if args.lockstep else "state", "steps": stages}
    report["physical_input"] = args.physical_input
    try:
        (output / "backup.json").write_text(json.dumps(guard.report(), indent=2))
        fixture = ROOT / "tests/state_bandwidth.lua"
        script = output / "bandwidth.lua"
        options = {
            "stages": stages,
            "lockstep": args.lockstep,
            "measure": measure,
            "split": args.split_party,
            "projectileCount": bandwidth.PROJECTILES,
            "loaded": args.loaded,
            "physicalInput": args.physical_input,
        }
        script.write_text(
            "_IsaacLanTest.bandwidth = "
            + literal(options)
            + "\n"
            + fixture.read_text(encoding="utf-8"),
            encoding="utf-8",
        )
        control = output / "relay.json"
        initial = stages[0] if args.limit_from_start else {}
        control.write_text(json.dumps(weak or bandwidth.profile(initial)))
        engine = output / "engine"
        command = engine_command(
            labs,
            args.build,
            engine,
            script,
            "LAN_NETWORK PASS bandwidth",
            "--frontend",
            "--menu-start",
            "--menu-port",
            str(args.port),
            "--latency-ms",
            str(args.latency_ms),
            "--client-input-hz",
            str(args.client_input_hz),
            "--record-relay",
            "--relay-control",
            str(control),
            "--scenario-timeout",
            str(90 + stages[-1]["finish"] // 10),
        )
        if not args.injected:
            command.append("--automatic")
        if args.physical_input:
            command.append("--virtual-input")
        if args.split_party or measure:
            command.append("--performance")
        if args.mixed:
            command.extend(("--independent-relays", str(args.weak_guests)))
        if measure:
            anchor = delivery.windows_clock()
            report["clock_anchor"] = anchor
        if args.lockstep:
            command.append("--lockstep")
        for lab in labs[2:]:
            command.extend(("--extra-client", str(lab)))
        report["command"] = command
        boundaries = []
        report["relay_boundaries"] = boundaries
        host_log = log_path(labs[0])
        # A prior run in the protected profile may already contain phase markers.
        host_log.unlink(missing_ok=True)

        def observe():
            if not host_log.is_file():
                return
            entries = re.findall(
                r"LAN_NETWORK BW phase=(\d+)", host_log.read_text(errors="replace")
            )
            if not entries or int(entries[-1]) == len(boundaries):
                return
            index = len(boundaries)
            if int(entries[-1]) != index + 1 or index > len(stages):
                raise RuntimeError("Skipped bandwidth phase")
            # The final marker releases both caps before the normal save/exit transaction.
            profile = bandwidth.profile(stages[index] if index < len(stages) else {})
            if args.mixed and index < len(stages):
                profile = weak
            pending = control.with_suffix(".tmp")
            pending.write_text(json.dumps(profile))
            pending.replace(control)
            boundaries.append(relay_time())

        report["returncode"] = monitor_engine(command, output / "engine.log", observe)
        if report["returncode"] or len(boundaries) != len(stages) + 1:
            raise RuntimeError("Incomplete bandwidth run. See engine.log")
        result = json.loads((engine / "result.json").read_text())
        report["relay"] = result["relay_profile"]
        peer_links = roles[1 : args.weak_guests + 1]
        if measure:
            delivery.check_clock(report, delivery.windows_clock())
            report["delivery"] = {}
            sources = (engine / "host/log.txt").read_text(errors="replace")
        if args.mixed:
            links = result.get("relay_profiles", {"client": report["relay"]})
            if set(links) != set(peer_links):
                raise ValueError("Unexpected relay assignment")
            report["weak_links"] = links
            report["impairment"] = impairment
            report["measured_profile"] = weak
        for step in stages:
            step["peers"] = {}
        for index, role in enumerate(peer_links, 1):
            name = "relay" if index == 1 else f"relay{index}"
            samples = json.loads((engine / f"{name}-samples.json").read_text())
            if args.mixed:
                bandwidth.verify_link(weak, samples)
            else:
                bandwidth.verify_limits(samples, stages)
            traffic = bandwidth.traffic(engine / name / "datagrams.bin", boundaries)
            for step, offered in zip(stages, traffic):
                if index == 1:
                    step.update(offered)
                if args.weak_guests > 1:
                    step.setdefault("links", {})[role] = offered
        for role in roles:
            log = (engine / role / "log.txt").read_text(errors="replace")
            if args.physical_input and role != "host" and "LAN_NETWORK BW_PAD verified" not in log:
                raise ValueError(f"Missing native movement and firing on {role}")
            if args.loaded and "LAN_NETWORK BW_LOAD verified" not in log:
                raise ValueError(f"Missing inventory and familiar coverage on {role}")
            if args.split_party and role != "host":
                report.setdefault("delivery", {})[role] = delivery.update_gaps(
                    delivery.bandwidth_readings(log)
                )
            if measure and role != "host":
                # A direct peer shares the baseline's recovery observation
                # windows but has no artificial stalls to exclude.
                stall = weak.get("stall_ms", 0)
                link = links.get(role) if args.mixed else report["relay"]
                report["delivery"][role] = delivery.mixed_delivery(
                    sources,
                    log,
                    (link or report["relay"])["resume_times"],
                    anchor,
                    # The final phase releases the caps. The relay's exit
                    # settings no longer describe the measured blackout.
                    stall_ms=stall if link or not stall else None,
                    burst_ends=(link or {}).get("downstream_burst_ends", ()),
                )
            observations = bandwidth.observations(log, stages, split=args.split_party)
            if measure and role != "host":
                for values, ages, motion in zip(
                    observations,
                    bandwidth.arrival_ages(sources, log, stages),
                    bandwidth.motion_updates(sources, log, stages),
                    strict=True,
                ):
                    values.update(ages)
                    values["presentation"] = motion
            for step, values in zip(stages, observations):
                step["peers"][role] = values
        if args.split_party:
            for step in stages:
                bandwidth.verify_split(step["peers"])
            summary = json.loads((engine / "performance-summary.json").read_text())
            report["host_capture"] = bandwidth.capture_cost(summary)
            report["slowest_peer"] = max(
                report["delivery"],
                key=lambda role: report["delivery"][role]["update_gap_ms"]["p99"],
            )
        report["passed"] = True
        if args.lockstep:
            check_lockstep(output, report, expected_runs=1, roles=roles)
    finally:
        finish_run(guard, report, output)
    print(json.dumps(stages, indent=2))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
