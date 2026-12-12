#!/usr/bin/env python3
"""Check actual MC_POST_RENDER positions, including frames between snapshots."""

import argparse
import json
from pathlib import Path
from testing.state_motion import measure, passed


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixed", type=Path)
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    result = {"fixed": measure(args.fixed)}
    if not passed(result["fixed"]):
        raise AssertionError(result)
    if args.baseline:
        result["baseline"] = measure(args.baseline)
    args.output.write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result, indent=2))
