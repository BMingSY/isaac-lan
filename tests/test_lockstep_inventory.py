"""Recover the first per-player difference from recorded native checks."""

import json
from pathlib import Path
import subprocess
import sys

from testing.lockstep import check_lockstep
from testing.lockstep_inventory import compare_checks


def snapshot(tick, digest, fields):
    return (
        f"[INFO] lockstep_check tick={tick} digest={digest} inventory=full "
        f"room=0/84 p1.0=00000000[] room=1/84 p8.1=12345678[{fields}]\n"
    )


def test_field_difference_from_last_inventory_at_the_same_tick():
    prefix = snapshot(0, 123, "active.2=42,charge.2=4,battery.2=1,passive.207=2,trinket.0=5")
    host = prefix + "lockstep_check tick=30 digest=134 inventory=same\n"
    client = prefix + snapshot(30, 135, "active.2=42,charge.2=5,passive.208=1,card.1=7,pill.0=6")
    result = compare_checks(host, client)
    assert result["common_checks"] == 2
    first = result["first_difference"]
    assert first["tick"] == 30 and first["inventory"]["status"] == "complete"
    changes = first["inventory"]["changes"]
    assert all((c["room"], c["seat"], c["actor"]) == ("1/84", 8, 1) for c in changes)
    assert {
        (c["field"], c.get("slot", c.get("item_id")), c["host"], c["client"]) for c in changes
    } == {
        ("charge", 2, 4, 5),
        ("battery", 2, 1, 0),
        ("passive", 207, 2, 0),
        ("passive", 208, 0, 1),
        ("trinket", 0, 5, 0),
        ("card", 1, 0, 7),
        ("pill", 0, 0, 6),
    }
    assert all(
        c["host_item"] == c["client_item"] == 42
        for c in changes
        if c["field"] in ("charge", "battery")
    )


def test_missing_and_partial_logs_do_not_invent_missing_items():
    host = snapshot(0, 123, "active.0=4294967294,passive.777=1")
    client = snapshot(0, 125, "active.0=12,truncated")
    result = compare_checks(host, client)["first_difference"]["inventory"]
    assert result["status"] == "partial"
    assert [(c["field"], c["host"], c["client"]) for c in result["changes"]] == [
        ("active", 4294967294, 12)
    ]
    for suffix in ["", " inventory=same", " inventory=full room=1/84 p8.1=12345678[pill.1="]:
        result = compare_checks(host, "lockstep_check tick=0 digest=135" + suffix)
        assert result["first_difference"]["inventory"] == {"status": "unavailable"}
    assert compare_checks(host, snapshot(30, 133, ""))["common_checks"] == 0
    assert compare_checks(host, host)["first_difference"] is None


def test_player_stat_does_not_claim_an_item_slot():
    first = compare_checks(snapshot(30, 100, ""), snapshot(30, 200, "coins=1"))["first_difference"]
    assert first["inventory"]["changes"] == [
        {"room": "1/84", "seat": 8, "actor": 1, "field": "coins", "host": 0, "client": 1}
    ]


def test_cold_replay_links_to_original_run_without_accepting_unmatched_endpoints(tmp_path):
    prefix = "sync_mode=lockstep\n"
    host = prefix + snapshot(0, 123, "passive.11=1")
    guest = host + prefix + snapshot(0, 777, "passive.11=2")
    for role, log in (("host", host), ("client", guest)):
        directory = tmp_path / "engine" / role
        directory.mkdir(parents=True)
        (directory / "probe.log").write_text(log)
    report = {"passed": True}
    check_lockstep(tmp_path, report, replay=True)
    assert not report["passed"]
    diff = report["lockstep"]["peers"]["client"]["first_difference"]
    assert diff["run"] == 2 and diff["host_digest"] == "123"
    assert diff["inventory"]["changes"][0]["item_id"] == 11


def test_cli_reports_one_run_and_refuses_unrelated_seeds(tmp_path):
    command = Path(__file__).parents[1] / "tools/compare_lockstep.py"
    a, b = tmp_path / "host.log", tmp_path / "guest.log"
    prefix = "run_begin seed=12345678 role=host\nsync_mode=lockstep\n"
    a.write_text(prefix + snapshot(0, 123, "card.0=1"))
    b.write_text(prefix + snapshot(0, 777, "card.0=2"))

    def run():
        return subprocess.run([sys.executable, command, a, b], capture_output=True, text=True)

    result = run()
    assert result.returncode == 1
    assert (
        json.loads(result.stdout)["first_difference"]["inventory"]["changes"][0]["field"] == "card"
    )
    b.write_text(a.read_text())
    assert run().returncode == 0
    b.write_text(a.read_text().replace("seed=12345678", "seed=87654321"))
    assert run().returncode == 2
    b.write_text(a.read_text() * 2)
    assert run().returncode == 2
