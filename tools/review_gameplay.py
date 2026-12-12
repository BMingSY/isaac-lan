#!/usr/bin/env python3
"""Make automatic filmstrips and flag dark scene frames around peer door entries.

Candidates require visual review. This does not certify all rendering or catch
flashes shorter than the isolated recorder's sampling interval.
"""

import argparse
import json
from pathlib import Path
import shutil
from testing.recording_review import review


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("directory", type=Path)
    p.add_argument("--ffmpeg", type=Path, default=shutil.which("ffmpeg"))
    args = p.parse_args()
    if not args.ffmpeg:
        p.error("Provide --ffmpeg or put ffmpeg on PATH")
    result = review(args.directory, args.ffmpeg)
    print(
        json.dumps(
            {
                "checks": len(result["checks"]),
                "dark_frame_candidates": result["dark_frame_candidates"],
            }
        )
    )
