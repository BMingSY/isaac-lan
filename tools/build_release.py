#!/usr/bin/env python3
"""Build a versioned installer ZIP and its SHA-256 file. Does not publish."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import tempfile
from zipfile import ZIP_DEFLATED, ZipFile

from build_package import build_bundle
from game_profiles import release_name


def release(build_directories, output, tag, *, experimental_lockstep=False):
    version = (Path(__file__).resolve().parents[1] / "VERSION").read_text().strip()
    if not re.fullmatch(r"\d+\.\d+\.\d+", version) or tag != f"v{version}":
        raise ValueError("Release tag must match VERSION")
    for directory in build_directories:
        cache = (directory / "CMakeCache.txt").read_text()
        flag = re.search(r"^ISAAC_LAN_ENABLE_LOCKSTEP:BOOL=(.*)$", cache, re.MULTILINE)
        enabled = bool(flag and flag[1].upper() in {"ON", "1", "YES", "TRUE", "Y"})
        if enabled != experimental_lockstep:
            raise ValueError(f"ISAAC_LAN_ENABLE_LOCKSTEP does not match package type: {directory}")
    name = release_name(tag, experimental_lockstep=experimental_lockstep)
    output.mkdir(parents=True, exist_ok=True)
    package = output / name
    archive = output / f"{name}.zip"
    checksum = output / f"{name}.zip.sha256"
    if package.exists() or archive.exists() or checksum.exists():
        raise FileExistsError("Release output already exists; choose a fresh directory")
    with tempfile.TemporaryDirectory(dir=output) as temporary:
        staging = Path(temporary)
        payload = build_bundle(
            build_directories, staging / name, strip_binaries=not experimental_lockstep
        )
        if experimental_lockstep:
            guide = Path(__file__).resolve().parents[1] / "docs/lockstep.md"
            shutil.copy2(guide, staging / name / "LOCKSTEP.md")
        packed = staging / archive.name
        with ZipFile(packed, "w", compression=ZIP_DEFLATED, compresslevel=9) as zipped:
            for path in sorted((staging / name).rglob("*")):
                if path.is_file():
                    zipped.write(path, path.relative_to(staging).as_posix())
        digest = hashlib.sha256(packed.read_bytes()).hexdigest()
        (staging / checksum.name).write_text(f"{digest}  {archive.name}\n", encoding="ascii")
        (staging / name).rename(package)
        packed.rename(archive)
        (staging / checksum.name).rename(checksum)
    return {"tag": tag, "archive": str(archive), "sha256": digest, "payload": payload}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--build",
        type=Path,
        action="append",
        required=True,
        help="Repeat for each supported backend",
    )
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--experimental-lockstep", action="store_true")
    args = parser.parse_args()
    result = release(
        args.build, args.output, args.tag, experimental_lockstep=args.experimental_lockstep
    )
    print(json.dumps(result, indent=2))
