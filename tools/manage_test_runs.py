#!/usr/bin/env python3
"""Preview test storage. Archive only reviewed repeated successes to a new directory."""

import argparse
from collections import Counter
import json
from pathlib import Path
from testing.artifacts import relocate, scan


def size(n):
    return f"{n / (1024 * 1024):,.1f} MiB"


def display(report):
    runs = report["runs"]
    print(f"{report['root']}  {size(report['bytes'])}  ({len(runs)} entries)")
    print("Allocated (where available)", size(report["allocated_bytes"]))
    for field in ("type", "status", "month"):
        totals, counts = Counter(), Counter()
        for row in runs:
            label = row["date"][:7] if field == "month" else row[field]
            totals[label] += row["bytes"]
            counts[label] += 1
        print(field, " | ".join(f"{k}  {counts[k]}  {size(totals[k])}" for k in sorted(totals)))
    print("Largest entries (UTC)")
    for row in runs[:15]:
        print(size(row["bytes"]), row["date"][:10], row["type"], row["status"], row["path"])
    print("Repeated success artifacts", size(report["archive_bytes"]))
    for item in report["candidates"]:
        print(size(item["bytes"]), item["source"], "  keep", item["keep"])
    if report["candidates"]:
        print(
            "To relocate these files, repeat with --archive-to NEW_DIRECTORY --confirm",
            report["confirmation"],
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root", type=Path, default=Path(__file__).resolve().parents[1] / "test-runs"
    )
    parser.add_argument("--min-age-days", type=int, default=7)
    parser.add_argument(
        "--json", action="store_true", help="Print all entries and candidates as JSON"
    )
    parser.add_argument("--archive-to", type=Path, help="New directory, preferably on another disk")
    parser.add_argument("--confirm", help="Exact confirmation digest from the read-only preview")
    args = parser.parse_args()
    if (args.archive_to is None) != (args.confirm is None):
        parser.error("--archive-to and --confirm are required together")
    try:
        if args.archive_to:
            report = relocate(args.root, args.min_age_days, args.archive_to, args.confirm)
            report["archived_to"] = str(args.archive_to.resolve())
        else:
            report = scan(args.root, args.min_age_days)
    except (OSError, ValueError) as error:
        parser.error(str(error))
    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    elif args.archive_to:
        print("Archived", size(report["archive_bytes"]), "to", report["archived_to"])
    else:
        display(report)


if __name__ == "__main__":
    main()
