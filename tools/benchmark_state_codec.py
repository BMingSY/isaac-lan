#!/usr/bin/env python3
"""Compare native/Lua codecs offline using the production binding and identical bytes."""

import argparse
import csv
from datetime import datetime, timezone
import hashlib
import json
import math
from pathlib import Path
import subprocess
from testing.artifacts import sha256
from testing.results import write_report

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "tests/fixtures"
# The reader verifies the complete matrix, including pairs missing from both implementations.
CASES = (
    "baseline",
    "inventory-300",
    "inventory-500",
    "tears-500",
    "combined",
    "packed-tears-500",
    "packed-combined",
    "late-combat",
)
OPERATIONS = (
    "encode",
    "decode",
    "decode-view",
    "encode-three-peers",
    "transfer-one-peer",
    "transfer-three-peers",
    "transfer-split-rooms",
)
TREND_METADATA = ("utc", "revision", "runner_sha256", "fixture_sha256", "snapshot_sha256")
MEASUREMENT = ("case", "operation", "implementation", "samples", "bytes", "mean_ms", "p95_ms")


def summarize(samples, *, iterations=None, snapshot=False):
    results = []
    grouped = {}
    for sample in samples:
        if (
            not isinstance(sample, dict)
            or any(
                not isinstance(sample.get(k), str) for k in ("case", "operation", "implementation")
            )
            or any(type(sample.get(k)) is not int or sample[k] < 1 for k in ("samples", "bytes"))
            or any(
                type(sample.get(k)) not in (int, float)
                or not math.isfinite(sample[k])
                or sample[k] < 0
                for k in ("mean_ms", "p95_ms")
            )
        ):
            raise ValueError("Invalid benchmark measurement")
        key = sample["case"], sample["operation"]
        entries = grouped.setdefault(key, {})
        if sample["implementation"] in entries:
            raise ValueError("Duplicate benchmark result")
        if iterations is not None and sample["samples"] != iterations:
            raise ValueError("Unexpected benchmark sample count")
        entries[sample["implementation"]] = sample
    if not grouped:
        raise ValueError("Codec benchmark produced no measurements")
    if iterations is not None:
        cases = ("recorded",) if snapshot else CASES
        expected = {(case, op) for case in cases for op in OPERATIONS}
        if grouped.keys() != expected:
            raise ValueError(f"Unexpected benchmark coverage: {sorted(expected ^ grouped.keys())}")
    for (case, operation), entries in grouped.items():
        if set(entries) != {"lua", "native"}:
            raise ValueError("Both implementations must complete every measurement")
        reference, native = entries["lua"], entries["native"]
        if reference["bytes"] != native["bytes"] or reference["samples"] != native["samples"]:
            raise ValueError("Codec measurements used different workloads")
        results.append(
            {
                "case": case,
                "operation": operation,
                "lua": reference,
                "native": native,
                "speedup": reference["mean_ms"] / native["mean_ms"] if native["mean_ms"] else None,
            }
        )
    return results


def revision():
    try:
        return subprocess.check_output(
            ["git", "describe", "--always", "--abbrev=40", "--dirty", "--exclude=*"],
            cwd=ROOT,
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
    except (OSError, subprocess.CalledProcessError):
        return "unknown"


def fixture_hash():
    digest = hashlib.sha256()
    for name in ("codec_benchmark.lua", "codec_workloads.lua", "codec_view.lua", "game_enums.lua"):
        digest.update(bytes.fromhex(sha256(FIXTURES / name)))
    return digest.hexdigest()


def append_trend(path, report):
    header = TREND_METADATA + MEASUREMENT
    metadata = [report.get(key, "") for key in TREND_METADATA]
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a+", encoding="utf-8", newline="") as stream:
        stream.seek(0)
        existing = next(csv.reader(stream), None)
        if existing is not None and existing != list(header):
            raise ValueError("Incompatible codec trend CSV header")
        stream.seek(0, 2)
        writer = csv.writer(stream)
        if existing is None:
            writer.writerow(header)
        for result in report["results"]:
            for name in ("lua", "native"):
                writer.writerow(metadata + [result[name][key] for key in MEASUREMENT])


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runner", type=Path, required=True, help="Release state codec runner")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--iterations", type=int, default=100)
    parser.add_argument("--snapshot", type=Path, help="Optional decoded full wire snapshot")
    parser.add_argument("--trend-file", type=Path, help="Append completed measurements to a CSV")
    args = parser.parse_args(argv)
    if not 5 <= args.iterations <= 10000:
        parser.error("Iterations must be between 5 and 10000")
    output = args.output.resolve()
    if args.trend_file and args.trend_file.resolve() in {
        output / filename
        for filename in (
            "measurements.jsonl",
            "stderr.log",
            "report.json",
            "junit.xml",
            "report.json.tmp",
        )
    }:
        parser.error("Trend CSV must be separate from the benchmark reports")
    output.mkdir(parents=True, exist_ok=False)
    report = {"schema_version": 1, "status": "error", "passed": False, "game_started": False}
    try:
        runner = args.runner.resolve()
        report["utc"] = datetime.now(timezone.utc).isoformat()
        report["revision"] = revision()
        report["fixture_sha256"] = fixture_hash()
        report["runner_sha256"] = sha256(runner)
        report["command"] = [
            str(runner),
            str(FIXTURES / "codec_benchmark.lua"),
            str(ROOT),
            str(args.iterations),
        ]
        if args.snapshot:
            report["snapshot_sha256"] = sha256(args.snapshot)
            report["command"].append(str(args.snapshot.resolve()))
        result = subprocess.run(report["command"], capture_output=True, text=True, timeout=300)
        (output / "measurements.jsonl").write_text(result.stdout)
        (output / "stderr.log").write_text(result.stderr)
        result.check_returncode()
        report["results"] = summarize(
            (json.loads(line) for line in result.stdout.splitlines()),
            iterations=args.iterations,
            snapshot=args.snapshot is not None,
        )
        if args.trend_file:
            append_trend(args.trend_file, report)
        report.update(passed=True, status="passed")
    except (OSError, ValueError, csv.Error, subprocess.SubprocessError) as error:
        report["error"] = str(error)
    finally:
        write_report(output, report, classname="codec")
    print(json.dumps(report, indent=2))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
