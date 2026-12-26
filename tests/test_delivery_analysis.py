import pytest

from testing.delivery import analyze_delivery, assess_delivery, time_weighted_age


def test_time_weighted_age_includes_stalled_delivery():
    continuous = time_weighted_age([(50, 100)] * 5)
    stalled = time_weighted_age([(50, 500)])
    assert continuous["mean"] == 100 and continuous["p95"] == 145
    assert stalled["mean"] == 300 and stalled["p95"] == 525
    assert continuous["duration_ms"] == stalled["duration_ms"] == 500


def test_delivery_analysis_pairs_original_ticks_and_rejects_missing_evidence():
    host = "WEAK_NET VIEW tick=60 ms=1000\nWEAK_NET VIEW tick=63 ms=1100\n"
    client = "WEAK_NET APPLY tick=60 ms=1050\nWEAK_NET APPLY tick=63 ms=1150\n"
    result = analyze_delivery(host, client, minimum_samples=2)
    assert result["arrival_age_ms"]["mean"] == 50
    assert result["view_age_ms"]["p95"] == 145
    with pytest.raises(ValueError, match="Incomplete"):
        analyze_delivery(host, client)
    with pytest.raises(ValueError, match="source timestamp"):
        analyze_delivery(host.replace("tick=63", "tick=64"), client, minimum_samples=2)
    with pytest.raises(ValueError, match="Non-monotonic"):
        analyze_delivery(host, client + client, minimum_samples=2)
    with pytest.raises(ValueError, match="invalid delivery"):
        analyze_delivery(host.replace("ms=1000", "ms=2000"), client, minimum_samples=2)


def test_delivery_budgets_reject_slow_but_eventually_successful_recovery():
    limits = {
        "arrival_age_ms": {"p95": 250},
        "update_gap_ms": {"p99": 500},
        "view_age_ms": {"p95": 350},
    }
    host = "WEAK_NET VIEW tick=60 ms=1000\nWEAK_NET VIEW tick=90 ms=2000\n"
    client = "WEAK_NET APPLY tick=60 ms=1050\nWEAK_NET APPLY tick=90 ms=2050\n"
    result = analyze_delivery(host, client, minimum_samples=2)
    decision = assess_delivery(result, limits)
    assert not decision["passed"]
    assert {entry["metric"] for entry in decision["failures"]} == {"update_gap_ms", "view_age_ms"}
    result = analyze_delivery(
        host.replace("2000", "1100"), client.replace("2050", "1150"), minimum_samples=2
    )
    assert assess_delivery(result, limits)["passed"]
    for invalid in (
        {},
        {"arrival_age_ms": {"p95": 1}},
        dict(limits, view_age_ms={"p95": float("nan")}),
    ):
        with pytest.raises(ValueError):
            assess_delivery(result, invalid)


def test_mixed_recovery_ignores_backlog_and_uses_windows_clock_wrap():
    from testing.delivery import mixed_delivery

    def trace(values):
        return "\n".join(f"BW_STATE tick={n} ms={t + 2**32}" for n, t in values)

    host = trace([(60, 1000), (61, 1100), (62, 1140), (63, 1200), (80, 2000)])
    guest = trace([(60, 1050), (61, 1120), (63, 1290), (80, 2070)])
    result = mixed_delivery(host, guest, [7.1], (0, 7, 1000))
    assert result["first_fresh_view_ms"]["mean"] == 190
    with pytest.raises(ValueError):
        mixed_delivery(host, guest, [], (0, 7, 1000))
