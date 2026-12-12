import csv
import json
import subprocess
import pytest
import benchmark_state_codec as benchmark
from benchmark_state_codec import summarize


def measurement(implementation, **changes):
    return {
        "case": "inventory",
        "operation": "encode",
        "implementation": implementation,
        "bytes": 1024,
        "samples": 100,
        "mean_ms": 2.0,
        "p95_ms": 3.0,
        **changes,
    }


def test_benchmark_compares_matching_completed_workloads():
    results = summarize([measurement("lua"), measurement("native", mean_ms=0.5)])
    assert results[0]["speedup"] == 4
    assert results[0]["lua"]["samples"] == results[0]["native"]["samples"] == 100


@pytest.mark.parametrize(
    "samples",
    [
        [],
        [measurement("lua")],
        [measurement("lua"), measurement("lua"), measurement("native")],
        [measurement("lua"), measurement("native", bytes=512)],
        [measurement("lua"), measurement("native", samples=99)],
        [measurement("lua"), measurement("native", mean_ms=-1)],
        [measurement("lua"), measurement("native", mean_ms=float("inf"))],
        [measurement("lua"), measurement("native", p95_ms=float("nan"))],
        [measurement("lua"), measurement("native", p95_ms=None)],
        [measurement("lua", bytes=0), measurement("native", bytes=0)],
        [measurement("lua", samples=True), measurement("native", samples=True)],
        [measurement("lua"), {}],
    ],
)
def test_partial_or_mismatched_benchmarks_cannot_pass(samples):
    with pytest.raises(ValueError):
        summarize(samples)


def recorded_samples():
    return [
        measurement(name, case="recorded", operation=operation)
        for operation in benchmark.OPERATIONS
        for name in ("lua", "native")
    ]


def test_benchmark_requires_full_cases_and_requested_iterations():
    samples = recorded_samples()
    assert len(summarize(samples, iterations=100, snapshot=True)) == 7
    with pytest.raises(ValueError, match="coverage"):
        summarize(samples, iterations=100)
    with pytest.raises(ValueError, match="sample count"):
        summarize(samples, iterations=5, snapshot=True)


def test_only_complete_runs_append_to_separate_trend(tmp_path, monkeypatch):
    runner, snapshot = tmp_path / "runner", tmp_path / "view.bin"
    runner.write_bytes(b"test runner")
    snapshot.write_bytes(b"test snapshot")
    trend = tmp_path / "trends" / "codec.csv"
    samples = recorded_samples()

    def run(command, **kwargs):
        lines = "".join(json.dumps(row) + "\n" for row in samples)
        return subprocess.CompletedProcess(command, 0, lines, "")

    monkeypatch.setattr(benchmark, "revision", lambda: "fixture")
    monkeypatch.setattr(benchmark.subprocess, "run", run)

    def check(name, expected):
        output = tmp_path / name
        code = benchmark.main(
            [
                "--runner",
                str(runner),
                "--snapshot",
                str(snapshot),
                "--output",
                str(output),
                "--trend-file",
                str(trend),
            ]
        )
        report = json.loads((output / "report.json").read_text())
        assert code == (0 if expected else 1)
        assert report["passed"] is expected
        return report

    first = check("first", True)
    samples[1]["mean_ms"] = 5000.0
    check("slow", True)
    with trend.open(newline="") as stream:
        rows = list(csv.DictReader(stream))
    assert len(rows) == len(samples) * 2
    assert rows[0]["revision"] == "fixture"
    assert rows[0]["snapshot_sha256"] == first["snapshot_sha256"]
    assert rows[0]["fixture_sha256"] == first["fixture_sha256"]
    assert float(rows[len(samples) + 1]["mean_ms"]) == 5000.0

    original = trend.read_bytes()
    del samples[-2:]
    assert "coverage" in check("truncated", False)["error"]
    assert trend.read_bytes() == original

    samples[:] = recorded_samples()
    trend.write_text("unrelated,data\n")
    assert "header" in check("mismatch", False)["error"]
    assert trend.read_text() == "unrelated,data\n"
