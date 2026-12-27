#!/usr/bin/env python3
"""Run a host and its clients in distinct owned game directories."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import signal
import subprocess
import time
from testing.engine import check_runtime_log, finalize_result
from testing.lua import bundle_input, literal
from game_profiles import build_profile, installer_payload, lab_profile
from build_package import build as build_installer
from game_logs import freeze_probe_logs, probe_text, log_path
from lab_profile import validate_labs, windows
from testing.performance import summarize_tree
from testing.workshop import check_workshop
from progress_fixture import LAYOUTS, prepare as prepare_progress_fixture


def execute(*args, timeout=30):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
    text = result.stdout.decode("utf-8", errors="replace")
    if result.returncode:
        raise RuntimeError(text)
    return text


def read_log(lab):
    path = log_path(lab)
    text = path.read_text(errors="replace") if path.exists() else ""
    check_runtime_log(text, lab.name)
    return text


def hud_controllers(log):
    samples = re.findall(r"LAN_NETWORK HUD_AUDIENCE slot=(\d+) connected=(\d+)", log)
    if not samples:
        raise ValueError("Missing online player list for the HUD check")
    local, connected = map(int, samples[-1])
    players = {slot + 1 for slot in range(connected.bit_length()) if connected & (1 << slot)}
    if local + 1 not in players:
        raise ValueError("Local player is absent from the HUD check")
    return local + 1, {local + 1} if len(players) > 4 else players


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", type=Path, required=True)
    parser.add_argument("--client", type=Path, required=True)
    parser.add_argument("--extra-client", type=Path, action="append", default=[])
    parser.add_argument(
        "--independent-relays", type=int, help="Give each of the first N guests its own UDP link"
    )
    parser.add_argument(
        "--direct-extra-clients",
        action="store_true",
        help="Apply the relay only to the first guest",
    )
    parser.add_argument("--record-relay", action="store_true", help="Archive owned relay traffic")
    parser.add_argument("--build", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--script", type=Path, required=True, help="State-sync Lua scenario")
    parser.add_argument(
        "--virtual-input",
        action="store_true",
        help="Enumerate virtual pads during isolated engine startup",
    )
    parser.add_argument(
        "--no-luadebug",
        action="store_true",
        help="Validate the ordinary Lua sandbox without debug globals",
    )
    parser.add_argument(
        "--frontend",
        action="store_true",
        help="Use embedded native bridge with every Workshop mod disabled",
    )
    parser.add_argument(
        "--menu-start",
        action="store_true",
        help="Start the network game directly from the title/save menus",
    )
    parser.add_argument(
        "--progress-fixture",
        action="store_true",
        help="Give only the owned lab processes deliberately different unlock/counter states",
    )
    parser.add_argument(
        "--completion-fixture",
        action="store_true",
        help="Give the owned peers distinct single-player completion marks",
    )
    parser.add_argument(
        "--solo-fixture",
        action="store_true",
        help="Verify native solo save bytes before and after a LAN session in each owned lab",
    )
    parser.add_argument(
        "--release-solo-coordination",
        type=Path,
        help="Handle native solo GUI requests and acknowledge save hashes in an owned release suite",
    )
    parser.add_argument(
        "--alt-path-fixture",
        action="store_true",
        help="With --progress-fixture, unlock A Secret Exit only on the owned host and lock Dross",
    )
    parser.add_argument(
        "--ascent-fixture",
        action="store_true",
        help="Unlock only Womb, Polaroid and A Strange Door on the owned host",
    )
    parser.add_argument(
        "--endings-fixture",
        action="store_true",
        help="Unlock routes only on the owned host and lock the owned guest before joining",
    )
    parser.add_argument(
        "--hush-fixture",
        action="store_true",
        help="Prepare prior Hush kills and the Void unlock only on the owned host",
    )
    parser.add_argument(
        "--lazarus-fixture",
        action="store_true",
        help="Unlock Tainted Lazarus on the owned guest before character menus initialize",
    )
    parser.add_argument(
        "--knife-fixture",
        action="store_true",
        help="Unlock Azazel on the owned guest before scenarios that select him",
    )
    parser.add_argument(
        "--automatic",
        action="store_true",
        help="Use the automatically loaded DLL instead of remote-thread injection",
    )
    parser.add_argument(
        "--heap-check",
        action="store_true",
        help="Observe owned games and preserve full crash dumps",
    )
    parser.add_argument(
        "--feedback-endpoint",
        help="Feedback receiver written to the owned lab configs (use a protected runner)",
    )
    parser.add_argument(
        "--performance",
        action=argparse.BooleanOptionalAction,
        default=None,
        help="Set detailed metrics in the owned lab config (use a protected runner)",
    )
    parser.add_argument(
        "--debug-logs", action="store_true", help="Enable DEBUG in the owned lab config"
    )
    parser.add_argument(
        "--no-client-movement-prediction",
        action="store_true",
        help="Display confirmed guest positions in the isolated client config",
    )
    parser.add_argument(
        "--client-input-hz",
        type=int,
        choices=(30, 60),
        help="Set guest input frequency with a 60 Hz host setting (use a protected runner)",
    )
    parser.add_argument(
        "--installed",
        action="store_true",
        help="Install/uninstall the frozen package in the marked lab; retain profile isolation",
    )
    parser.add_argument(
        "--installed-package", type=Path, help="Extracted installer to exercise in installed mode"
    )
    parser.add_argument("--lockstep", action="store_true", help="Request lockstep on the host only")
    parser.add_argument(
        "--expect-replay-mismatch",
        action="store_true",
        help="Allow the lockstep recovery fixture's single injected replay fault on client tick 30",
    )
    parser.add_argument("--completion", required=True, help="Required per-peer completion evidence")
    parser.add_argument(
        "--scenario-timeout",
        type=int,
        default=100,
        help="Seconds allowed after startup; continuous suites may run longer",
    )
    parser.add_argument(
        "--capture-ui",
        action="store_true",
        help="Capture embedded menu and game view in the owned lab",
    )
    parser.add_argument(
        "--check-local-stats",
        action="store_true",
        help="Read the native StatHUD caches and require only the local controller",
    )
    parser.add_argument(
        "--watch-floor-hud",
        action="store_true",
        help="Observe native HUD ownership throughout the floor animation after VISUAL_READY",
    )
    parser.add_argument(
        "--record-view",
        type=int,
        help="Record an owned peer's pixels after the scenario emits VISUAL_READY",
    )
    parser.add_argument(
        "--native-record-view",
        type=int,
        help="Archive native back-buffer frames for one owned peer throughout the run",
    )
    parser.add_argument(
        "--native-record-both",
        action="store_true",
        help="Archive both owned host/client views throughout the run",
    )
    parser.add_argument(
        "--frame-ms",
        type=int,
        default=16,
        help="Native recording sample interval, 16..1000 ms; background writer may drop frames",
    )
    parser.add_argument(
        "--exercise-menu",
        action="store_true",
        help="Use the game-specific LAN entry, field typing, lobby ready and start controls",
    )
    parser.add_argument(
        "--exercise-lobby-chat",
        action="store_true",
        help="Post lobby chat keys and require the scenario's LOBBY_CHAT marker on both peers",
    )
    parser.add_argument(
        "--menu-port",
        type=int,
        default=29506,
        help="Port entered through the native menu; non-default values also exercise validation",
    )
    parser.add_argument(
        "--latency-ms",
        type=int,
        default=0,
        help="Added one-way loopback delay; scenario reads lan-test-menu-port.txt",
    )
    parser.add_argument(
        "--relay-control",
        type=Path,
        help="Owned JSON relay profile: delay_ms, jitter_ms, per-direction bytes_per_second, stall_every_ms/stall_ms",
    )
    parser.add_argument(
        "--exercise-official",
        action="store_true",
        help="Enter the original Online flow, return, then exercise LAN",
    )
    parser.add_argument(
        "--exercise-input",
        action="store_true",
        help="Send physical move/fire input only to the owned client window",
    )
    parser.add_argument(
        "--keyboard-pause",
        action="store_true",
        help="Send real Escape events requested by the concentrated pause fixture",
    )
    parser.add_argument(
        "--focus-cycle",
        action="store_true",
        help="Exercise requested guest focus loss using only the owned game windows",
    )
    parser.add_argument(
        "--mod",
        type=Path,
        action="append",
        default=[],
        help="Copy an existing mod into a marked, isolated compatibility fixture",
    )
    parser.add_argument(
        "--client-mod",
        type=Path,
        action="append",
        default=[],
        help="Enable an additional fixture only on clients to verify advisory-only Mod differences",
    )
    parser.add_argument(
        "--host-mod",
        type=Path,
        action="append",
        default=[],
        help="Enable an additional fixture only on the host",
    )
    args = parser.parse_args()
    if not 10 <= args.scenario_timeout <= 86400:
        parser.error("Scenario timeout must be between 10 and 86400 seconds")
    if args.installed_package and not args.installed:
        parser.error("--installed-package requires --installed")
    if args.installed and not args.frontend:
        parser.error("--installed requires --frontend")
    if args.release_solo_coordination and (args.solo_fixture or not args.frontend):
        parser.error("Release solo GUI checks require frontend and exclude the legacy solo fixture")
    if args.release_solo_coordination and not args.release_solo_coordination.is_dir():
        parser.error("Release solo coordination directory must already exist")
    if (
        args.endings_fixture
        or args.hush_fixture
        or args.ascent_fixture
        or args.lazarus_fixture
        or args.knife_fixture
        or args.completion_fixture
    ):
        args.progress_fixture = True
    if args.alt_path_fixture and not args.progress_fixture:
        parser.error("--alt-path-fixture requires --progress-fixture")
    if not 16 <= args.frame_ms <= 1000:
        parser.error("frame-ms must be 16..1000")
    if args.exercise_official and not args.exercise_menu:
        parser.error("--exercise-official requires --exercise-menu")
    if args.exercise_lobby_chat and not args.exercise_menu:
        parser.error("--exercise-lobby-chat requires --exercise-menu")
    if args.exercise_menu and args.no_luadebug:
        parser.error("--exercise-menu requires LuaDebug for the scenario's menu input file")
    if not 1 <= args.menu_port <= 65535:
        parser.error("--menu-port must be between 1 and 65535")
    if args.latency_ms and (not 0 < args.latency_ms <= 1000 or args.menu_port == 65535):
        parser.error("Latency fixture requires delay 1..1000 and an available following port")
    if args.direct_extra_clients and (not args.extra_client or not args.latency_ms):
        parser.error("--direct-extra-clients requires a relay and at least two guests")
    if args.independent_relays is not None and (
        not args.latency_ms
        or args.direct_extra_clients
        or not 1 <= args.independent_relays <= len(args.extra_client) + 1
        or args.menu_port + args.independent_relays > 65535
    ):
        parser.error("Independent relays require guests, latency and one free port per link")

    def peer_port(role):
        if args.independent_relays:
            index = roles.index(role)
            return args.menu_port + (index if index <= args.independent_relays else 0)
        relayed = role == "client" or (role != "host" and not args.direct_extra_clients)
        return args.menu_port + int(bool(args.latency_ms) and relayed)

    if args.relay_control and not args.latency_ms:
        parser.error("--relay-control requires the isolated latency relay")
    labs = validate_labs([args.host, args.client, *args.extra_client], args.output, count=None)
    check_workshop(labs)
    roles = ["host", "client", *(f"client{i}" for i in range(2, len(labs)))]
    for selected in (args.record_view, args.native_record_view):
        if selected is not None and not 0 <= selected < len(labs):
            parser.error("Requested recording peer does not exist")
    live = json.loads(
        execute(
            "powershell.exe",
            "-NoProfile",
            "-Command",
            "ConvertTo-Json -Compress -InputObject @(Get-Process -Name isaac-ng -ErrorAction SilentlyContinue | Select-Object Id,Path)",
        )
    )
    targets = {windows(lab / "game/isaac-ng.exe").casefold() for lab in labs}
    if any((process.get("Path") or "").casefold() in targets for process in live):
        raise SystemExit("An owned lab is still running; close it before reusing its files")
    source = Path(__file__).resolve().parent.parent
    script = args.script
    source_script = script.read_bytes()
    selected_profile = build_profile(args.build)
    has_official_lobby = selected_profile["presentation"]["native_lobby"]
    if args.exercise_official and not has_official_lobby:
        parser.error("The selected game has no official Online entry")
    body = source_script.decode("utf-8")
    if args.check_local_stats:
        body = (
            (source / "tests/fixtures/hud_audience.lua").read_text(encoding="utf-8") + "\n" + body
        )
    if args.progress_fixture:
        # Wait for the selected save slot before the scenario can connect.
        # This reads through the game's own progression API on its render thread.
        body = (
            "local originalFrame = _IsaacLanFrame\n;(function()\n"
            + body
            + "\nend)()\nlocal scenarioFrame = _IsaacLanFrame\n"
            + "function _IsaacLanFrame()\n"
            + "    local status = originalFrame()\n"
            + "    if status.scene == 1 and _IsaacLanTestProgress.startupMatches("
            + "_IsaacLan.net_progress(), _IsaacLanFixture) then\n"
            + '        Isaac.DebugString("LAN_NETWORK PROGRESS_FIXTURE_READY")\n'
            + "        _IsaacLanFrame = scenarioFrame\n    end\n    return status\nend\n"
        )
    scenario = bundle_input(body, progress=LAYOUTS[selected_profile["backend"]]).encode("utf-8")
    window = labs[0].parent / "lab_window.ps1"
    processes = []
    result = {
        "pass": False,
        "runs": [],
        "script_sha256": hashlib.sha256(scenario).hexdigest(),
        "source_script_sha256": hashlib.sha256(source_script).hexdigest(),
    }
    if args.exercise_menu:
        result["menu_port"] = args.menu_port
    for lab in [args.host, args.client, *args.extra_client]:
        owned_profile = lab_profile(lab)
        if any(owned_profile[key] != selected_profile[key] for key in ("backend", "game_build")):
            raise ValueError("Lab game backend differs from the selected build")
    args.output.mkdir(parents=True, exist_ok=False)
    # Freeze both inputs before launching either peer. A build/edit performed
    # while this test runs must not silently change the second peer's version.
    package = args.output / "installed-package"
    binaries = args.build
    loader = args.build / "winmm.dll"
    if args.installed:
        if args.installed_package:
            shutil.copytree(args.installed_package, package)
        else:
            build_installer(args.build, package)
        binaries, manifest = installer_payload(package, selected_profile["backend"])
        loader = package / "winmm.dll"
        result["checker_sha256"] = manifest["files"]["isaac_lan_check.exe"]
        result["installed_branch"] = True
        result["automatic_loading"] = True
    tested_dll = args.output / "tested-probe.dll"
    tested_script = args.output / "test-harness.lua"
    shutil.copy2(binaries / "isaac_lan_probe.dll", tested_dll)
    result["dll_sha256"] = hashlib.sha256(tested_dll.read_bytes()).hexdigest()
    tested_script.write_bytes(scenario)
    if args.automatic or args.installed:
        shutil.copy2(loader, args.output / "tested-loader.dll")
        result["loader_sha256"] = hashlib.sha256(
            (args.output / "tested-loader.dll").read_bytes()
        ).hexdigest()
    installed_labs = []
    process_watchers = []
    heap_watchers = []
    fixtures = []
    original_mod_states = {}
    fixture_roles = {}
    for mod, enabled_roles in (
        [(mod, roles) for mod in args.mod]
        + [(mod, roles[1:]) for mod in args.client_mod]
        + [(mod, roles[:1]) for mod in args.host_mod]
    ):
        name = "lan_compat_" + mod.name
        frozen = args.output / "mods" / name
        shutil.copytree(mod, frozen)
        (frozen / "disable.it").unlink(missing_ok=True)
        (frozen / ".lan-compat-fixture").write_text("Owned isolated LAN compatibility fixture.\n")
        fixtures.append(frozen)
        fixture_roles[name] = enabled_roles
    result["mods"] = {
        fixture.name: {
            str(p.relative_to(fixture)): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(fixture.rglob("*"))
            if p.is_file()
        }
        for fixture in fixtures
    }
    result["mod_roles"] = fixture_roles
    result["different_client_mods"] = bool(args.client_mod or args.host_mod)
    shutil.copy2(source / "tools/lab_window.ps1", window)
    started = time.monotonic()

    def control(pid, action, value=""):
        return execute(
            "powershell.exe",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            windows(window),
            "-GameProcessId",
            str(pid),
            "-Action",
            action,
            "-ImagePath" if action == "Capture" else "-Value",
            value,
        )

    def menu_control(pid, key):
        lab = labs[processes.index(pid)]
        path = lab / "game/lan-test-pad.txt"
        buttons = {
            "{ENTER}": 4096,
            "{ESC}": 8192,
            "{UP}": 1,
            "{DOWN}": 2,
            "{LEFT}": 4,
            "{RIGHT}": 8,
        }
        staged = path.with_suffix(".tmp")
        staged.write_text(str(buttons[key]))
        staged.replace(path)
        deadline = time.monotonic() + 10
        while path.exists():
            if time.monotonic() > deadline:
                raise RuntimeError("Lab virtual gamepad command was not consumed")
            time.sleep(0.05)

    def installation(lab, mode):
        return execute(
            "powershell.exe",
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            windows(package.resolve() / "install.ps1"),
            "-Mode",
            mode,
            "-GameDirectory",
            windows(lab / "game"),
        )

    def menu_state(pid):
        return json.loads(
            execute(
                "powershell.exe",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                windows(source / "tools/lab_menu_state.ps1"),
                "-GameProcessId",
                str(pid),
            )
        )

    def release_solo_gui(pid, action):
        # Read native menu state and send normal key events. Never write menu
        # fields or invoke the legacy memory-based solo fixture.
        if action == "save-exit":
            control(pid, "Keys", "{ESC}")
            time.sleep(0.3)
            exit_key = "{UP}" if selected_profile["backend"] == "repentance_plus" else "{DOWN}"
            for key in (exit_key, "{ENTER}"):
                control(pid, "Keys", key)
                time.sleep(0.2)
            return
        lab, role = labs[processes.index(pid)], roles[processes.index(pid)]

        def overlay_visible():
            records = re.findall(
                r"LAN_NETWORK SOLO_UI_STATE action="
                + re.escape(action)
                + r" visible=(true|false) ms=\d+ role="
                + role,
                read_log(lab),
            )
            return records[-1] == "true" if records else None

        snapshot = menu_state(pid)
        for _ in range(32):
            visible = overlay_visible()
            if snapshot["gameState"] == 1 and snapshot["menu"] == 3 and not snapshot["dialogs"]:
                if (
                    (visible is None and args.solo_fixture)
                    or visible is False
                    or (action == "show-lobby" and visible is True)
                ):
                    break
                key = "{ESC}" if visible else None
            else:
                key = "{ESC}"
                if not snapshot["dialogs"]:
                    if snapshot["menu"] == 1:
                        key = "{ENTER}"
                    elif snapshot["menu"] == 2:
                        # Read the file cursor separately from MainMenu. Select
                        # file one and never confirm the native delete row.
                        if snapshot["fileState"] != 0:
                            key = None
                        elif snapshot["fileSelected"] == 3:
                            key = "{UP}"
                        else:
                            key = "{LEFT}" if snapshot["fileSelected"] else "{ENTER}"
            if key:
                control(pid, "Keys", key)
            time.sleep(0.2)
            snapshot = menu_state(pid)
        else:
            raise RuntimeError(
                f"Native solo main menu was not ready: {snapshot}, overlay={visible}"
            )
        if action == "show-lobby" and visible:
            time.sleep(0.5)
            control(pid, "Capture", windows(args.output.resolve() / f"{role}-lobby-cn.png"))
            (args.release_solo_coordination / f"solo-lobby-{role}.ack").write_text("ready")
            return
        # New Run is row zero, Continue row one. Read back each move instead of
        # assuming the native cursor retained its previous session's position.
        target = {"new-run": 0, "continue": 1, "show-lobby": 2}[action]
        for _ in range(10):
            if snapshot["selected"] == target:
                break
            control(pid, "Keys", "{UP}" if snapshot["selected"] > target else "{DOWN}")
            time.sleep(0.2)
            snapshot = menu_state(pid)
        else:
            raise RuntimeError(f"Native solo menu row was not selected: {snapshot}")
        result.setdefault("solo_gui", []).append({"role": role, "action": action, "menu": snapshot})
        control(pid, "Keys", "{ENTER}")
        if action == "show-lobby":
            for _ in range(30):
                time.sleep(0.2)
                if overlay_visible():
                    break
            else:
                raise RuntimeError("The native menu entry did not open the LAN lobby")
            time.sleep(0.5)
            control(pid, "Capture", windows(args.output.resolve() / f"{role}-lobby-cn.png"))
            (args.release_solo_coordination / f"solo-lobby-{role}.ack").write_text("ready")
            return
        if action == "new-run":
            for _ in range(20):
                time.sleep(0.2)
                snapshot = menu_state(pid)
                if snapshot["menu"] == 5 and not snapshot["dialogs"]:
                    break
            else:
                raise RuntimeError(f"Native solo character menu was not reached: {snapshot}")
            control(pid, "Keys", "{ENTER}")

    relays, relay_samples = [], []
    floor_hud = None
    closing = False

    def interrupted(signum, _frame):
        if not closing:
            raise RuntimeError(f"Test interrupted by signal {signum}")

    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    try:
        if args.latency_ms:
            from datagram_relay import DatagramRelay as Relay

            count = args.independent_relays or 1
            for i in range(count):
                name = "relay" if i == 0 else f"relay{i + 1}"
                link = Relay(
                    args.menu_port + 1 + i,
                    args.menu_port,
                    args.latency_ms,
                    args.output / name if args.record_relay else None,
                    lane=i,
                    lanes=count,
                )
                relays.append(link)
                relay_samples.append([])
                if args.relay_control:
                    link.configure(json.loads(args.relay_control.read_text()), args.latency_ms)
            result["relay_profile"] = relays[0].settings()
            result["one_way_latency_ms"] = args.latency_ms
        loader_ready_path = windows(labs[0] / "game/lan-test-loader-ready.txt")
        for lab, role in zip(labs, roles):
            # Windows refuses replacement if an older process still has the DLL
            # loaded; fail before removing any saved internal test run.
            shutil.copy2(tested_dll, lab / "game/isaac_lan_probe.dll")
            loader, marker = lab / "game/winmm.dll", lab / "game/.isaac-lan-loader"
            if loader.exists() and not marker.is_file():
                raise RuntimeError("Refusing to replace an unowned multimedia DLL")
            if args.automatic or args.installed:
                shutil.copy2(args.output / "tested-loader.dll", loader)
                marker.write_text("Owned isolated LAN automatic loader.\n")
            elif marker.is_file():
                loader.unlink(missing_ok=True)
                marker.unlink()
            if args.installed:
                # These are the just-copied, hash-frozen lab inputs. Exercise
                # the real installer on an empty extension destination.
                loader.unlink()
                (lab / "game/isaac_lan_probe.dll").unlink()
                print(installation(lab, "Install"), flush=True)
                installed_labs.append(lab)
            if args.virtual_input:
                (lab / "virtual-input.test").write_text("Internal input test only.\n")
            else:
                (lab / "virtual-input.test").unlink(missing_ok=True)
            (lab / "visual-capture.test").unlink(missing_ok=True)
            if args.native_record_both or args.native_record_view == roles.index(role):
                if (lab / "visual-frames").exists():
                    shutil.rmtree(lab / "visual-frames")
                (lab / "visual-capture.test").write_text(str(args.frame_ms) + "\n")
            internal = lab / "game/mods/lan_native_internal_probe"
            for old in (lab / "game/mods").glob("lan_compat_*"):
                if (old / ".lan-compat-fixture").is_file():
                    (old / "disable.it").touch()
            for fixture in fixtures:
                original = lab / "game/mods" / fixture.name.removeprefix("lan_compat_")
                if original.is_dir() and original not in original_mod_states:
                    disabled = original / "disable.it"
                    original_mod_states[original] = disabled.exists()
                    disabled.touch()
                if role not in fixture_roles[fixture.name]:
                    continue
                destination = lab / "game/mods" / fixture.name
                if destination.exists():
                    if not (destination / ".lan-compat-fixture").is_file():
                        raise RuntimeError("Refusing to overwrite an unowned compatibility fixture")
                    shutil.rmtree(destination)
                shutil.copytree(fixture, destination)
            fixture_config = {
                "host": role == "host",
                "endings": args.endings_fixture,
                "altPath": args.alt_path_fixture,
                "hush": args.hush_fixture,
                "ascent": args.ascent_fixture,
            }
            fixture_header = (
                "_IsaacLanFixture = " + literal(fixture_config) + "\n"
                if args.progress_fixture
                else ""
            )
            if args.frontend:
                (lab / "frontend.test").write_text("Internal frontend test only.\n")
                (internal / "disable.it").touch()
                scenario_config = {
                    "host": role == "host",
                    "peerIndex": roles.index(role),
                    "players": len(labs),
                    "exerciseMenu": args.exercise_menu,
                    "movementPrediction": role == "host" or not args.no_client_movement_prediction,
                    "port": str(peer_port(role)),
                    "loaderReadyPath": loader_ready_path,
                }
                result.setdefault("scenario_config", {})[role] = scenario_config
                (lab / "frontend-scenario.lua").write_text(
                    fixture_header
                    + "_IsaacLanTest = "
                    + literal(scenario_config)
                    + "\n"
                    + tested_script.read_text(encoding="utf-8"),
                    encoding="utf-8",
                )
            else:
                (lab / "frontend.test").unlink(missing_ok=True)
                (lab / "frontend-scenario.lua").unlink(missing_ok=True)
                (internal / "disable.it").unlink(missing_ok=True)
                (internal / "main.lua").write_text(
                    fixture_header + tested_script.read_text(encoding="utf-8"), encoding="utf-8"
                )
            (log_path(lab).parent / "gamestate1.dat").unlink(missing_ok=True)
            log_path(lab).unlink(missing_ok=True)
            for file in (lab / "game").glob("lan-test-digest-*.txt"):
                file.unlink()
            (lab / "game/lan-test-pad.txt").unlink(missing_ok=True)
            (lab / "game/lan-test-role.txt").write_text(role + "\n")
            (lab / "game/lan-test-solo-fixture.txt").write_text(
                ("1" if args.solo_fixture else "0") + "\n"
            )
            (lab / "game/lan-test-player-count.txt").write_text(str(len(labs)) + "\n")
            (lab / "game/lan-test-menu-port.txt").write_text(str(peer_port(role)) + "\n")
            advisory = lab / "game/lan-test-mod-advisory.txt"
            if args.client_mod or args.host_mod:
                advisory.touch()
            else:
                advisory.unlink(missing_ok=True)
            hold = lab / "game/lan-test-hold-lobby"
            if args.progress_fixture:
                hold.touch()
            else:
                hold.unlink(missing_ok=True)
            shutil.copy2(args.build / "isaac_lan_lab.exe", lab / "isaac_lan_lab.exe")
            flags = [
                *(["--automatic"] if args.automatic or args.installed else []),
                *(["--no-luadebug"] if args.no_luadebug else []),
            ]
            config = lab / "game/isaac-lan/config.ini"
            config.parent.mkdir(parents=True, exist_ok=True)
            config.write_text(
                "[logging]\nlevel="
                + ("DEBUG" if args.debug_logs else "INFO")
                + "\n[diagnostics]\nperformance="
                + str(bool(args.performance)).lower()
                + "\nsample_interval_ms=1000\n"
                + "\n[network]\n"
                + ("sync_mode=lockstep\n" if role == "host" and args.lockstep else "")
                + f"input_hz={args.client_input_hz if role != 'host' and args.client_input_hz else 60}\n"
                + (
                    "\n[chat]\ntoggle_key=119\n"
                    if args.exercise_lobby_chat and role == "host"
                    else ""
                )
                + (
                    "\n[players]\nmovement_prediction=false\n"
                    if role != "host" and args.no_client_movement_prediction
                    else ""
                )
                # Isolated labs upload feedback only to an explicit receiver.
                + (
                    f"\n[feedback]\nendpoint={args.feedback_endpoint}\n"
                    if args.feedback_endpoint
                    else ""
                )
            )
            if args.progress_fixture:
                prepare_progress_fixture(
                    lab,
                    host=role == "host",
                    endings=args.endings_fixture,
                    alt_path=args.alt_path_fixture,
                    hush=args.hush_fixture,
                    ascent=args.ascent_fixture,
                    lazarus=args.lazarus_fixture,
                    knife=args.knife_fixture,
                    completion=args.completion_fixture,
                )
            response = execute(str(lab / "isaac_lan_lab.exe"), windows(lab), *flags)
            match = re.search(r"(?:bootstrap_status=0|autoload_started=1) pid=(\d+)", response)
            if not match:
                raise RuntimeError(response)
            pid = int(match[1])
            if pid not in processes:
                processes.append(pid)
            exit_report = args.output.resolve() / (role + "-exit.json")
            watcher = subprocess.Popen(
                [
                    "powershell.exe",
                    "-NoProfile",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-File",
                    windows(source / "tools/lab_process_watch.ps1"),
                    "-GameProcessId",
                    str(pid),
                    "-OutputFile",
                    windows(exit_report),
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            process_watchers.append((role, watcher, exit_report))
            result["runs"].append({"role": role, "pid": pid})
            print(f"Started isolated {role}: {pid}", flush=True)
            result["runs"][-1]["game_sha256"] = hashlib.sha256(
                (lab / "game/isaac-ng.exe").read_bytes()
            ).hexdigest()
            deadline = time.monotonic() + (120 if args.exercise_menu else 45)
            while "playing cutscene 1" not in read_log(lab):
                if time.monotonic() >= deadline:
                    raise RuntimeError(f"{role} did not reach intro")
                time.sleep(0.1)
            if args.heap_check:
                path = args.output / (role + "-heap-watch.log")
                dumps = args.output.resolve() / role / "heap-dumps"
                dumps.mkdir(parents=True)
                stream = path.open("wb")
                watcher = subprocess.Popen(
                    [
                        str(args.build / "isaac_lan_heap_watch.exe"),
                        windows(lab),
                        windows(dumps),
                        str(pid),
                    ],
                    stdout=stream,
                    stderr=subprocess.STDOUT,
                )
                heap_watchers.append((role, watcher, stream, path))
                heap_deadline = time.monotonic() + 15
                while f"heap_watch_ready pid={pid}" not in path.read_text(errors="replace"):
                    if watcher.poll() is not None or time.monotonic() >= heap_deadline:
                        raise RuntimeError(
                            f"{role} heap observer failed to initialize: {path.read_text(errors='replace')}"
                        )
                    time.sleep(0.1)
            control(pid, "PostKeys", "{SPACE}")
            if args.menu_start:
                time.sleep(1)
                control(pid, "PostKeys", "{ENTER}")
                time.sleep(1)
                control(pid, "PostKeys", "{ENTER}")
                time.sleep(1)
                if args.progress_fixture:
                    fixture_deadline = time.monotonic() + 25
                    while "LAN_NETWORK PROGRESS_FIXTURE_READY" not in read_log(lab):
                        if time.monotonic() >= fixture_deadline:
                            raise RuntimeError(
                                f"{role}: selected native save did not match the startup fixture"
                            )
                        time.sleep(0.1)
                    print(f"{role}: native progress fixture verified at startup", flush=True)
                    hold.unlink()
            if args.exercise_menu or (args.capture_ui and role == "host"):
                navigate = (
                    menu_control
                    if args.exercise_menu
                    else lambda pid, key: control(pid, "PostKeys", key)
                )
                # Navigate the same visible third item on both versions. The
                # underlying native menu may skip Continue on an empty save.
                for _ in range(4):
                    if menu_state(pid)["selected"] == 2:
                        break
                    navigate(pid, "{DOWN}")
                navigate(pid, "{ENTER}")
                if args.capture_ui:
                    control(pid, "Capture", windows(args.output.resolve() / (role + "-menu.png")))
                if args.exercise_menu:
                    if args.exercise_official and role == "host":
                        # Exercise leaving a LAN lobby before handing control
                        # back to the game's own Online branch.
                        menu_control(pid, "{DOWN}")
                        menu_control(pid, "{ENTER}")
                        menu_control(pid, "{ENTER}")  # create
                        menu_control(pid, "{UP}")
                        menu_control(pid, "{ENTER}")  # last row: leave
                        menu_control(pid, "{ESC}")
                        menu_control(pid, "{UP}")  # modes, official
                        menu_control(pid, "{ENTER}")  # Official is the first choice.
                        time.sleep(0.5)
                        snapshot = menu_state(pid)
                        result["official_entry_state"] = snapshot
                        control(
                            pid, "Capture", windows(args.output.resolve() / "official-online.png")
                        )
                        native = probe_text(lab).rsplit("bootstrap=PASS", 1)[-1]
                        assert "native_online_entry=OFFICIAL" in native
                        entry = native.split("native_online_entry=OFFICIAL", 1)[0]
                        assert (
                            entry.rfind("input_virtual=DISABLED")
                            > entry.rfind("input_virtual=ENABLED")
                            >= 0
                        )
                        assert snapshot["menu"] != 3 or snapshot["dialogs"] > 0, (
                            "Original Online did not open its own menu or dialog"
                        )
                        for _ in range(5):
                            if snapshot["menu"] == 3 and snapshot["dialogs"] == 0:
                                break
                            menu_control(pid, "{ESC}")
                            time.sleep(0.2)
                            snapshot = menu_state(pid)
                        assert snapshot["menu"] == 3 and snapshot["dialogs"] == 0, (
                            "Original Online did not return to the game menu"
                        )
                        menu_control(pid, "{ENTER}")  # Reopen the mode chooser.
                    if has_official_lobby:
                        menu_control(pid, "{DOWN}")  # LAN in the Online mode chooser.
                        menu_control(pid, "{ENTER}")
                    if role != "host":
                        menu_control(pid, "{DOWN}")
                        menu_control(pid, "{ENTER}")
                        # These are also the original mute/fullscreen shortcuts.
                        # The scenario observes text and options while editing.
                        for key in ("M", "F", "{BACKSPACE}", "{BACKSPACE}"):
                            control(pid, "PostKeys", key)
                        for key in "127.0.0.2":
                            control(pid, "PostKeys", key)
                        control(pid, "PostKeys", "{BACKSPACE}")
                        control(pid, "PostKeys", "1")
                        if args.capture_ui:
                            control(pid, "Capture", windows(args.output.resolve() / "chat-ip.png"))
                        menu_control(pid, "{ENTER}")
                        menu_control(pid, "{DOWN}")
                    field_port = peer_port(role)
                    if field_port != 29506:
                        if role == "host":
                            menu_control(pid, "{DOWN}")
                            menu_control(pid, "{DOWN}")
                        menu_control(pid, "{ENTER}")  # port
                        for _ in range(5):
                            control(pid, "PostKeys", "{BACKSPACE}")
                        for key in "65536":
                            control(pid, "PostKeys", key)
                        menu_control(pid, "{ENTER}")  # Invalid value must remain editable.
                        if args.capture_ui:
                            control(
                                pid,
                                "Capture",
                                windows(args.output.resolve() / (role + "-port-invalid.png")),
                            )
                        for _ in range(5):
                            control(pid, "PostKeys", "{BACKSPACE}")
                        for key in "A." + str(field_port):
                            control(pid, "PostKeys", key)
                        if args.capture_ui:
                            control(
                                pid,
                                "Capture",
                                windows(args.output.resolve() / (role + "-port.png")),
                            )
                        menu_control(pid, "{ENTER}")
                        if role == "host":
                            menu_control(pid, "{UP}")
                            menu_control(pid, "{UP}")
                    if role != "host":
                        menu_control(pid, "{DOWN}")  # join, after port row
                    menu_control(pid, "{ENTER}")
                else:
                    control(pid, "PostKeys", "{ESC}")
            expected = "LAN_NETWORK MENU_READY" if args.menu_start else "LAN_NETWORK GAME_STARTED"
            while expected not in read_log(lab):
                errors = [
                    line
                    for line in read_log(lab).splitlines()
                    if "LAN_NETWORK FAILED" in line or "Error in" in line
                ]
                if errors:
                    raise RuntimeError(errors[-1])
                if time.monotonic() >= deadline:
                    raise RuntimeError(f"{role} did not start an isolated run")
                if not args.menu_start:
                    control(pid, "PostKeys", "{ENTER}")
                time.sleep(0.4)
            if args.exercise_menu:
                menu_control(pid, "{DOWN}")
                menu_control(pid, "{ENTER}")  # ready
        if args.exercise_menu:
            pid = processes[0]
            if args.exercise_lobby_chat:
                for peer, shortcut, text in (
                    (pid, "{F8}", "LANLOBBY"),
                    (processes[1], "{CONSOLE}", "LANREPLY"),
                ):
                    for key in (shortcut, *text, "{ENTER}", shortcut):
                        control(peer, "PostKeys", key)
                chat_deadline = time.monotonic() + 10
                while not all("LAN_NETWORK LOBBY_CHAT" in read_log(lab) for lab in labs):
                    if time.monotonic() >= chat_deadline:
                        raise RuntimeError("Lobby chat was not observed on every peer")
                    time.sleep(0.1)
            menu_control(pid, "{DOWN}")
            menu_control(pid, "{DOWN}")
            menu_control(pid, "{ENTER}")  # seed
            for key in "YV039KQF":
                control(pid, "PostKeys", key)
            menu_control(pid, "{ENTER}")
            menu_control(pid, "{DOWN}")  # room rules
            menu_control(pid, "{DOWN}")  # start
            if args.capture_ui:
                control(pid, "Capture", windows(args.output.resolve() / "lobby.png"))
            menu_control(pid, "{ENTER}")  # start through UI
        deadline = time.monotonic() + args.scenario_timeout
        exercised = False
        pause_keys = set()
        focus_cycles = set()
        focus_sets = set()
        recorded = False
        solo_saved, solo_continued, solo_hashes = set(), set(), {}
        release_solo_requests, release_solo_files, release_solo_networks = set(), set(), set()
        next_relay_sample = 0
        while time.monotonic() < deadline:
            if relays and time.monotonic() >= next_relay_sample:
                next_relay_sample = time.monotonic() + 1
                for relay, samples in zip(relays, relay_samples):
                    samples.append(
                        {
                            "utc_ms": int(time.time() * 1000),
                            "downstream_bytes": relay.downstream_bytes,
                            "upstream_bytes": relay.upstream_bytes,
                            "connections": relay.connections,
                            "rate_limit": relay.downstream_bytes_per_second,
                            **relay.settings(),
                        }
                    )
            if relays and args.relay_control:
                relay_settings = json.loads(args.relay_control.read_text())
                for relay in relays:
                    relay.configure(relay_settings, args.latency_ms)
            for role, _, path in process_watchers:
                if path.exists():
                    exit_status = json.loads(path.read_text(encoding="utf-8-sig"))
                    raise RuntimeError(f"Owned {role} game exited: {exit_status}")
            for relay in relays:
                if relay.error:
                    raise RuntimeError("Latency relay: " + relay.error)
            logs = [read_log(lab) for lab in labs]
            if args.release_solo_coordination:
                for lab, role, pid, log in zip(labs, roles, processes, logs):
                    for request in re.finditer(r"LAN_NETWORK SOLO_GUI_REQUEST ([^\r\n]*)", log):
                        fields = dict(word.split("=", 1) for word in request[1].split())
                        if fields.get("role") != role:
                            raise RuntimeError("Solo GUI request named a different owned peer")
                        action = fields.get("action")
                        if action not in {"new-run", "save-exit", "continue", "show-lobby"}:
                            raise RuntimeError("Unknown native solo GUI request")
                        key = (role, action, fields.get("sequence", "0"))
                        if key not in release_solo_requests:
                            release_solo_requests.add(key)
                            release_solo_gui(pid, action)
                    saved = log_path(lab).parent / "gamestate1.dat"
                    if (
                        role not in release_solo_files
                        and any(
                            "LAN_NETWORK SOLO_FILE_READY " in line and f"role={role}" in line
                            for line in log.splitlines()
                        )
                        and saved.is_file()
                        and saved.stat().st_size
                    ):
                        solo_hashes[role] = hashlib.sha256(saved.read_bytes()).hexdigest()
                        shutil.copy2(saved, args.output / f"{role}-solo-before.dat")
                        release_solo_files.add(role)
                        (args.release_solo_coordination / f"solo-file-{role}.ack").write_text(
                            "ready"
                        )
                    if role not in release_solo_networks and any(
                        "LAN_NETWORK SOLO_NETWORK_EXIT " in line and f"role={role}" in line
                        for line in log.splitlines()
                    ):
                        if role not in solo_hashes or not saved.is_file():
                            raise RuntimeError("LAN erased the native solo save")
                        digest = hashlib.sha256(saved.read_bytes()).hexdigest()
                        if digest != solo_hashes[role]:
                            raise RuntimeError("LAN overwrote the native solo save")
                        shutil.copy2(saved, args.output / f"{role}-solo-after.dat")
                        result.setdefault("preserved_solo_sha256", {})[role] = digest
                        release_solo_networks.add(role)
                        (args.release_solo_coordination / f"solo-network-{role}.ack").write_text(
                            "ready"
                        )
            if args.focus_cycle:
                for number, role in re.findall(
                    r"LAN_NETWORK FOCUS_SET_REQUEST (\d+) (host|client)", logs[0]
                ):
                    if number not in focus_sets:
                        control(processes[roles.index(role)], "Focus")
                        focus_sets.add(number)
                        result.setdefault("focus_sets", []).append(
                            {"request": int(number), "role": role}
                        )
                for number in re.findall(r"LAN_NETWORK FOCUS_CYCLE_REQUEST (\d+)", logs[0]):
                    if number not in focus_cycles:
                        for role in ("client", "host", "client"):
                            control(processes[roles.index(role)], "Focus")
                            time.sleep(0.5)
                        focus_cycles.add(number)
                        result.setdefault("focus_cycles", []).append(int(number))
            if args.keyboard_pause:
                for number, role in re.findall(
                    r"LAN_NETWORK KEYBOARD_PAUSE_REQUEST (\d+) (host|client)", logs[0]
                ):
                    if number not in pause_keys:
                        control(processes[roles.index(role)], "Keys", "{ESC}")
                        pause_keys.add(number)
                        result.setdefault("keyboard_pause", []).append(
                            {"request": int(number), "role": role, "key": "Escape"}
                        )
            if args.solo_fixture:
                for lab, role, pid, log in zip(labs, roles, processes, logs):
                    saved_file = log_path(lab).parent / "gamestate1.dat"

                    if role not in solo_saved and "LAN_NETWORK SOLO_READY" in log:
                        release_solo_gui(pid, "save-exit")
                        solo_saved.add(role)
                    if (
                        role not in solo_hashes
                        and "LAN_NETWORK SOLO_FILE_READY" in log
                        and saved_file.exists()
                        and saved_file.stat().st_size > 0
                    ):
                        solo_hashes[role] = hashlib.sha256(saved_file.read_bytes()).hexdigest()
                        shutil.copy2(saved_file, args.output / f"{role}-solo-before.dat")
                    if role not in solo_continued and "LAN_NETWORK SOLO_NETWORK_EXIT" in log:
                        assert role in solo_hashes and saved_file.is_file(), (
                            "LAN erased an existing native solo save"
                        )
                        shutil.copy2(saved_file, args.output / f"{role}-solo-after.dat")
                        assert (
                            hashlib.sha256(saved_file.read_bytes()).hexdigest() == solo_hashes[role]
                        ), "LAN overwrote an existing native solo save"
                        result.setdefault("preserved_solo_sha256", {})[role] = solo_hashes[role]
                        release_solo_gui(pid, "continue")
                        solo_continued.add(role)
            if (
                args.exercise_input
                and not exercised
                and all("ISAAC_LAN READY" in log for log in logs)
            ):
                control(processes[-1], "Keys", "D")
                control(processes[-1], "Keys", "{RIGHT}")
                exercised = True
            errors = [
                line
                for log in logs
                for line in log.splitlines()
                if "LAN_NETWORK FAILED" in line or "Error in" in line or "Caught exception" in line
            ]
            for role, lab in zip(roles, labs):
                native = probe_text(lab).rsplit("bootstrap=PASS", 1)[-1]
                injected = (
                    args.expect_replay_mismatch
                    and role == "client"
                    and "lockstep_replay=START from=0" in native
                    and native.count("Lockstep desync") == 1
                )
                errors.extend(
                    line
                    for line in native.splitlines()
                    if "frontend_error=" in line
                    or "native_exception" in line
                    or "integration_error=_IsaacLanRoomEntered" in line
                    or (
                        args.lockstep
                        and (
                            "Game bridge callback failed" in line
                            or (
                                "Lockstep desync" in line
                                and not (injected and "Lockstep desync tick=30 " in line)
                            )
                        )
                    )
                )
            if errors:
                raise RuntimeError("\n".join(errors))
            if (
                args.watch_floor_hud
                and floor_hud is None
                and all("LAN_NETWORK VISUAL_READY" in log for log in logs)
            ):
                from testing.floor_hud import FloorHudWatch

                floor_hud = FloorHudWatch(processes, roles, args.output)
            if (
                args.record_view is not None
                and not recorded
                and all("LAN_NETWORK VISUAL_READY" in log for log in logs)
            ):
                if args.record_view >= len(processes):
                    raise RuntimeError("Requested visual peer does not exist")
                execute(
                    "powershell.exe",
                    "-NoProfile",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-File",
                    windows(source / "tools/lab_visual_series.ps1"),
                    "-GameProcessId",
                    str(processes[args.record_view]),
                    "-OutputDirectory",
                    windows(args.output.resolve() / "visual-series"),
                    "-Seconds",
                    "6",
                    "-BackgroundCapture",
                    timeout=16,
                )
                recorded = True
            if all(args.completion in log for log in logs):
                if args.watch_floor_hud:
                    assert floor_hud is not None, "Floor HUD observation never started"
                    result["floor_hud"] = floor_hud.finish()
                result["pass"] = True
                if args.check_local_stats:
                    for role, pid, log in zip(roles, processes, logs):
                        local, visible = hud_controllers(log)
                        hud = json.loads(
                            execute(
                                "powershell.exe",
                                "-NoProfile",
                                "-ExecutionPolicy",
                                "Bypass",
                                "-File",
                                windows(source / "tools/lab_hud_state.ps1"),
                                "-GameProcessId",
                                str(pid),
                            )
                        )
                        result.setdefault("local_stats", {})[role] = hud
                        assert hud["primary_controller"] == local, (
                            f"{role}: main pocket/HUD bound to another player"
                        )
                        assert hud["entries"] and all(
                            p["controller"] == local for p in hud["entries"]
                        ), f"{role}: teammate in native StatHUD"
                        assert hud["entries"][0]["column"] == 0, (
                            f"{role}: local stats were left in a teammate column"
                        )
                        assert {p["controller"] for p in hud["players"]} == visible, (
                            f"{role}: native HUD showed the wrong players"
                        )
                        assert all(
                            p["hearts"] > 0 for p in hud["players"] if p["max_hearts"] > 0
                        ), f"{role}: local red heart HUD disappeared"
                        assert all(p["controller"] == local for p in hud["history"]), (
                            f"{role}: teammate in item history"
                        )
                if args.capture_ui:
                    control(
                        processes[0], "Capture", windows(args.output.resolve() / "host-game.png")
                    )
                    control(processes[-1], "Capture", windows(args.output.resolve() / "game.png"))
                break
            time.sleep(0.25)
        if not result["pass"]:
            raise RuntimeError("Network engine synchronization test timed out")
    except Exception as error:
        result["pass"] = False
        result["error"] = str(error)
    finally:
        # A parent watchdog can observe the peer failure after this runner has
        # already begun closing both games. Do not let that second stop signal
        # interrupt owned-process cleanup and strand the surviving peer.
        closing = True
        if floor_hud is not None:
            floor_hud.stop()
        # Only PIDs returned by our own isolated child runner are controlled.
        closed = set()
        for lab, pid in zip(labs, processes):
            try:
                response = execute(
                    "powershell.exe",
                    "-NoProfile",
                    "-ExecutionPolicy",
                    "Bypass",
                    "-File",
                    windows(source / "tools/lab_owned_exit.ps1"),
                    "-GameProcessId",
                    str(pid),
                    "-ExpectedExecutable",
                    windows(lab / "game/isaac-ng.exe"),
                    timeout=60,
                )
                if "forced=1" in response:
                    result.setdefault("close_errors", []).append(
                        f"Owned process {pid} required forced termination"
                    )
                closed.add(pid)
            except Exception as error:
                result.setdefault("close_errors", []).append(str(error))
        for relay in relays:
            relay.close()
        if relays:
            result["relay_profile"] = relays[0].settings()
            if len(relays) > 1:
                result["relay_profiles"] = {
                    role: link.settings() for role, link in zip(roles[1:], relays)
                }
            for i, samples in enumerate(relay_samples):
                name = "relay" if i == 0 else f"relay{i + 1}"
                (args.output / f"{name}-samples.json").write_text(json.dumps(samples, indent=2))
        for role, watcher, path in process_watchers:
            try:
                watcher.wait(timeout=10)
            except subprocess.TimeoutExpired:
                watcher.terminate()
                watcher.wait(timeout=5)
            if path.exists():
                result.setdefault("process_exit", {})[role] = json.loads(
                    path.read_text(encoding="utf-8-sig")
                )
        for role, watcher, stream, path in heap_watchers:
            try:
                watcher.wait(timeout=15)
            except subprocess.TimeoutExpired:
                watcher.terminate()
                try:
                    watcher.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    watcher.kill()
                    watcher.wait(timeout=5)
                result.setdefault("close_errors", []).append(f"{role}: heap watcher did not finish")
            stream.close()
            text = path.read_text(errors="replace")
            exits = re.findall(r"heap_game_exit pid=(\d+) code=([0-9a-fA-F]{8})", text)
            if exits:
                code = int(exits[-1][1], 16)
                result.setdefault("process_exit", {}).setdefault(
                    role,
                    {
                        "pid": int(exits[-1][0]),
                        "exit_code": code,
                        "exit_hex": f"{code:08X}",
                    },
                )
            result.setdefault("heap_watch", {})[role] = {
                "exit_code": watcher.poll(),
                "dump_count": text.count("heap_dump "),
            }
            if watcher.returncode != 0:
                result.setdefault("close_errors", []).append(
                    f"{role}: heap watcher failed ({watcher.returncode})"
                )
        for lab, role in zip(labs, roles):
            out = args.output / role
            out.mkdir(exist_ok=True)
            if (
                (args.native_record_both or args.native_record_view == roles.index(role))
                and len(processes) > roles.index(role)
                and processes[roles.index(role)] in closed
            ):
                (lab / "visual-capture.test").unlink(missing_ok=True)
                try:
                    if (lab / "visual-frames").exists():
                        shutil.move(str(lab / "visual-frames"), out / "frames")
                except Exception as error:
                    result.setdefault("close_errors", []).append(
                        f"{role} recording cleanup: {error}"
                    )
            freeze_probe_logs(
                lab,
                out,
                processes[roles.index(role)] if len(processes) > roles.index(role) else None,
            )
            for path in [log_path(lab)]:
                if path.exists():
                    shutil.copy2(path, out / path.name)
            # Protected runners restore the entire isolated profile afterward.
            # Preserve native diagnostics for this owned PID before that restore.
            if len(processes) > roles.index(role):
                pid = processes[roles.index(role)]
                for dump in (log_path(lab).parent / "crash_dumps").glob(f"*-{pid}-*.dmp"):
                    frozen_dumps = out / "crash_dumps"
                    frozen_dumps.mkdir(exist_ok=True)
                    shutil.copy2(dump, frozen_dumps / dump.name)
            for suffix in ("txt", "csv"):
                for path in (lab / "game").glob("lan-test-digest-*." + suffix):
                    shutil.copy2(path, out / path.name)
        for lab in installed_labs:
            try:
                print(installation(lab, "Uninstall"), flush=True)
            except Exception as error:
                result.setdefault("close_errors", []).append(str(error))
        for lab in labs:
            for fixture in fixtures:
                destination = lab / "game/mods" / fixture.name
                if (destination / ".lan-compat-fixture").is_file():
                    (destination / "disable.it").touch()
            (lab / "game/lan-test-mod-advisory.txt").unlink(missing_ok=True)
        for original, was_disabled in original_mod_states.items():
            if not was_disabled:
                (original / "disable.it").unlink(missing_ok=True)
        finalize_result(result, roles[: len(processes)])
        if args.performance:
            (args.output / "performance-summary.json").write_text(
                json.dumps(summarize_tree(args.output), indent=2) + "\n"
            )
        result["seconds"] = time.monotonic() - started
        (args.output / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result, indent=2))
    raise SystemExit(0 if result["pass"] and not result.get("close_errors") else 1)


if __name__ == "__main__":
    main()
