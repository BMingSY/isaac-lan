"""End-to-end combat using the actual LANBot decision loop and virtual time."""

import json
from pathlib import Path
import subprocess
import sys

import pytest

pytestmark = pytest.mark.behavior
ROOT = Path(__file__).resolve().parents[2]


def test_delayed_aim_intercepts_a_strafing_target(lua):
    # Shooting when the enemy was aligned could spend an entire fight missing it.
    fight = dict(lua.call("bot_combat_reset", "strafe", 75, 1, False))
    assert fight["cleared"] and not fight["died"], fight
    assert 0 < fight["first_hit"] < fight["frames"]
    assert 5 <= fight["hits"] <= fight["shots"]
    assert fight["damage"] == 0
    assert fight == dict(lua.call("bot_combat_reset", "strafe", 75, 1, False))


@pytest.mark.parametrize("latency, seed", [(0, 9), (75, 29), (200, 8), (200, 23)])
def test_closes_distance_on_strafing_enemies_before_they_turn(lua, latency, seed):
    fight = dict(lua.call("bot_combat_reset", "strafe", latency, seed, False))
    assert fight["cleared"] and fight["damage"] == 0, fight


def test_dodges_barrage_while_returning_fire(lua):
    idle = dict(lua.call("bot_combat_reset", "barrage", 75, 7, True))
    active = dict(lua.call("bot_combat_reset", "barrage", 75, 7, False))
    assert idle["died"] and not idle["cleared"] and idle["shots"] == 0, idle
    assert active["cleared"] and active["damage"] < idle["damage"], active


@pytest.mark.parametrize("latency, seed", [(0, 2), (75, 16), (125, 3)])
def test_barrage_dodge_returns_to_a_firing_lane(lua, latency, seed):
    # The bot used to survive by circling a corner, landing too few shots to clear.
    fight = dict(lua.call("bot_combat_reset", "barrage", latency, seed, False))
    assert fight["cleared"] and fight["damage"] <= 1, fight
    assert fight["hits"] >= 5 and fight["shots"] <= 2 * fight["hits"], fight


def test_barrage_does_not_pin_the_bot_out_of_range(lua):
    # Reaching safety is insufficient if the bot then stops attacking forever.
    fight = dict(lua.call("bot_combat_reset", "barrage", 0, 1, False))
    assert fight["cleared"] and fight["damage"] == 0, fight


@pytest.mark.parametrize("latency_ms", [0, 75])
def test_boss_charge_leaves_room_to_dodge_and_return_fire(lua, latency_ms):
    fight = dict(lua.call("bot_combat_reset", "boss-charge", latency_ms, 1, False))
    assert fight["cleared"] and fight["boss_attacks"] > 0, fight
    assert fight["damage"] == 0, fight


@pytest.mark.parametrize("latency_ms, seed", [(125, 27), (200, 20)])
def test_boss_charge_can_finish_when_input_travel_exceeds_contact_radius(lua, latency_ms, seed):
    fight = dict(lua.call("bot_combat_reset", "boss-charge", latency_ms, seed, False))
    assert fight["cleared"] and fight["boss_attacks"] > 0, fight


def test_boss_slam_moves_off_shadow_then_resumes_attack_with_delay(lua):
    idle = dict(lua.call("bot_combat_reset", "boss-slam", 75, 7, True))
    fight = dict(lua.call("bot_combat_reset", "boss-slam", 75, 7, False))
    assert idle["died"] and idle["contact_damage"] == idle["boss_attacks"], idle
    assert fight["cleared"] and fight["boss_attacks"] > 0, fight
    assert fight["contact_damage"] == 0 and fight["damage"] < idle["damage"], fight


def test_dash_benchmark_counts_actual_hits():
    output = subprocess.check_output(
        [
            sys.executable,
            str(ROOT / "tools/benchmark_lanbot.py"),
            "--scenario",
            "dash",
            "--seed",
            "1",
            "--seed",
            "19",
            "--latency-ms",
            "75",
        ],
        text=True,
    )
    [report] = json.loads(output)
    fights = report["fights"]
    assert [case["seed"] for case in fights] == [1, 19]
    assert report["clears"] == 2 and report["damage"] == 0, report
    assert report["hit_rate"] == sum(case["hits"] for case in fights) / sum(
        case["shots"] for case in fights
    )
    assert all("decision_us" not in case for case in fights)
