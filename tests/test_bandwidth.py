"""Bandwidth fixtures must not turn missed updates into a low bandwidth recommendation."""

import pytest

from datagram_relay import DATAGRAM_HEADER
from testing.bandwidth import (
    arrival_ages,
    capture_cost,
    motion_updates,
    observations,
    plan,
    profile,
    traffic,
    verify_limits,
    verify_link,
    verify_split,
)
from testing.lockstep import check_lockstep


def test_motion_samples_never_double_count_a_frame_or_late_world():
    log = """BW_STATE tick=60 ms=100
BW_MOTION tick=62 ms=140 shots=3
BW_STATE tick=61 ms=150
BW_STATE tick=63 ms=170
BW_MOTION tick=64 ms=170 shots=4
BW_STATE tick=65 ms=200
BW_STATE tick=66 ms=250
BW_STATE tick=67 ms=300"""
    first, second = motion_updates("", log, [{"finish": 66}, {"finish": 68}])
    assert "view_age_ms" not in first
    assert first["updates_per_second"] == 30
    assert first["motion_samples"] == 2
    assert first["projectile_updates"] == 7
    assert first["update_gap_ms"]["max"] == 40
    assert second["updates_per_second"] == 20
    assert second["motion_samples"] == 0


def test_actual_display_callbacks_supersede_all_application_timestamps():
    log = """BW_STATE tick=60 ms=100
BW_DISPLAY tick=60 ms=115 motion=0 shots=0
BW_STATE tick=61 ms=126
BW_DISPLAY tick=62 ms=150 motion=1 shots=4
BW_STATE tick=63 ms=164
BW_STATE tick=64 ms=171
BW_DISPLAY tick=64 ms=195 motion=0 shots=0"""
    host = "BW_STATE tick=60 ms=90\nBW_STATE tick=62 ms=130\nBW_STATE tick=64 ms=165"
    (result,) = motion_updates(host, log, [{"finish": 65}])
    assert result["updates_per_second"] == 25
    assert result["motion_samples"] == 1 and result["projectile_updates"] == 4
    assert result["update_gap_ms"]["max"] == 45
    assert result["arrival_age_ms"]["mean"] == 25
    assert result["view_age_ms"]["duration_ms"] == 80
    assert result["view_age_ms"]["mean"] == 42.5
    missing = host.replace("tick=62", "tick=61")
    (partial,) = motion_updates(missing, log, [{"finish": 65}])
    assert partial["unmatched_ticks"] == 1 and partial["view_age_ms"] is None


def test_impaired_link_needs_a_connected_sample_under_the_requested_profile():
    weak = {"loss_percent": 5, "stall_ms": 250}
    verify_link(weak, [{"connections": 1, **weak}])
    for samples in (
        [],
        [{"connections": 0, **weak}, {"connections": 1}],
        [{"connections": 1, **weak}, {"connections": 2, **weak}],
    ):
        with pytest.raises(ValueError):
            verify_link(weak, samples)


def test_direction_and_rate_units():
    steps = plan([("idle", 10, 0, 0), ("action", 12, 160, 80)])
    assert [step["finish"] for step in steps] == [300, 660]
    assert profile(steps[1]) == {
        "ipv4_link": True,
        "downstream_bytes_per_second": 20000,
        "upstream_bytes_per_second": 10000,
    }
    for bad in (("wrong", 10, 0, 0), ("stress", 1, 0, 0), ("idle", 20, 1, -1)):
        with pytest.raises(ValueError):
            plan([bad])


def test_relay_must_confirm_each_limit_in_order():
    steps = plan([("idle", 10, 0, 0), ("action", 12, 160, 80)])
    samples = [dict(profile(step), connections=1) for step in steps]
    verify_limits(samples, steps)
    for wrong in (samples[::-1], samples[:1], [samples[0], dict(samples[1], ipv4_link=False)]):
        with pytest.raises(ValueError, match="Unconfirmed"):
            verify_limits(wrong, steps)


def test_recording_windows_include_udp_and_ip_and_exclude_transitions(tmp_path):
    path = tmp_path / "datagrams.bin"

    def packet(stamp, direction, size):
        return DATAGRAM_HEADER.pack(stamp, direction, size) + bytes(size)

    with path.open("wb") as stream:
        for start in (10, 16):
            stream.write(packet(start + 1, 0, 1200))
            for offset in (2, 3, 4):
                stream.write(packet(start + offset, 0, 97))
                stream.write(packet(start + offset + 0.5, 1, 222))
            stream.write(packet(start + 5, 1, 1200))
    windows = traffic(path, [10, 16, 22])
    assert len(windows) == 2
    for window in windows:
        assert window["guests_offered_kbps"]["samples"] == 3
        assert window["guests_offered_kbps"]["mean"] == 1
        assert window["host_offered_kbps"]["max"] == 2
    for suffix in (b"bad", DATAGRAM_HEADER.pack(21, 0, 3) + b"x"):
        path.write_bytes(suffix)
        with pytest.raises(ValueError):
            traffic(path, [10, 16])


def test_stage_arrival_ages_match_ticks_including_first_busy_view():
    def log(pairs):
        return "\n".join(f"BW_STATE tick={t} ms={ms}" for t, ms in pairs)

    host = log([(60, 10), (65, 155), (70, 315), (80, 640), (81, 660)])
    client = log([(60, 60), (62, 77), (65, 180), (70, 715), (80, 735), (81, 737)])
    steps = [{"finish": 70}, {"finish": 81}]
    quiet, busy = arrival_ages(host, client, steps)
    assert quiet["unmatched_ticks"] == 1 and quiet["arrival_age_ms"]["mean"] == 37.5
    assert busy["unmatched_ticks"] == 0 and busy["arrival_age_ms"]["samples"] == 2
    assert busy["arrival_age_ms"]["max"] == 400
    assert quiet["view_age_ms"] is None
    assert busy["view_age_ms"]["duration_ms"] == 20
    assert busy["view_age_ms"]["mean"] == 410


def test_same_machine_pipeline_joins_applied_ticks_without_counting_missing_marks():
    def point(tick, at, begin, end, decoded=0):
        return f"BW_STATE tick={tick} ms={at} begin_us={begin} end_us={end} decoded_us={decoded}"

    host = "\n".join((point(60, 80, 80001, 81111), point(61, 111, 111001, 113000)))
    guest = "\n".join((point(60, 96, 90001, 92004, 85002), point(61, 127, 117000, 120000)))
    [result] = arrival_ages(host, guest, [{"finish": 62}])
    assert result["arrival_age_ms"]["mean"] == 16
    chain = result["pipeline"]
    assert chain["unmatched_ticks"] == 1
    assert chain["unobserved_host_ticks"] == 0
    assert chain["capture_to_decode_ms"]["mean"] == 5.001
    assert chain["apply_wait_ms"]["mean"] == 4.999
    assert chain["apply_ms"]["mean"] == 2.003
    assert chain["capture_to_apply_ms"]["mean"] == 12.003


def test_stage_coverage_includes_missing_views_at_both_edges_of_the_load_change():
    def marks(ticks):
        return "\n".join(
            f"BW_STATE tick={tick} ms={tick * 33} begin_us=100 end_us=120 decoded_us=100"
            for tick in ticks
        )

    host = marks([537, 538, 539, 540, 541, 542, 543, 544])
    guest = marks([537, 538, 542, 544])
    quiet, busy = arrival_ages(host, guest, [{"finish": 540}, {"finish": 544}])
    assert quiet["pipeline"]["host_ticks"] == 3
    assert quiet["pipeline"]["unobserved_host_ticks"] == 1
    assert busy["pipeline"]["host_ticks"] == 4
    assert busy["pipeline"]["unobserved_host_ticks"] == 3
    assert busy["pipeline"]["unmatched_ticks"] == 0
    assert busy["pipeline"]["capture_to_apply_ms"]["samples"] == 1


def test_client_update_count_is_distinct_from_simulation_progress():
    def sample(ms, tick, updates, shots):
        return (
            f"LAN_NETWORK BW phase=1 kind=stress ms={ms} tick={tick} updates={updates} "
            f"skips={tick - updates} gap=67 ping=90 shots={shots} tears=3"
        )

    steps = plan([("stress", 6, 600, 96)])
    log = "\n".join((sample(0, 0, 0, 0), sample(2000, 60, 60, 96), sample(5000, 150, 135, 96)))
    [peer] = observations(log, steps)
    assert peer["ticks_per_second"] == 30 and peer["updates_per_second"] == 25
    assert peer["skipped_ticks"] == 15 and peer["median_projectiles"] == 96
    for bad in (
        "",
        log.replace("shots=96", "shots=0"),
        log.replace("shots=96", "shots=1"),
        log.replace("tears=3", "tears=0"),
    ):
        with pytest.raises(ValueError):
            observations(bad, steps)


@pytest.mark.parametrize("players", range(4, 9))
def test_split_pressure_needs_two_balanced_views_and_familiars(players):
    steps = plan([("stress", 6, 0, 0)])

    def view(room, followers):
        log = "\n".join(
            f"LAN_NETWORK BW phase=1 kind=stress ms={ms} tick={tick} updates={tick} "
            f"skips=0 gap=34 ping=80 shots=96 tears=12 room={room} familiars={followers}"
            for ms, tick in ((0, 0), (2500, 75), (5000, 150))
        )
        [peer] = observations(log, steps, split=True)
        return peer

    peers = {
        i: view(84, 3 * (players // 2)) if i < players // 2 else view(83, 3 * ((players + 1) // 2))
        for i in range(players)
    }
    verify_split(peers)
    with pytest.raises(ValueError, match="balanced"):
        verify_split({**peers, 0: view(83, 24)})
    with pytest.raises(ValueError, match="familiar"):
        verify_split({**peers, 0: view(84, 3 * (players // 2) - 1)})


def test_split_cost_requires_the_host_run():
    capture = dict(count=75, mean_ms=2)
    costs = dict(costs=dict(capture=capture))
    client = {"client/logs/performance.jsonl": costs}
    with pytest.raises(ValueError, match="host capture"):
        capture_cost(client)
    assert capture_cost({**client, "host/logs/performance.jsonl": costs}) == capture


def test_every_lockstep_peer_needs_matching_digests(tmp_path):
    roles = ("host", "client", "client2")
    for role in roles:
        path = tmp_path / "engine" / role / "probe.log"
        path.parent.mkdir(parents=True)
        path.write_text("sync_mode=lockstep\nlockstep_check tick=0 digest=101\n")
    report = {"passed": True}
    check_lockstep(tmp_path, report, roles=roles, expected_runs=1)
    assert report["passed"]
    path.write_text("sync_mode=lockstep\nlockstep_check tick=0 digest=999\n")
    check_lockstep(tmp_path, report, roles=roles, expected_runs=1)
    assert not report["passed"]
