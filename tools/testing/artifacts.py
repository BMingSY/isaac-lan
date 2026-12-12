"""Read-only test evidence inventory and verified relocation of repeated success artifacts."""

import csv
from collections import defaultdict
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import time


PROTECTED = {
    "release": r"release|acceptance|(?:^|/)v?\d+\.\d+\.\d+",
    "performance": r"perf|bench|baseline|pressure|latency|response|comparison|compare|trend",
    "manual": r"manual|feedback|video|trailer|bilibili|workshop",
}
OUTCOMES = ("report.json", "summary.json", "result.json")
BUILD_FILES = {"tested-probe.dll", "tested-loader.dll"}
ROLE = re.compile(r"(?:host|client\d*)")
DAY = 86400


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def outcome(path):
    try:
        data = json.loads(path.read_bytes())
    except (ValueError, UnicodeError):
        return "unknown", {}
    if not isinstance(data, dict):
        return "unknown", {}
    flags = [
        data[k] for k in ("passed", "pass", "clean_exit", "scenario_pass", "restored") if k in data
    ]
    if (
        data.get("status") in ("failed", "error")
        or data.get("error")
        or data.get("close_errors")
        or data.get("cleanup_error")
        or data.get("restoration_error")
        or data.get("returncode", 0) != 0
        or any(value is False for value in flags)
    ):
        return "failed", data
    if data.get("status", "passed") != "passed" or any(value is not True for value in flags):
        return "unknown", data
    if path.name == "result.json":
        return ("passed" if data.get("pass") and data.get("clean_exit") else "unknown"), data
    return ("passed" if data.get("passed") is True else "unknown"), data


def recording_key(result):
    # Generated launch ports and process IDs can differ for the same scenario.
    runs = result.get("runs")
    if (
        not isinstance(runs, list)
        or len(runs) < 2
        or not all(isinstance(r, dict) and r.get("role") and r.get("game_sha256") for r in runs)
    ):
        return None
    if not result.get("source_script_sha256") or not result.get("dll_sha256"):
        return None
    settings = result.get("scenario_config")
    if not isinstance(settings, dict) or not all(
        isinstance(settings.get(r["role"]), dict) for r in runs
    ):
        return None
    identity = {
        k: result.get(k)
        for k in (
            "source_script_sha256",
            "dll_sha256",
            "loader_sha256",
            "mods",
            "mod_roles",
            "one_way_latency_ms",
            "relay_profile",
        )
    }
    identity["games"] = [(r["role"], r["game_sha256"]) for r in runs]
    identity["settings"] = {
        role: {k: v for k, v in settings[role].items() if k != "port"}
        for role, _ in identity["games"]
    }
    return json.dumps(identity, sort_keys=True)


def indexed_frames(directory, files):
    if "frames.csv" not in files:
        return []
    try:
        with (directory / "frames.csv").open(encoding="utf-8-sig", newline="") as stream:
            names = [row["file"] for row in csv.DictReader(stream)]
    except (ValueError, KeyError, csv.Error):
        return []
    if (
        not names
        or len(names) != len(set(names))
        or not all(name in files and re.fullmatch(r"\d+\.png", name) for name in names)
    ):
        return []
    return ["frames.csv", *names]


def protection(name):
    return next(
        (kind for kind, pattern in PROTECTED.items() if re.search(pattern, name, re.I)), None
    )


def stamp(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError(f"Not a single regular file: {path}")
    return info.st_size, info.st_mtime_ns, info.st_ctime_ns, info.st_dev, info.st_ino


def scan(root, min_age_days):
    """Count each file once. A nested suite has its own entry and inherits enclosing failures."""
    if root.is_symlink():
        raise ValueError("Select the actual test root")
    root = root.resolve(strict=True)
    if not root.is_dir() or min_age_days < 0:
        raise ValueError("Expected a test directory and a nonnegative age")
    cutoff = time.time() - min_age_days * DAY
    runs, groups = {}, defaultdict(list)

    def visit(path, run=None, engine=None):
        with os.scandir(path) as entries:
            children, files, unsafe = [], {}, False
            for entry in entries:
                info = entry.stat(follow_symlinks=False)
                if stat.S_ISDIR(info.st_mode):
                    children.append(entry.name)
                elif stat.S_ISREG(info.st_mode):
                    files[entry.name] = info
                    unsafe |= info.st_nlink != 1
                else:
                    unsafe = True
        relative = path.relative_to(root).as_posix()
        reports = [name for name in OUTCOMES if name in files]
        if (
            run is None
            or path.parent == root
            or reports
            and (reports != ["result.json"] or not run["statuses"])
        ):
            inherited = run and (run["blocked"] or bool(run["statuses"] - {"passed"}))
            kind = protection(root.name + "/" + relative)
            run = runs[relative] = {
                "path": relative,
                "bytes": 0,
                "allocated_bytes": 0,
                "latest": 0,
                "statuses": set(),
                "type": kind or "other",
                "blocked": kind or ("parent" if inherited else None),
            }
            engine = None
        if unsafe or any(name in files for name in (".keep", "processes.json", "report.json.tmp")):
            run["blocked"] = "pinned, live or linked"
        for name in reports:
            status, data = outcome(path / name)
            run["statuses"].add(status)
            command = data.get("command")
            if isinstance(command, list):
                run["blocked"] = run["blocked"] or protection(" ".join(map(str, command)))
            if name == "result.json":
                engine = (path, recording_key(data))
                if run["type"] == "other":
                    run["type"] = "game"
            elif data.get("game_started") is False:
                run["type"] = "offline"
        for name, info in files.items():
            run["bytes"] += info.st_size
            run["allocated_bytes"] += (
                info.st_blocks * 512 if hasattr(info, "st_blocks") else info.st_size
            )
            run["latest"] = max(run["latest"], info.st_mtime)
            if name.lower().endswith((".dmp", ".mdmp", ".core")):
                run["blocked"] = "dump"
            if name == "CMakeCache.txt" and run["type"] == "other":
                run["type"] = "build"
        if engine:
            base, key = engine
            if path == base:
                for name in BUILD_FILES & files.keys():
                    groups[("build", name, files[name].st_size)].append((run, path, [name]))
                for name in files:
                    role = name.removesuffix("-recording.mkv")
                    if key and role != name and ROLE.fullmatch(role):
                        groups[("video", key, role)].append((run, path, [name]))
            elif (
                key
                and path.name == "frames"
                and path.parent.parent == base
                and ROLE.fullmatch(path.parent.name)
            ):
                names = indexed_frames(path, files)
                if names:
                    groups[("frames", key, path.parent.name)].append((run, path, names))
        for child in sorted(children):
            visit(path / child, run, engine)

    visit(root)
    for run in runs.values():
        if run["path"] != ".":
            for parent in Path(run["path"]).parents:
                enclosing = runs.get(parent.as_posix())
                if enclosing and enclosing["blocked"] not in (None, "unknown", "recent"):
                    run["blocked"] = run["blocked"] or "parent"
                    break
        statuses = run.pop("statuses")
        run["status"] = (
            "failed" if "failed" in statuses else "passed" if statuses == {"passed"} else "unknown"
        )
        if run["status"] != "passed" or run["latest"] > cutoff:
            run["blocked"] = run["blocked"] or (
                "recent" if run["status"] == "passed" else run["status"]
            )
        run["date"] = datetime.fromtimestamp(run.pop("latest"), timezone.utc).isoformat()

    candidates = []
    for (kind, _, _), entries in groups.items():
        eligible = [entry for entry in entries if not entry[0]["blocked"]]
        if len(eligible) < 2:
            continue
        keepers = {}
        for run, directory, names in sorted(
            eligible, key=lambda e: (e[0]["date"], str(e[1])), reverse=True
        ):
            identity = sha256(directory / names[0]) if kind == "build" else kind
            source = directory / names[0] if kind != "frames" else directory
            if identity not in keepers:
                keepers[identity] = source.relative_to(root).as_posix()
                continue
            stats = [stamp(directory / name) for name in names]
            candidates.append(
                {
                    "source": source.relative_to(root).as_posix(),
                    "kind": kind,
                    "bytes": sum(s[0] for s in stats),
                    "keep": keepers[identity],
                    "files": len(names),
                    "signature": hashlib.sha256(
                        json.dumps([identity, names, stats]).encode()
                    ).hexdigest(),
                }
            )
    rows = sorted((row for row in runs.values() if row["bytes"]), key=lambda row: -row["bytes"])
    candidates.sort(key=lambda row: row["source"])
    token = hashlib.sha256(
        json.dumps([str(root), min_age_days, candidates], sort_keys=True).encode()
    ).hexdigest()
    return {
        "root": str(root),
        "min_age_days": min_age_days,
        "bytes": sum(r["bytes"] for r in rows),
        "allocated_bytes": sum(r["allocated_bytes"] for r in rows),
        "archive_bytes": sum(c["bytes"] for c in candidates),
        "confirmation": token,
        "candidates": candidates,
        "runs": rows,
    }


def relocate(root, min_age_days, destination, confirmation):
    """Recompute the allowlist. Never consume a user-edited list of paths."""
    report = scan(root, min_age_days)
    root = Path(report["root"])
    destination = destination.resolve()
    if confirmation != report["confirmation"] or not report["candidates"]:
        raise ValueError("No matching candidates. Review a new preview before archiving")
    if destination.is_relative_to(root):
        raise ValueError("Choose a new archive directory outside the test root")
    destination.mkdir(exist_ok=False)
    manifest = {}
    for item in report["candidates"]:
        source = root / item["source"]
        paths = [source]
        if item["kind"] == "frames":
            names = indexed_frames(source, {p.name for p in source.iterdir()})
            paths = [source / name for name in names]
        for path in paths:
            if path.resolve() != path:
                raise ValueError(f"Linked path: {path}")
            relative = path.relative_to(root)
            target = destination / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            before = stamp(path)
            shutil.copy2(path, target)
            digest = sha256(target)
            if digest != sha256(path) or stamp(path) != before:
                raise ValueError(f"Changed during copy: {path}")
            manifest[relative.as_posix()] = (before, digest)
    (destination / "archive.json").write_text(
        json.dumps({"preview": report, "files": manifest}, indent=2)
    )
    if scan(root, min_age_days)["confirmation"] != confirmation:
        raise ValueError("Candidate set changed during copy. Originals retained")
    for name, (before, digest) in manifest.items():
        path = root / name
        if path.resolve() != path or stamp(path) != before or sha256(destination / name) != digest:
            raise ValueError(f"Archive or original changed: {name}")
        path.unlink()
    return report
