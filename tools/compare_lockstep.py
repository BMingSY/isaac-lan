#!/usr/bin/env python3
"""Show inventory changes at the first divergent check in two single-run runtime.log files."""

import argparse
import json
from pathlib import Path
import re

from testing.lockstep_inventory import compare_checks


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("host", type=Path)
    parser.add_argument("client", type=Path)
    args = parser.parse_args()
    logs = [path.read_text(encoding="utf-8", errors="replace") for path in (args.host, args.client)]
    if any(log.count("sync_mode=lockstep") > 1 for log in logs):
        parser.error("Select a single runtime.log from each side")
    seeds = {seed for log in logs for seed in re.findall(r"\brun_begin seed=(\w+)", log)}
    if len(seeds) > 1:
        parser.error("Run seeds do not match")
    result = compare_checks(*logs)
    if not result["common_checks"]:
        parser.error("The two logs have no checks at a common tick")
    print(json.dumps(result, indent=2))
    return int(result["first_difference"] is not None)


if __name__ == "__main__":
    raise SystemExit(main())
