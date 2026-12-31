"""Correlate the relay's offered traffic with the game updates observed by each player."""

import math
import re
from statistics import median

from datagram_relay import DATAGRAM_HEADER, IPV4_UDP_HEADERS
from testing.delivery import (
    bandwidth_readings,
    distribution,
    presentation_readings,
    time_weighted_age,
)

TICKS_PER_SECOND = 30
PROJECTILES = 96
FAMILIARS_PER_PLAYER = 3
# Allow natural removals during an update, but reject a different room's incidental bullets.
MIN_PROJECTILE_FRACTION = 0.9
BYTES_PER_KBIT = 1000 // 8
# A new relay profile is polled by the runner and then by the engine.
# Exclude both polls, queue drainage and the last partial second.
SETTLE_SECONDS = 2
END_MARGIN = 0.5


def plan(steps):
    result = []
    finish = 0
    for kind, seconds, host, guests in steps:
        seconds, host, guests = int(seconds), int(host), int(guests)
        if kind not in ("idle", "action", "stress") or seconds < 6 or min(host, guests) < 0:
            raise ValueError("Use idle, action or stress for >=6 seconds and nonnegative kbps")
        finish += seconds * TICKS_PER_SECOND
        result.append(dict(kind=kind, finish=finish, host_kbps=host, guests_kbps=guests))
    return result


def profile(step):
    return {
        "ipv4_link": True,
        "downstream_bytes_per_second": step.get("host_kbps", 0) * BYTES_PER_KBIT,
        "upstream_bytes_per_second": step.get("guests_kbps", 0) * BYTES_PER_KBIT,
    }


def verify_limits(samples, stages):
    """Require the relay itself to have observed the requested limits in order."""
    remaining = iter(samples)
    for step in stages:
        expected = profile(step)
        if not any(expected.items() <= sample.items() for sample in remaining):
            raise ValueError(f"Unconfirmed relay limits: {expected}")


def verify_link(profile, samples):
    if max((s["connections"] for s in samples), default=0) != 1 or not any(
        s["connections"] == 1 and profile.items() <= s.items() for s in samples
    ):
        raise ValueError("Missing evidence of a single impaired guest per link")


def traffic(path, boundaries):
    """Read the recording once. Its timestamps share the monitor's monotonic clock."""
    windows = []
    for start, stop in zip(boundaries, boundaries[1:]):
        seconds = math.floor(stop - start - SETTLE_SECONDS - END_MARGIN)
        if seconds < 1:
            raise ValueError("Incomplete relay window")
        windows.append((start + SETTLE_SECONDS, [[0, 0] for _ in range(seconds)]))
    index = 0
    with path.open("rb") as stream:
        while header := stream.read(DATAGRAM_HEADER.size):
            if len(header) != DATAGRAM_HEADER.size:
                raise ValueError("Truncated relay header")
            timestamp, direction, length = DATAGRAM_HEADER.unpack(header)
            if direction > 1 or len(stream.read(length)) != length:
                raise ValueError("Invalid relay datagram")
            while index < len(windows):
                start, buckets = windows[index]
                second = math.floor(timestamp - start)
                if second < len(buckets):
                    if second >= 0:
                        buckets[second][direction] += length + IPV4_UDP_HEADERS
                    break
                index += 1
    result = []
    for _, buckets in windows:
        if not all(sum(column) for column in zip(*buckets)):
            raise ValueError("Missing bidirectional traffic")
        result.append(
            {
                name: distribution(pair[direction] / BYTES_PER_KBIT for pair in buckets)
                for direction, name in enumerate(("guests_offered_kbps", "host_offered_kbps"))
            }
        )
    return result


def _marks(text):
    # Same-machine monotonic timestamps only. Existing millisecond readings
    # continue to drive the relay blackout and update-gap measurements.
    return {
        int(tick): (int(begin), int(end), int(decoded))
        for tick, begin, end, decoded in re.findall(
            r"BW_STATE tick=(\d+) ms=\d+ begin_us=(\d+) end_us=(\d+) decoded_us=(\d+)", text
        )
    }


def _pipeline(host, guest, start, end):
    samples = []
    missing = 0
    for tick, (apply, applied, decoded) in guest.items():
        if not start <= tick < end:
            continue
        capture, _, _ = host.get(tick, (0, 0, 0))
        if not 0 < capture <= decoded <= apply <= applied:
            missing += 1
            continue
        samples.append((decoded - capture, apply - decoded, applied - apply, applied - capture))
    if not guest:
        return {}
    # The periodic skip counter starts after the load settles. Compare the
    # actual tick sets to include both edges of a phase, even its first view.
    host_ticks = {tick for tick in host if start <= tick < end}
    names = ("capture_to_decode_ms", "apply_wait_ms", "apply_ms", "capture_to_apply_ms")
    return {
        "pipeline": {
            "host_ticks": len(host_ticks),
            "unobserved_host_ticks": len(host_ticks.difference(guest)),
            "unmatched_ticks": missing,
            **{
                name: distribution(row[i] / 1000 for row in samples)
                for i, name in enumerate(names)
                if samples
            },
        }
    }


def _ages(host, samples):
    """Samples belong to one stage. No missing tick may bridge a gap."""
    ages, intervals = [], []
    for i, (tick, at) in enumerate(samples):
        if tick not in host or host[tick] > at:
            continue
        age = at - host[tick]
        ages.append(age)
        if i + 1 < len(samples):
            duration = samples[i + 1][1] - at
            if duration > 0:
                intervals.append((age, duration))
    unmatched = len(samples) - len(ages)
    return {
        "arrival_age_ms": distribution(ages),
        "view_age_ms": time_weighted_age(intervals) if intervals and not unmatched else None,
        "unmatched_ticks": unmatched,
    }


def motion_updates(host_log, guest_log, stages):
    """Count distinct advances the renderer can use, independent of world ACKs."""
    events = presentation_readings(guest_log)
    # Legacy logs do not distinguish rendering from applying a view.
    host = dict(bandwidth_readings(host_log)) if "BW_DISPLAY " in guest_log else None
    start = 0
    for stage in stages:
        end = stage["finish"]
        samples = [event for event in events if start <= event[0] < end]
        if len(samples) < 2:
            raise ValueError("Insufficient presentation samples")
        gaps = [b[1] - a[1] for a, b in zip(samples, samples[1:])]
        yield {
            "updates_per_second": round(len(gaps) * 1000 / sum(gaps), 2),
            "motion_samples": sum(hint for _, _, hint, _ in samples),
            "projectile_updates": sum(shots for _, _, _, shots in samples),
            "update_gap_ms": distribution(gaps),
            **(_ages(host, [(tick, at) for tick, at, _, _ in samples]) if host else {}),
        }
        start = end


def arrival_ages(host_log, guest_log, stages):
    """Measure the age of each verified tick, including the start of a load spike."""
    host = dict(bandwidth_readings(host_log))
    guest = bandwidth_readings(guest_log)
    capture, applied = _marks(host_log), _marks(guest_log)
    start = 0
    for stage in stages:
        end = stage["finish"]
        yield {
            **_ages(host, [(tick, at) for tick, at in guest if start <= tick < end]),
            **_pipeline(capture, applied, start, end),
        }
        start = end


def observations(text, stages, *, split=False):
    """Count distinct verified ticks: a state replica can jump over unsent views."""
    groups = [[] for _ in stages]
    for line in text.splitlines():
        if "LAN_NETWORK BW phase=" not in line:
            continue
        sample = {key: int(value) for key, value in re.findall(r"(\w+)=(-?\d+)", line)}
        if 1 <= sample["phase"] <= len(groups):
            groups[sample["phase"] - 1].append(sample)
    result = []
    for step, samples in zip(stages, groups):
        if not samples:
            raise ValueError("Missing native phase")
        samples = [s for s in samples if s["ms"] >= samples[0]["ms"] + SETTLE_SECONDS * 1000]
        if len(samples) < 2 or samples[-1]["ms"] <= samples[0]["ms"]:
            raise ValueError("Incomplete native measurements")
        a, b = samples[0], samples[-1]
        duration = (b["ms"] - a["ms"]) / 1000
        for earlier, later in zip(samples, samples[1:]):
            if later["ms"] <= earlier["ms"] or later["tick"] < earlier["tick"]:
                raise ValueError("Non-monotonic native measurements")
        shots = median(s["shots"] for s in samples)
        if step["kind"] == "stress" and shots < PROJECTILES * MIN_PROJECTILE_FRACTION:
            raise ValueError("Projectile workload did not reach this player")
        if step["kind"] != "idle" and not any(s["tears"] for s in samples):
            raise ValueError("Missing player fire")
        result.append(
            dict(
                ticks_per_second=round((b["tick"] - a["tick"]) / duration, 2),
                updates_per_second=round((b["updates"] - a["updates"]) / duration, 2),
                skipped_ticks=b["skips"] - a["skips"],
                max_gap_ms=max(s["gap"] for s in samples[1:]),
                ping_ms=distribution(s["ping"] for s in samples if s["ping"] >= 0),
                median_projectiles=shots,
            )
        )
        if split:
            rooms = {s.get("room") for s in samples}
            if len(rooms) != 1 or None in rooms:
                raise ValueError("Missing or changing split-party room")
            result[-1].update(
                room=rooms.pop(), median_familiars=median(s.get("familiars", 0) for s in samples)
            )
    return result


def verify_split(peers):
    rooms = {}
    for peer in peers.values():
        rooms.setdefault(peer["room"], []).append(peer["median_familiars"])
    if len(rooms) != 2 or any(len(group) < len(peers) // 2 for group in rooms.values()):
        raise ValueError("Expected two balanced occupied rooms")
    for group in rooms.values():
        if min(group) < FAMILIARS_PER_PLAYER * len(group):
            raise ValueError("Missing familiar workload in a split room")


def capture_cost(summary):
    runs = [
        s["costs"]["capture"]
        for path, s in summary.items()
        if path.replace("\\", "/").startswith("host/") and "capture" in s["costs"]
    ]
    if len(runs) != 1 or not runs[0]["count"]:
        raise ValueError("Missing or ambiguous host capture measurements")
    return runs[0]
