"""Check the selected labs against local Steam state without touching subscriptions or mods."""

import os
from pathlib import Path
import re
import sys

MANIFEST = "workshop/appworkshop_250900.acf"
OVERRIDE = "ISAAC_LAN_WORKSHOP_MANIFEST"
HINT = "workshop-manifest.txt"


def remember_library(game, lab):
    for parent in game.resolve().parents:
        if parent.name.lower() == "steamapps" and (parent / MANIFEST).is_file():
            (lab / HINT).write_text(str(parent / MANIFEST), encoding="utf-8")
            return


def manifest_path(lab):
    if os.environ.get(OVERRIDE):
        return Path(os.environ[OVERRIDE]).expanduser().resolve(strict=True)
    hint = lab / HINT
    if hint.is_file():
        candidate = Path(hint.read_text(encoding="utf-8").strip())
        if candidate.is_file():
            return candidate
    # Older WSL labs have no source path. Only use an unambiguous same-drive library.
    candidates = []
    for parent in lab.resolve().parents:
        if parent.parent == Path("/mnt") or parent == Path(parent.anchor):
            candidates.extend(
                parent / name / "steamapps" / MANIFEST
                for name in ("Steam", "SteamLibrary", "Program Files (x86)/Steam")
            )
            break
    found = [p for p in candidates if p.is_file()]
    return found[0] if len(found) == 1 else None


def read_manifest(path):
    tokens = iter(re.findall(r'"([^"]*)"|([{}])', path.read_text(encoding="utf-8-sig")))

    def section():
        result = {}
        for key, mark in tokens:
            if mark == "}":
                return result
            value, child = next(tokens, (None, None))
            if mark or value is None or child == "}":
                break
            result[key] = section() if child else value
        raise ValueError(f"Incomplete Workshop manifest: {path}")

    if next(tokens, None) != ("AppWorkshop", "") or next(tokens, None) != ("", "{"):
        raise ValueError(f"Invalid Workshop manifest: {path}")
    data = section()
    if data.get("appid") != "250900":
        raise ValueError(f"Unexpected Workshop game: {path}")
    return data


def check_workshop(labs):
    manifests = {}
    issues = []
    for lab in labs:
        mods = lab / "game/mods"
        if not mods.is_dir():
            continue
        path = manifest_path(lab)
        if not path:
            continue
        if path not in manifests:
            manifests[path] = read_manifest(path)
        data = manifests[path]
        for directory in sorted(mods.iterdir()):
            # Disabled workshop copies can still trigger a native Lua reload.
            match = re.search(r"_(\d+)$", directory.name)
            if not match or directory.name.startswith("lan_compat_"):
                continue
            item = match[1]
            local = directory / "metadata.xml"
            if not local.is_file():
                continue
            content = local.read_bytes()
            if not re.search(rb"<id>\s*" + item.encode() + rb"\s*</id>", content):
                continue
            installed = data.get("WorkshopItemsInstalled", {}).get(item, {})
            detail = data.get("WorkshopItemDetails", {}).get(item, {})
            current, latest = installed.get("manifest"), detail.get("latest_manifest")
            cached = path.parent / "content/250900" / item / "metadata.xml"
            if (path.parent / "downloads/250900" / item).is_dir():
                reason = "Workshop download in progress"
            elif (
                installed
                and cached.is_file()
                and cached.stat().st_mtime_ns > local.stat().st_mtime_ns
                and cached.read_bytes() != content
            ):
                reason = "isolated Workshop copy is older than the Steam cache"
            else:
                if current and latest and latest != "0" and current != latest:
                    print(f"{lab.name}/{directory.name}: Workshop update pending", file=sys.stderr)
                continue
            issues.append(f"{lab.name}/{directory.name}: {reason}")
    if issues:
        raise ValueError("Workshop preflight failed before launch:\n" + "\n".join(issues))
