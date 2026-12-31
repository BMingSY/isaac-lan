"""Shared analysis of native input-to-preview and movement samples."""

import csv
import json
import math
from pathlib import Path

from testing.delivery import distribution

MAX_CORRECTION_SPEED = 120
TIMESTAMP_RESOLUTION_SECONDS = 0.001
MAX_RELEASE_EXCESS = 2
CORRECTION_WINDOW_MS = 100


def response_profile(weak_network):
    if not weak_network:
        return {"delay_ms": 10}
    # Measure interactive control separately from bandwidth and outage recovery.
    fixture = Path(__file__).resolve().parents[2] / "tests/fixtures/udp_weak_network.json"
    weak = json.loads(fixture.read_text())
    return {
        key: weak[key] for key in ("delay_ms", "jitter_ms", "loss_percent", "duplicate_percent")
    }


def measure(path):
    lines = path.read_text(errors="replace").splitlines()
    marker = "LAN_NETWORK INPUT_RESPONSE_CSV "
    logged = [line.split(marker, 1)[1] for line in lines if marker in line]
    records = list(csv.DictReader(logged or lines))
    if records and any(value is None for value in records[-1].values()):
        records.pop()
    rows = [{k: float(v) for k, v in row.items()} for row in records]
    rows = [row for row in rows if 80 <= row["tick"] < 490]
    assert len(rows) > 500, "Insufficient native render samples"
    mismatched = 0
    unsent = 0
    send_delays = []
    delays = []
    transition_steps = []
    movement_delays = []
    releases = []
    acceleration_transitions = 0
    acceleration_responses = 0
    correction_speeds, release_excess = [], []
    release_correction, reversal_correction, reversal_drift = [], [], []
    injected_preview, turn_movement = [], []
    injected_movement, release_distance, turn_distance = [], [], []
    reversals = 0
    has_injection = "injected_ms" in rows[0]
    assert ("edge" in rows[0]) == has_injection, "Incomplete injected input columns"
    for i, row in enumerate(rows):
        raw = (row["raw_x"], row["raw_y"])
        preview = (row["preview_x"], row["preview_y"])
        mismatched += raw != preview
        unsent += raw != (row["sent_x"], row["sent_y"])
        if not i:
            continue
        previous = rows[i - 1]
        dt = max(0, row["time"] - previous["time"])
        # The prediction step precedes the post-render observer. A long render
        # can compress the next callback interval without shortening that step.
        # Only archived logs need the millisecond timestamp approximation.
        if "correction_dt" in row:
            step_dt = row["correction_dt"]
            assert 0 <= step_dt <= 0.05, "Invalid prediction interval"
            assert step_dt or row["correction_step"] == 0, "Correction without a prediction step"
        else:
            step_dt = dt + TIMESTAMP_RESOLUTION_SECONDS if dt else 0
        if "correction_step" in row and step_dt > 0:
            correction_speeds.append(row["correction_step"] / step_dt)
        old = previous["raw_x"], previous["raw_y"]
        if has_injection:
            assert row["edge"] - previous["edge"] == int(raw != old), "Missing injected input edge"
        if raw == old:
            continue
        if has_injection:
            assert (
                round(previous["time"] * 1000) <= row["injected_ms"] <= round(row["time"] * 1000)
            ), "Injected input timestamp outside its render interval"
        for later in rows[i : i + 5]:
            if (later["sent_x"], later["sent_y"]) == raw:
                send_delays.append((later["time"] - row["time"]) * 1000)
                break
        else:
            send_delays.append(math.inf)
        if "after_vx" in row and row["time"] > previous["time"]:
            acceleration_transitions += 1
            change_x, change_y = raw[0] - previous["raw_x"], raw[1] - previous["raw_y"]
            # confirm() can set the step-entry velocity to an older authority
            # sample. Compare completed render predictions across the input
            # transition, not authority velocity against replayed velocity.
            response = (row["after_vx"] - previous["after_vx"]) * change_x + (
                row["after_vy"] - previous["after_vy"]
            ) * change_y
            acceleration_responses += response > 0.01
        for later in rows[i : i + 5]:
            if (later["preview_x"], later["preview_y"]) == raw:
                delays.append((later["time"] - row["time"]) * 1000)
                if has_injection:
                    latency = round(later["time"] * 1000) - row["injected_ms"]
                    assert latency >= 0, "Preview precedes the injected input"
                    injected_preview.append(latency)
                break
        else:
            delays.append(math.inf)
            if has_injection:
                injected_preview.append(math.inf)
        dx, dy = row["x"] - previous["x"], row["y"] - previous["y"]
        reversal = has_injection and old[0] * raw[0] + old[1] * raw[1] < 0
        if has_injection and "correction_step" in row and (reversal or raw == (0, 0)):
            distance = 0
            for later in rows[i:]:
                elapsed = round(later["time"] * 1000) - row["injected_ms"]
                if later["edge"] != row["edge"] or elapsed >= CORRECTION_WINDOW_MS:
                    break
                distance += later["correction_step"]
            (turn_distance if reversal else release_distance).append(distance)
        if raw != (0, 0):
            transition_steps.append(dx * raw[0] + dy * raw[1])
            reversals += int(reversal)
            if reversal and "correction_step" in row:
                reversal_correction.append(row["correction_step"])
            movement_delay = math.inf
            # Keep the historical five-sample movement metric. An injected reversal
            # can coast for longer, up to the next change of direction.
            for j in range(i, len(rows) if has_injection else min(i + 5, len(rows))):
                a, b = rows[j - 1], rows[j]
                if has_injection and b["edge"] != row["edge"]:
                    break
                if reversal:
                    # Travel along the old heading between the injected edge
                    # and the first visible reversal, excluding lateral motion.
                    drift = (b["x"] - previous["x"]) * old[0] + (b["y"] - previous["y"]) * old[1]
                    reversal_drift.append(max(0.0, drift / math.hypot(*old)))
                if (b["x"] - a["x"]) * raw[0] + (b["y"] - a["y"]) * raw[1] > 0.1:
                    if j < i + 5:
                        movement_delay = (b["time"] - row["time"]) * 1000
                    if has_injection:
                        injected_movement.append(round(b["time"] * 1000) - row["injected_ms"])
                        if reversal:
                            turn_movement.append(injected_movement[-1])
                    break
            movement_delays.append(movement_delay)
        else:
            releases.append(math.hypot(dx, dy))
            if "correction_step" in row:
                release_correction.append(row["correction_step"])
            if "after_vx" in previous and "correction_step" in row:
                coasting = math.hypot(previous["after_vx"], previous["after_vy"]) * step_dt
                release_excess.append(
                    max(0, math.hypot(dx, dy) - coasting - row["correction_step"])
                )
    assert len(delays) >= 30, "Start/turn/release changes not exercised"
    injection = {}
    if has_injection:
        assert injected_preview and reversals and releases, "Turns and releases are required"
        injection = {
            "injected_edges": len(injected_preview),
            "injection_to_movement_ms": distribution(injected_movement)
            if injected_movement
            else None,
            "missed_movement_edges": len(transition_steps) - len(injected_movement),
            "release_correction_distance": distribution(release_distance)
            if release_distance
            else None,
            "reversal_correction_distance": distribution(turn_distance) if turn_distance else None,
            "correction_window_ms": CORRECTION_WINDOW_MS,
            "injection_to_preview_p95_ms": sorted(injected_preview)[
                math.ceil(len(injected_preview) * 0.95) - 1
            ],
            "injection_to_preview_max_ms": max(injected_preview),
            "reversals": reversals,
            "max_reversal_drift": max(reversal_drift, default=None),
            "max_reversal_correction_step": max(reversal_correction, default=None),
            "reversals_with_visible_movement": len(turn_movement),
            "max_injection_to_reversed_movement_ms": max(turn_movement, default=None),
            "releases": len(releases),
        }
    errors = [r["replay_error"] for r in rows if r.get("replay_error", -1) >= 0]
    return {
        **injection,
        "replay_error": distribution(errors) if errors else None,
        "render_samples": len(rows),
        "transitions": len(delays),
        "frames_with_unsent_input": unsent,
        "max_input_to_send_ms": max(send_delays),
        "mean_input_to_send_ms": sum(send_delays) / len(send_delays),
        "input_samples_per_render": (rows[-1]["capture"] - rows[0]["capture"]) / (len(rows) - 1),
        "preview_mismatched_frames": mismatched,
        "max_input_to_preview_ms": max(delays),
        "mean_input_to_preview_ms": sum(delays) / len(delays),
        "movement_transitions": len(transition_steps),
        "acceleration_transitions": acceleration_transitions,
        "acceleration_transitions_responding_same_frame": acceleration_responses,
        "movement_transitions_responding_same_frame": sum(step > 0.1 for step in transition_steps),
        "max_input_to_movement_ms": max(movement_delays),
        "mean_input_to_movement_ms": sum(movement_delays) / len(movement_delays),
        "mean_release_frame_displacement": sum(releases) / len(releases),
        "max_release_frame_displacement": max(releases),
        "max_release_correction_step": max(release_correction, default=None),
        "correction_samples": len(correction_speeds),
        "max_correction_speed": max(correction_speeds, default=math.inf),
        "max_release_excess": max(release_excess, default=math.inf),
    }


def passed(result, input_hz=60):
    return (
        result["preview_mismatched_frames"] == 0
        and result["max_input_to_preview_ms"] == 0
        and result["max_input_to_send_ms"] <= (34 if input_hz == 30 else 0)
        and abs(result["input_samples_per_render"] - input_hz / 60) <= 0.05
        and result.get("reversals_with_visible_movement") == result.get("reversals")
        and result["acceleration_transitions"] >= 30
        and result["acceleration_transitions_responding_same_frame"]
        >= 0.9 * result["acceleration_transitions"]
        and result["correction_samples"] > 500
        and result["max_correction_speed"] <= MAX_CORRECTION_SPEED + 0.01
        and result["max_release_excess"] <= MAX_RELEASE_EXCESS
    )
