#!/usr/bin/env python3
"""Summarise a tap-recorder recording.

Prints every jolt the gyroscope saw, grouped by the step it happened in, with the
numbers the detector in src/santa-tap.swift decides on: which way the first jolt
went, how big it was, and how far the lid sprang back.

    python3 tools/analyze.py recordings/calibration.csv
"""
import csv
import sys

ONSET = 0.6       # these mirror the constants in TapDetector
QUIET = 0.5
QUIET_SAMPLES = 12
WINDOW = 20
REFRACTORY = 0.12


def hinge_rotation(path):
    """Gyro x with the slow drift removed, as (time, value, step)."""
    out, base = [], None
    with open(path) as f:
        for row in csv.reader(f):
            if len(row) < 6 or row[1] != "gyro":
                continue
            x = float(row[2])
            if base is None:
                base = x
            d = x - base
            base += 0.01 * d
            out.append((float(row[0]), d, row[5]))
    return out


def jolts(samples):
    quiet, busy_until = 0, -1.0
    for i, (t, d, step) in enumerate(samples):
        if t >= busy_until and quiet >= QUIET_SAMPLES and abs(d) > ONSET:
            busy_until = t + REFRACTORY
            w = [s[1] for s in samples[i:i + WINDOW]]
            k = 0
            if d < 0:
                while k + 1 < len(w) and w[k + 1] < w[k]:
                    k += 1
            else:
                while k + 1 < len(w) and w[k + 1] > w[k]:
                    k += 1
            first = w[k]
            back = max(w[k:k + 9]) if d < 0 else min(w[k:k + 9])
            yield t, step, first, back
        quiet = quiet + 1 if abs(d) < QUIET else 0


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    samples = hinge_rotation(sys.argv[1])
    if not samples:
        sys.exit("No gyro rows found in " + sys.argv[1])

    by_step, order = {}, []
    for t, step, first, back in jolts(samples):
        if step not in by_step:
            by_step[step] = []
            order.append(step)
        by_step[step].append((t, first, back))

    for step in order:
        rows = by_step[step]
        negative = sum(1 for _, first, _ in rows if first < 0)
        print(f"\n{step}: {len(rows)} jolts, {negative} started negative")
        for t, first, back in rows:
            print(f"  {t:7.2f}s   first {first:+5.2f}   spring-back {back:+5.2f}")


if __name__ == "__main__":
    main()
