"""Bandwidth fixtures must not turn missed updates into a low bandwidth recommendation."""

import pytest

from datagram_relay import DATAGRAM_HEADER
from testing.bandwidth import observations, plan, profile, traffic, verify_limits
from testing.lockstep import check_lockstep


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
