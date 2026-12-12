#!/usr/bin/env python3
"""Freeze rendered checkpoints from a completed single-session regression."""

import argparse
import json
from pathlib import Path
from testing.checkpoints import capture


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--manifest", type=Path, required=True)
    args = parser.parse_args()
    print(json.dumps(capture(args.directory, args.manifest), indent=2))
