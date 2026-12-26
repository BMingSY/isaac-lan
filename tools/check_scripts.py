#!/usr/bin/env python3
"""Compile project Python and Lua scripts without starting the game."""

from pathlib import Path
import shutil
import py_compile
import subprocess
import tempfile

from testing.gameplay import build
from testing.endings import build as build_endings
from testing.bosses import build as build_bosses
from testing.special_routes import build as build_special
from testing.scenes import build_scene_suite
from testing.release import build_suite as build_release

ROOT = Path(__file__).resolve().parents[1]
LUAC = shutil.which("luac5.3") or "luac"


def main():
    files = (
        subprocess.check_output(
            ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"], cwd=ROOT
        )
        .decode()
        .split("\0")
    )
    for name in sorted(set(files)):
        if name.endswith(".py"):
            py_compile.compile(str(ROOT / name), doraise=True)
        elif name.endswith(".lua"):
            subprocess.run([LUAC, "-p", str(ROOT / name)], check=True)
    with tempfile.TemporaryDirectory() as temporary:
        suite = Path(temporary) / "gameplay.lua"
        build(suite)
        subprocess.run([LUAC, "-p", str(suite)], check=True)
        endings = Path(temporary) / "endings.lua"
        build_endings(endings)
        subprocess.run([LUAC, "-p", str(endings)], check=True)
        build_endings(endings, ["ascent"])
        subprocess.run([LUAC, "-p", str(endings)], check=True)
        bosses = Path(temporary) / "bosses.lua"
        for shard in range(3):
            build_bosses(bosses, shard, 3)
            subprocess.run([LUAC, "-p", str(bosses)], check=True)
        scenes = Path(temporary) / "scenes.lua"
        build_scene_suite(scenes)
        subprocess.run([LUAC, "-p", str(scenes)], check=True)
        release = Path(temporary) / "release.lua"
        for backend in ("repentance", "repentance_plus"):
            build_release(release, "C:/owned-lab/coordination", backend=backend)
            subprocess.run([LUAC, "-p", str(release)], check=True)
        special = Path(temporary) / "special.lua"
        build_special(special)
        subprocess.run([LUAC, "-p", str(special)], check=True)
        build_special(
            special, ["motion", "floor-items", "mod-integrations", "shared-curses", "ascent-compat"]
        )
        subprocess.run([LUAC, "-p", str(special)], check=True)
        build_special(
            special, ["lanbot", "lanbot-campaign", "lanbot-spiders", "lanbot-greed", "lanbot-run"]
        )
        subprocess.run([LUAC, "-p", str(special)], check=True)
        build_special(special, ["greed", "greedier"])
        subprocess.run([LUAC, "-p", str(special)], check=True)
        build_special(special, ["greed", "greedier", "endings"], first_floor=True)
        subprocess.run([LUAC, "-p", str(special)], check=True)
        build_special(special, ["room-entry"])
        subprocess.run([LUAC, "-p", str(special)], check=True)
        build_special(
            special,
            [
                "party-compat",
                "item-generation",
                "item-scope",
                "victory-lap",
                "victory-no",
                "campaign",
            ],
        )
        subprocess.run([LUAC, "-p", str(special)], check=True)
    print("PASS Python, Lua and bundled gameplay syntax")


if __name__ == "__main__":
    main()
