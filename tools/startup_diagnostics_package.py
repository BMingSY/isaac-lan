"""Files shipped with the Windows startup diagnostic and their on-disk encoding."""

from pathlib import Path
import shutil


DIRECTORY = "startup-diagnostics"
LAUNCHERS = ("Diagnose-Startup.cmd", "Analyze-Startup-Trace.cmd")
FILES = frozenset(LAUNCHERS) | {
    f"{DIRECTORY}/{name}"
    for name in (
        "Capture.ps1",
        "Report.ps1",
        "Findings.ps1",
        "ReplayFacts.ps1",
        "LaunchPolicy.cs",
        "TraceReader.cs",
        "IsaacLAN.pmc",
    )
}


def stage(source: Path, output: Path):
    (output / DIRECTORY).mkdir()
    for name in sorted(FILES):
        original = source / name
        target = output / name
        if target.suffix in (".cmd", ".ps1"):
            # Windows PowerShell 5.1 needs a BOM to read the Chinese report strings.
            encoding = "ascii" if target.suffix == ".cmd" else "utf-8-sig"
            target.write_bytes(
                original.read_text(encoding=encoding).replace("\n", "\r\n").encode(encoding)
            )
        else:
            shutil.copyfile(original, target)
