import csv
import io

import pytest

from testing.input_response import measure, passed, response_profile


def test_response_network_preserves_default_and_excludes_stalls_and_rate_limits():
    assert response_profile(False) == {"delay_ms": 10}
    active = response_profile(True)
    assert set(active) == {"delay_ms", "jitter_ms", "loss_percent", "duplicate_percent"}
    assert 0 < active["jitter_ms"] < active["delay_ms"]
    assert 0 < active["duplicate_percent"] < active["loss_percent"] < 100


@pytest.mark.parametrize("injected", [False, True])
def test_render_response_uses_adjacent_predictions_and_accepts_archived_logs(tmp_path, injected):
    source = io.StringIO()
    fields = (
        "time,tick,capture,raw_x,raw_y,sent_x,sent_y,preview_x,preview_y,"
        "x,y,before_vx,before_vy,after_vx,after_vy,correction_step"
    ).split(",")
    if injected:
        fields.extend(("edge", "injected_ms", "replay_error"))
    writer = csv.DictWriter(source, fieldnames=fields)
    writer.writeheader()
    velocity, position = 0.0, 300.0
    for frame in range(820):
        edge = frame // 11
        direction = (1, -1, 0)[edge % 3] if injected else -(edge % 2)
        velocity = velocity * 0.88 + direction * 30
        position += velocity / 60
        writer.writerow(
            dict(
                time=frame / 60,
                tick=80 + frame / 2,
                capture=frame,
                raw_x=direction,
                raw_y=0,
                sent_x=direction,
                sent_y=0,
                preview_x=direction,
                preview_y=0,
                x=position,
                y=220,
                # A restored authority velocity is not the previous frame's
                # prediction. This deliberately masks every step-entry change.
                before_vx=velocity,
                before_vy=0,
                after_vx=velocity,
                after_vy=0,
                correction_step=0.25 if frame == 11 else 0.5 if frame == 22 else 0,
                **(
                    {
                        "edge": edge,
                        "injected_ms": round(edge * 11 / 60 * 1000) - 9,
                        "replay_error": 2 if frame % 2 == 0 else -1,
                    }
                    if injected
                    else {}
                ),
            )
        )
    csv_path, log_path = tmp_path / "response.csv", tmp_path / "log.txt"
    csv_path.write_text(source.getvalue())
    log_path.write_text(
        "[INFO] unrelated\n"
        + "\n".join(
            "[INFO] Lua Debug: LAN_NETWORK INPUT_RESPONSE_CSV " + line
            for line in source.getvalue().splitlines()
        )
        + "\n[INFO] done\n"
    )
    result = measure(csv_path)
    assert measure(log_path) == result
    assert result["acceleration_transitions"] == 74
    assert result["acceleration_transitions_responding_same_frame"] == 74
    assert passed(result)
    assert not passed({**result, "max_correction_speed": 300})
    assert not passed({**result, "max_release_excess": 5})
    assert not passed({**result, "correction_samples": 0})
    if injected:
        assert result["replay_error"]["samples"] == 410
        assert result["injection_to_movement_ms"]["samples"] == result["movement_transitions"]
        assert result["missed_movement_edges"] == 0
        assert result["release_correction_distance"]["max"] == 0.5
        assert result["reversal_correction_distance"]["max"] == 0.25
        assert result["injected_edges"] == 74
        assert result["injection_to_preview_p95_ms"] == result["injection_to_preview_max_ms"] == 9
        assert result["reversals"] == result["reversals_with_visible_movement"] == 25
        assert result["max_injection_to_reversed_movement_ms"] > 9
        assert result["max_reversal_correction_step"] == 0.25
        assert result["max_release_correction_step"] == 0.5
        assert result["max_reversal_drift"] > 0
        assert result["releases"] == 25
        assert result["max_release_frame_displacement"] > 0
        assert result["max_release_excess"] == 0
        assert not passed({**result, "reversals_with_visible_movement": 0})
        assert passed({**result, "input_samples_per_render": 0.5, "max_input_to_send_ms": 17}, 30)
        rows = list(csv.DictReader(io.StringIO(source.getvalue())))
        # Render callbacks can bunch up after a slow frame. The predictor
        # actually covered 20 ms while the post-render samples were 5 ms apart.
        rows[9]["time"] = str(float(rows[10]["time"]) - 0.005)
        rows[10]["correction_step"] = "2.4"

        def timed_response(interval):
            with csv_path.open("w") as f:
                changed = csv.DictWriter(f, fieldnames=fields + ["correction_dt"])
                changed.writeheader()
                for row in rows:
                    changed.writerow({**row, "correction_dt": interval})
            return measure(csv_path)

        timed = timed_response(0.020)
        assert timed["max_correction_speed"] == pytest.approx(120)
        assert passed(timed)
        assert not passed(timed_response(0.015))
        with pytest.raises(AssertionError, match="Correction without"):
            timed_response(0)
        rows = list(csv.DictReader(io.StringIO(source.getvalue())))
        rows[22]["edge"] = "3"
        with csv_path.open("w") as f:
            changed = csv.DictWriter(f, fieldnames=fields)
            changed.writeheader()
            changed.writerows(rows)
        with pytest.raises(AssertionError, match="Missing injected input edge"):
            measure(csv_path)
