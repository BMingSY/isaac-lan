"""Check actual MC_POST_RENDER positions, including frames between snapshots."""

import csv


def measure(path):
    # The first six fields are stable; later fields carry optional authority diagnostics.
    with path.open() as source:
        rows = [list(map(float, row)) for row in csv.reader(source) if len(row) >= 6]
    steady = 0
    movement = []
    for previous, current in zip(rows, rows[1:]):
        steady = steady + 1 if current[5] and current[5] == previous[5] else 0
        # Compare the same movement window in the old failing and fixed runs.
        if steady > 6 and 40 <= current[2] <= 440:
            movement.append((current[3] - previous[3]) * current[5])
    assert len(movement) > 500, "Insufficient continuous-motion render samples"
    return {
        "render_samples": len(rows),
        "compared_samples": len(movement),
        "max_reverse_step": max(0, -min(movement)),
        "max_absolute_step": max(map(abs, movement)),
        "reverse_steps_over_two_units": sum(step < -2 for step in movement),
    }


def passed(value):
    return value["max_reverse_step"] < 2
