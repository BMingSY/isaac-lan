#!/usr/bin/env python3
"""Run repeatable offline LANBot fights and emit JSON to stdout."""

import argparse
import json
from statistics import mean

from offline_lua import LuaWorker

DEFAULT_SCENARIOS = ("strafe", "dash", "barrage")
BOSS_SCENARIOS = ("boss-charge", "boss-slam")
SEEDS = (1, 7, 19)
LATENCIES = (0, 75)


def measure(worker, scenario, latency, seeds, timing):
    fights = []
    for seed in seeds:
        data = worker.call("bot_combat_reset", scenario, latency, seed, False, timing)
        fights.append({"seed": seed, **dict(data)})
    victories = [r["frames"] for r in fights if r["cleared"]]
    shots = sum(r["shots"] for r in fights)
    hits = sum(r["hits"] for r in fights)
    result = {
        "scenario": scenario,
        "latency_ms": latency,
        "clears": len(victories),
        "mean_clear_frames": mean(victories) if victories else None,
        "deaths": sum(r["died"] for r in fights),
        "damage": sum(r["damage"] for r in fights),
        "hit_rate": hits / shots if shots else None,
        "blocked_frames": sum(r["blocked_frames"] for r in fights),
        "fights": fights,
    }
    if timing:
        result["mean_decision_us"] = sum(r["decision_us"] for r in fights) / sum(
            r["frames"] for r in fights
        )
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scenario", choices=DEFAULT_SCENARIOS + BOSS_SCENARIOS, action="append")
    parser.add_argument("--latency-ms", type=int, action="append", help="One-way delay")
    parser.add_argument("--seed", type=int, action="append")
    parser.add_argument("--timing", action="store_true", help="Include Lua decision CPU times")
    args = parser.parse_args()
    scenarios = args.scenario or DEFAULT_SCENARIOS
    latencies = args.latency_ms or LATENCIES
    seeds = args.seed or SEEDS
    if any(len(set(values)) != len(values) for values in (scenarios, latencies, seeds)):
        parser.error("Select distinct scenarios, latencies and seeds")
    if any(not 0 <= delay <= 250 for delay in latencies):
        parser.error("Use one-way latency between 0 and 250 ms")
    if any(not 0 <= seed < 2**31 for seed in seeds):
        parser.error("Use nonnegative 32-bit signed seeds")

    worker = LuaWorker()
    try:
        results = [
            measure(worker, scenario, latency, seeds, args.timing)
            for scenario in scenarios
            for latency in latencies
        ]
    finally:
        worker.close()
    print(json.dumps(results, indent=2))


if __name__ == "__main__":
    main()
