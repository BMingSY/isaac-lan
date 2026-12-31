import pytest

from testing.delivery import analyze_delivery, assess_delivery, time_weighted_age
from testing import delivery


def test_relay_clock_check_accounts_for_tick_wrap_resolution_and_round_trips():
    report = {"clock_anchor": (0.002, 7, 2**32 - 500)}
    end = (0.004, 8, 519)
    delivery.check_clock(report, end)
    assert report["clock_anchor_end"] == end
    assert report["clock_drift_ms"] == 19


@pytest.mark.parametrize("drift", [-548, 40])
def test_relay_clock_change_rejects_misclassified_stalls_and_preserves_evidence(drift):
    report = {"clock_anchor": (0.001, 7, 1000)}
    end = (0.001, 157, 151000 + drift)
    with pytest.raises(ValueError, match="clock"):
        delivery.check_clock(report, end)
    assert report["clock_anchor_end"] == end
    assert report["clock_drift_ms"] == drift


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
    assert (
        analyze_delivery(host, client.replace("1150", "1300"), minimum_samples=2)["gaps_over_250ms"]
        == 0
    )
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
    assert result["second_fresh_view_ms"]["mean"] == 970
    assert result["follow_up_gap_ms"]["mean"] == 780
    late = mixed_delivery(host, guest, [7.4], (0, 7, 1000))
    assert late["first_fresh_view_ms"]["samples"] == 1
    assert late["second_fresh_view_ms"] is None
    assert late["follow_up_gap_ms"] is None and late["follow_up_over_100ms"] == 0
    assert "outside_stall_gap_ms" not in result
    with pytest.raises(ValueError):
        mixed_delivery(host, guest, [], (0, 7, 1000))
    continuous = mixed_delivery(host, guest, [], (0, 7, 1000), stall_ms=0)
    assert continuous["first_fresh_view_ms"] is None
    assert continuous["outside_stall_gap_ms"] == continuous["update_gap_ms"]


def test_burst_recovery_counts_fresh_motion_separately_from_world_and_stalls():
    from testing.delivery import mixed_delivery

    host = "BW_STATE tick=60 ms=1000\nBW_STATE tick=62 ms=1150\nBW_STATE tick=90 ms=2100"
    guest = """BW_STATE tick=60 ms=1010
BW_MOTION tick=61 ms=1120 shots=3
BW_MOTION tick=63 ms=1200 shots=3
BW_STATE tick=62 ms=1240
BW_STATE tick=90 ms=2150"""
    result = mixed_delivery(host, guest, [], (0, 7, 1000), stall_ms=0, burst_ends=[7.1, 9.0])
    burst = result["burst_recovery"]
    assert result["first_fresh_view_ms"] is None
    assert burst["runs"] == 2
    assert burst["world"]["first_fresh_view_ms"]["samples"] == 1
    assert burst["world"]["first_fresh_view_ms"]["mean"] == 140
    assert burst["presentation"]["first_fresh_view_ms"]["mean"] == 100
    assert not result["presentation"]["render_callback"]
    assert result["presentation"]["outside_stall_gap_ms"]["max"] == 950


def test_mixed_delivery_separates_injected_stalls_from_other_gaps():
    from testing.delivery import mixed_delivery

    def trace(times):
        return "\n".join(f"BW_STATE tick={tick} ms={ms}" for tick, ms in enumerate(times, 60))

    host = trace([900, 1120, 1200, 1300, 1500, 1600, 1610, 2100])
    guest = trace([1000, 1210, 1280, 1350, 1540, 1600, 1900, 2310])
    # Stall [1250, 1500], expanded by 17 ms on each side. A second stall
    # near the end cannot yield a recovery sample, but still blocks a gap.
    report = mixed_delivery(host, guest, [7.5, 8.5], (0.001, 7, 1000), stall_ms=250)
    assert report["update_gap_ms"]["max"] == 410
    assert report["gaps_over_250ms"] == 2 and report["outside_stall_over_250ms"] == 1
    assert report["outside_stall_gap_ms"]["samples"] == 3
    assert report["outside_stall_gap_ms"]["max"] == 300
    assert report["longest_outside_stall"] == {"from_tick": 65, "to_tick": 66}
    near = trace([1100, 1234, 1300, 1500, 1516, 2010, 2040, 2300])
    report = mixed_delivery(host, near, [7.5, 8.25], (0.001, 7, 1000), stall_ms=250)
    assert report["outside_stall_gap_ms"] is None
    assert "longest_outside_stall" not in report


def test_weak_network_timer_resolution_and_blackout_windows():
    def trace(label, times):
        return "\n".join(f"WEAK_NET {label} tick={t} ms={ms}" for t, ms in enumerate(times, 60))

    host = trace("VIEW", [900, 1000, 1090, 1570, 1890])
    client = trace("APPLY", [1060, 1150, 1150, 1600, 1950])
    relay = {"stall_ms": 250, "resume_times": [7.5]}
    result = analyze_delivery(host, client, minimum_samples=5, relay=relay, anchor=(0.001, 7, 1000))
    assert result["received_states"] == 5 and result["view_age_ms"]["duration_ms"] == 890
    assert result["gaps_over_250ms"] == 2
    assert result["outside_stall_over_250ms"] == 1
    assert result["longest_outside_stall"] == {"from_tick": 63, "to_tick": 64}
    assert result["first_fresh_view_ms"] is None  # No full observation window after resume.
    with pytest.raises(ValueError, match="stall timing"):
        analyze_delivery(host, client, minimum_samples=5, relay=relay)


def test_weak_network_recovery_excludes_pre_stall_and_uncertain_ticks():
    host = " ".join(
        f"WEAK_NET VIEW tick={tick} ms={ms}"
        for tick, ms in enumerate([1000, 1200, 1510, 1540, 1650, 2100], 60)
    )
    client = " ".join(
        f"WEAK_NET APPLY tick={tick} ms={ms}"
        for tick, ms in [(60, 1050), (61, 1510), (62, 1560), (64, 1710), (65, 2150)]
    )
    relay = {"stall_ms": 250, "resume_times": [7.5]}
    result = analyze_delivery(host, client, minimum_samples=5, relay=relay, anchor=(0.001, 7, 1000))
    assert result["first_fresh_view_ms"]["mean"] == 210
    assert result["first_fresh_view_ms"]["samples"] == 1
    assert result["second_fresh_view_ms"]["mean"] == 650
    assert result["follow_up_gap_ms"]["mean"] == 440
    assert result["follow_up_over_100ms"] == 1


def test_delivery_phase_costs_use_sample_weights(tmp_path):
    from testing.delivery import delivery_costs
    import json

    for role in ("host", "client"):
        path = tmp_path / role / "logs/run/performance.jsonl"
        path.parent.mkdir(parents=True)
        names = (
            ("world.send_wait", "world.receipt_rtt")
            if role == "host"
            else ("world.apply_wait", "apply")
        )
        path.write_text(
            "\n".join(
                json.dumps(
                    {
                        "costs": {
                            name: dict(count=count, mean_ms=mean, max_ms=mean) for name in names
                        }
                    }
                )
                for count, mean in [(9, 1), (1, 11)]
            )
        )
    report = delivery_costs(tmp_path)
    assert set(report) == {"world.send_wait", "world.receipt_rtt", "world.apply_wait", "apply"}
    assert report["world.send_wait"] == dict(samples=10, mean_ms=2, max_ms=11)
    path.unlink()
    with pytest.raises(ValueError, match="Missing performance samples"):
        delivery_costs(tmp_path)
