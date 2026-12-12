#!/usr/bin/env python3
"""Summarize bounded periodic metrics without mistaking asset loading for leaks."""

import argparse
import json
from pathlib import Path
from testing.performance import extent, summarize, summarize_tree


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    report = json.dumps(summarize_tree(args.directory), indent=2) + "\n"
    if args.output:
        args.output.write_text(report)
    else:
        print(report, end="")


if __name__ == "__main__":
    main()
