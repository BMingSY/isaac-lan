"""Measure same-machine view freshness from the weak-network fixture."""

from bisect import bisect_left
import json
import math
import re

from testing.relay_clock import relay_time

TICK_WRAP = 1 << 32
TICK_RESOLUTION_MS = 16


def distribution(values):
    ordered = sorted(values)
    if not ordered or any(not math.isfinite(value) or value < 0 for value in ordered):
        raise ValueError("Missing or invalid delivery measurements")
    return {
        "samples": len(ordered),
        "mean": round(sum(ordered) / len(ordered), 3),
        "p95": round(ordered[math.ceil(len(ordered) * 0.95) - 1], 3),
        "p99": round(ordered[math.ceil(len(ordered) * 0.99) - 1], 3),
        "max": round(ordered[-1], 3),
    }


def validate_delivery_limits(limits):
    metrics = {"arrival_age_ms", "update_gap_ms", "view_age_ms"}
    statistics = {"mean", "p95", "p99", "max"}
    if not limits or set(limits) != metrics:
        raise ValueError("Delivery limits must cover arrival age, update gaps and view age")
    for metric, bounds in limits.items():
        if not bounds or not set(bounds) <= statistics:
            raise ValueError("Invalid delivery limit statistic")
        for statistic, bound in bounds.items():
            if type(bound) not in (int, float) or not math.isfinite(bound) or bound <= 0:
                raise ValueError("Invalid delivery limit")


def assess_delivery(result, limits):
    """Apply explicit scenario budgets; successful recovery alone is insufficient."""
    validate_delivery_limits(limits)
    failures = []
    for metric, bounds in limits.items():
        for statistic, bound in bounds.items():
            value = result[metric][statistic]
            if not math.isfinite(value) or value < 0:
                raise ValueError("Invalid delivery measurement")
            if value > bound:
                failures.append(
                    {"metric": metric, "statistic": statistic, "actual": value, "limit": bound}
                )
    return {"passed": not failures, "limits": limits, "failures": failures}


def time_weighted_age(intervals):
    """Age keeps increasing between arrivals; skipped updates cannot hide gaps."""
    if not intervals or any(age < 0 or duration <= 0 for age, duration in intervals):
        raise ValueError("Missing or invalid delivery intervals")
    elapsed = sum(duration for _, duration in intervals)
    maximum = max(age + duration for age, duration in intervals)

    def percentile(fraction):
        low, high = 0, maximum
        for _ in range(40):
            middle = (low + high) / 2
            below = sum(min(duration, max(0, middle - age)) for age, duration in intervals)
            if below < elapsed * fraction:
                low = middle
            else:
                high = middle
        return round(high, 3)

    return {
        "duration_ms": elapsed,
        "mean": round(
            sum(age * duration + duration * duration / 2 for age, duration in intervals) / elapsed,
            3,
        ),
        "p95": percentile(0.95),
        "p99": percentile(0.99),
        "max": round(maximum, 3),
    }


def update_gaps(readings):
    gaps = [b[1] - a[1] for a, b in zip(readings, readings[1:])]
    return {"update_gap_ms": distribution(gaps), "gaps_over_250ms": sum(gap > 250 for gap in gaps)}


def analyze_delivery(host_log, client_log, *, minimum_samples=100, relay=None, anchor=None):
    sources = {}
    for tick, timestamp in re.findall(r"WEAK_NET VIEW tick=(\d+) ms=([\d.]+)", host_log):
        tick, timestamp = int(tick), float(timestamp)
        if tick in sources and sources[tick] != timestamp:
            raise ValueError("Conflicting source timestamps for one view")
        sources[tick] = timestamp
    applied = [
        (int(tick), float(timestamp))
        for tick, timestamp in re.findall(r"WEAK_NET APPLY tick=(\d+) ms=([\d.]+)", client_log)
    ]
    applied = [(tick, timestamp) for tick, timestamp in applied if tick >= 60]
    if len(applied) < minimum_samples:
        raise ValueError("Incomplete delivery evidence")
    if any(b[0] <= a[0] or b[1] < a[1] for a, b in zip(applied, applied[1:])):
        raise ValueError("Non-monotonic applied state evidence")
    if any(tick not in sources for tick, _ in applied):
        raise ValueError("Applied state lacks a source timestamp")
    ages = [timestamp - sources[tick] for tick, timestamp in applied]
    gaps = [b[1] - a[1] for a, b in zip(applied, applied[1:])]
    # GetTickCount64 can round two consecutive 60 Hz commits to the
    # same instant. They still count as deliveries but add no display time.
    result = {
        "received_states": len(applied),
        "arrival_age_ms": distribution(ages),
        **update_gaps(applied),
        "view_age_ms": time_weighted_age([(age, dt) for age, dt in zip(ages, gaps) if dt]),
    }
    if relay and relay.get("stall_ms"):
        if not anchor or not relay.get("resume_times"):
            raise ValueError("Missing relay stall timing evidence")
        resumes, errors = _resumes(sources[applied[0][0]], relay["resume_times"], anchor)
        result.update(_outside_stalls(applied, resumes, errors, relay["stall_ms"]))
        result.update(_recovery(sorted(sources.items()), applied, resumes, errors))
    return result


def delivery_costs(engine):
    """Aggregate nonoverlapping profiler windows by sample count, not by window."""
    stages = {
        "host": ("world.send_wait", "world.receipt_rtt"),
        "client": ("world.apply_wait", "apply"),
    }
    report = {}
    for role, names in stages.items():
        totals = {name: [0, 0.0, 0.0] for name in names}
        for path in (engine / role / "logs").rglob("performance.jsonl"):
            for line in path.read_text(encoding="utf-8").splitlines():
                costs = json.loads(line)["costs"]
                for name, total in totals.items():
                    if name in costs:
                        value = costs[name]
                        total[0] += value["count"]
                        total[1] += value["count"] * value["mean_ms"]
                        total[2] = max(total[2], value["max_ms"])
        for name, (count, total_ms, peak) in totals.items():
            if count:
                report[name] = dict(samples=count, mean_ms=round(total_ms / count, 4), max_ms=peak)
    missing = {name for names in stages.values() for name in names} - report.keys()
    if missing:
        raise ValueError("Missing performance samples for " + ", ".join(sorted(missing)))
    return report


def windows_clock():
    """Pair the Windows tick counter with the relay's monotonic clock."""
    import subprocess

    # Windows PowerShell exposes the low 32 bits of GetTickCount64. Take the
    # shortest of several round trips, excluding process startup and JIT work.
    command = '[Console]::WriteLine("ready"); while ([Console]::ReadLine() -eq "sample") { [Console]::WriteLine([Environment]::TickCount) }'
    with subprocess.Popen(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", command],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    ) as process:
        if process.stdout.readline().strip() != "ready":
            raise RuntimeError("Cannot synchronize measurement clocks")
        samples = []
        for _ in range(8):
            start = relay_time()
            process.stdin.write("sample\n")
            process.stdin.flush()
            tick = int(process.stdout.readline()) % TICK_WRAP
            end = relay_time()
            samples.append((end - start, (start + end) / 2, tick))
        process.stdin.close()
    return min(samples)


def check_clock(report, end):
    """Reject cross-clock stall attribution when the two clocks diverged."""
    report["clock_anchor_end"] = end
    start_rtt, start_relay, start_tick = report["clock_anchor"]
    end_rtt, end_relay, end_tick = end
    # Both ticks round down. Their difference is uncertain by one timer
    # quantum, plus half of each synchronization round trip.
    tolerance = TICK_RESOLUTION_MS + math.ceil((start_rtt + end_rtt) * 500)
    elapsed = (end_relay - start_relay) * 1000
    drift = (end_tick - start_tick) % TICK_WRAP - elapsed
    report["clock_drift_ms"] = round(drift, 3)
    if abs(drift) > tolerance:
        raise ValueError(
            f"Windows and relay clock drift {drift:.1f} ms exceeds {tolerance} ms. "
            "Repeat the measurement before attributing stalls."
        )


def bandwidth_readings(text):
    values = [
        (int(tick), int(ms))
        for tick, ms in re.findall(r"BW_STATE tick=(\d+) ms=(\d+)", text)
        if int(tick) >= 60
    ]
    if len(values) < 2 or any(b[0] <= a[0] or b[1] < a[1] for a, b in zip(values, values[1:])):
        raise ValueError("Incomplete or unordered bandwidth views")
    return values


def presentation_readings(guest_log):
    """Monotonic latest-world or motion samples, one per display timestamp."""
    events = []
    greatest = -1
    # Older recordings have only applied states and optionally motion samples.
    # Never mix those timestamps with the render callback in a new recording.
    displayed = "BW_DISPLAY " in guest_log
    pattern = (
        r"BW_DISPLAY tick=(\d+) ms=(\d+) motion=([01]) shots=(\d+)"
        if displayed
        else r"BW_(STATE|MOTION) tick=(\d+) ms=(\d+)(?: shots=(\d+))?"
    )
    for match in re.finditer(pattern, guest_log):
        if displayed:
            tick, at, source, shots = match.groups()
            motion = source == "1"
        else:
            name, tick, at, shots = match.groups()
            motion = name == "MOTION"
        tick, at = int(tick), int(at)
        if tick < 60 or tick <= greatest:
            continue
        greatest = tick
        if events and at < events[-1][1]:
            raise ValueError("Non-monotonic presentation time")
        # Several updates in one rendering interval do not show extra frames.
        if events and at == events[-1][1]:
            events.pop()
        events.append((tick, at, motion, int(shots or 0)))
    return events


def _recovery(host, guest, resumes, errors):
    """Wait for the first *new* verified tick, ignoring any queued old views."""
    samples, following, second = [], [], []
    for resumed in resumes:
        if resumed < max(host[0][1], guest[0][1]) or resumed + 500 > min(host[-1][1], guest[-1][1]):
            continue
        first = next((n for n, ms in host if ms >= resumed + errors), None)
        index = next(
            (i for i, (n, _) in enumerate(guest) if first is not None and n >= first), None
        )
        if index is None:
            raise ValueError("No fresh view after the relay resumed")
        applied = guest[index][1]
        samples.append(applied - resumed)
        # Keep the original first-view denominator even when the log ends
        # before another application. A missing follow-up is not a zero gap.
        if index + 1 < len(guest):
            following.append(guest[index + 1][1] - applied)
            second.append(guest[index + 1][1] - resumed)
    return {
        "first_fresh_view_ms": distribution(samples) if samples else None,
        "second_fresh_view_ms": distribution(second) if second else None,
        "follow_up_gap_ms": distribution(following) if following else None,
        "follow_up_over_100ms": sum(gap > 100 for gap in following),
    }


def mixed_delivery(host_log, guest_log, resume_times, anchor, *, stall_ms=None, burst_ends=()):
    host, guest = bandwidth_readings(host_log), bandwidth_readings(guest_log)
    shown = [(tick, at) for tick, at, _, _ in presentation_readings(guest_log)]
    resumes, errors = _resumes(host[0][1], resume_times, anchor)
    report = {
        "clock_uncertainty_ms": errors,
        **_recovery(host, guest, resumes, errors),
        **update_gaps(guest),
        "presentation": {
            "render_callback": "BW_DISPLAY " in guest_log,
            **update_gaps(shown),
        },
    }
    if stall_ms != 0 and not report["first_fresh_view_ms"]:
        raise ValueError("No complete recovery window in the mixed run")
    if stall_ms is not None:
        report.update(_outside_stalls(guest, resumes, errors, stall_ms))
        report["presentation"].update(_outside_stalls(shown, resumes, errors, stall_ms))
    if resumes:
        report["presentation_recovery"] = _recovery(host, shown, resumes, errors)
    if burst_ends:
        ends, errors = _resumes(host[0][1], burst_ends, anchor)
        report["burst_recovery"] = {
            "runs": len(ends),
            "world": _recovery(host, guest, ends, errors),
            "presentation": _recovery(host, shown, ends, errors),
        }
    return report


def _resumes(first, resume_times, anchor):
    rtt, relay, tick = anchor
    tick += round((first - tick) / TICK_WRAP) * TICK_WRAP
    # GetTickCount is quantized to the Windows timer resolution. Round the
    # boundary upwards before matching so a previous tick cannot claim recovery.
    errors = TICK_RESOLUTION_MS + math.ceil(rtt * 500)
    resumes = sorted(tick + (stamp - relay) * 1000 for stamp in resume_times)
    return resumes, errors


def _outside_stalls(guest, resumes, errors, stall_ms):
    report = {"clock_uncertainty_ms": errors}
    # Only the impaired peer traverses the relay. Exclude even partial
    # overlaps and both uncertain clock boundaries. Random loss still applies.
    outside = []
    for (before, start), (after, end) in zip(guest, guest[1:]):
        i = bisect_left(resumes, start - errors)
        if i == len(resumes) or resumes[i] - stall_ms > end + errors:
            outside.append((end - start, before, after))
    report["outside_stall_gap_ms"] = None
    report["outside_stall_over_250ms"] = sum(gap[0] > 250 for gap in outside)
    if outside:
        _, first, last = max(outside, key=lambda gap: gap[0])
        report["outside_stall_gap_ms"] = distribution(gap[0] for gap in outside)
        report["longest_outside_stall"] = {"from_tick": first, "to_tick": last}
    return report
