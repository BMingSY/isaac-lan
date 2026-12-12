#!/usr/bin/env python3
"""Archive closed gameplay recordings as lossless RGB video; keep frame indexes."""

import argparse
import json
from pathlib import Path
import shutil
from testing.recording import archive


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("directory", type=Path)
    p.add_argument("--ffmpeg", type=Path, default=shutil.which("ffmpeg"))
    args = p.parse_args()
    if not args.ffmpeg:
        p.error("Provide --ffmpeg or put ffmpeg on PATH")
    print(json.dumps(archive(args.directory, args.ffmpeg), indent=2))
