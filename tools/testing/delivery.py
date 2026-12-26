"""Measure same-machine view freshness from the weak-network fixture."""

from bisect import bisect_left
import math
import re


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


def analyze_delivery(host_log, client_log, *, minimum_samples=100):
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
    if any(b[0] <= a[0] or b[1] <= a[1] for a, b in zip(applied, applied[1:])):
        raise ValueError("Non-monotonic applied state evidence")
    if any(tick not in sources for tick, _ in applied):
        raise ValueError("Applied state lacks a source timestamp")
    ages = [timestamp - sources[tick] for tick, timestamp in applied]
    gaps = [b[1] - a[1] for a, b in zip(applied, applied[1:])]
    return {
        "received_states": len(applied),
        "arrival_age_ms": distribution(ages),
        **update_gaps(applied),
        "view_age_ms": time_weighted_age(list(zip(ages, gaps))),
    }


def windows_clock():
    """Pair the Windows tick counter with the relay's monotonic clock."""
    import subprocess
    import time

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
            start = time.monotonic()
            process.stdin.write("sample\n")
            process.stdin.flush()
            tick = int(process.stdout.readline()) % (1 << 32)
            end = time.monotonic()
            samples.append((end - start, (start + end) / 2, tick))
        process.stdin.close()
    return min(samples)


def bandwidth_readings(text):
    values = [
        (int(tick), int(ms))
        for tick, ms in re.findall(r"BW_STATE tick=(\d+) ms=(\d+)", text)
        if int(tick) >= 60
    ]
    if len(values) < 2 or any(b[0] <= a[0] or b[1] < a[1] for a, b in zip(values, values[1:])):
        raise ValueError("Incomplete or unordered bandwidth views")
    return values


def mixed_delivery(host_log, guest_log, resume_times, anchor, *, stall_ms=None):
    """Wait for the first *new* verified tick, ignoring any queued old views."""
    host, guest = bandwidth_readings(host_log), bandwidth_readings(guest_log)
    rtt, relay, tick = anchor
    wrap = 1 << 32
    tick += round((host[0][1] - tick) / wrap) * wrap
    # GetTickCount is quantized to the Windows timer resolution. Round the
    # boundary upwards before matching so a previous tick cannot claim recovery.
    errors = 16 + math.ceil(rtt * 500)
    samples = []
    resumes = sorted(tick + (stamp - relay) * 1000 for stamp in resume_times)
    for resumed in resumes:
        if resumed < max(host[0][1], guest[0][1]) or resumed + 500 > min(host[-1][1], guest[-1][1]):
            continue
        first = next((n for n, ms in host if ms >= resumed + errors), None)
        applied = next((ms for n, ms in guest if first is not None and n >= first), None)
        if applied is None:
            raise ValueError("No fresh view after the relay resumed")
        samples.append(applied - resumed)
    report = {
        "clock_uncertainty_ms": errors,
        "first_fresh_view_ms": distribution(samples),
        **update_gaps(guest),
    }
    if stall_ms is not None:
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
