#!/usr/bin/env python3
"""Scan a checksum-pinned Windows installer and its contents without running them."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
from zipfile import ZipFile

# Windows PowerShell ships the Defender module on Windows Server.
UPDATE_AND_QUERY = """
$ErrorActionPreference = 'Stop'
Update-MpSignature -UpdateSource MMPC
Get-MpComputerStatus | Select-Object AMServiceEnabled, AntivirusEnabled, AMEngineVersion,
    AntivirusSignatureVersion, AntivirusSignatureAge, DefenderSignaturesOutOfDate |
    ConvertTo-Json -Compress
"""
MAX_SIGNATURE_AGE_DAYS = 1
COMMAND_TIMEOUT_SECONDS = 180
CUSTOM_SCAN = "3"


def run_command(args):
    return subprocess.run(
        args,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
        timeout=COMMAND_TIMEOUT_SECONDS,
        check=False,
    )


def update_defender(report):
    update = run_command(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", UPDATE_AND_QUERY]
    )
    if update.returncode:
        raise RuntimeError(f"Defender update failed ({update.returncode}): {update.stdout}")
    status = json.loads(update.stdout)
    report["defender"] = status
    if not (
        status["AMServiceEnabled"] is True
        and status["AntivirusEnabled"] is True
        and status["AMEngineVersion"]
        and status["AntivirusSignatureVersion"]
        and status["DefenderSignaturesOutOfDate"] is False
        and 0 <= status["AntivirusSignatureAge"] <= MAX_SIGNATURE_AGE_DAYS
    ):
        raise RuntimeError("Defender or current security intelligence unavailable")


def scan_target(target):
    scanner = Path(os.environ["ProgramFiles"]) / "Windows Defender" / "MpCmdRun.exe"
    # This custom scan ignores file exclusions, inspects archives and reports
    # detections on stdout without modifying the targets or system policy.
    result = run_command(
        [scanner, "-Scan", "-ScanType", CUSTOM_SCAN, "-File", target, "-DisableRemediation"]
    )
    return {"exit_code": result.returncode, "output": result.stdout}


def scan(archive, expected_sha256, report):
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    report["sha256"] = digest
    if digest != expected_sha256:
        raise ValueError("Installer differs from the validated build")

    update_defender(report)
    report["scans"]["zip"] = scan_target(archive)
    with (
        tempfile.TemporaryDirectory(prefix="isaac-lan-scan-") as folder,
        ZipFile(archive) as bundle,
    ):
        extracted = Path(folder)
        bundle.extractall(extracted)
        files = [item for item in bundle.infolist() if not item.is_dir()]
        if not files:
            raise ValueError("Empty installer")
        report["file_count"] = len(files)
        report["scans"]["extracted"] = scan_target(extracted)

        # Exit 2 covers both detections and scan errors. Neither may authorize a release.
        if any(
            result["exit_code"] != 0 or not result["output"].strip()
            for result in report["scans"].values()
        ):
            raise RuntimeError("Defender detected a threat or could not complete the scan")
        for item in files:
            if (extracted / item.filename).read_bytes() != bundle.read(item):
                raise ValueError(f"Extracted file changed during scan: {item.filename}")
    if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
        raise ValueError("Installer changed during scan")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--sha256", required=True, help="Digest recorded by the build job")
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args(argv)
    report = {
        "archive": args.archive.name,
        "expected_sha256": args.sha256,
        "started_utc": datetime.now(timezone.utc).isoformat(),
        "scans": {},
        "passed": False,
    }
    try:
        scan(args.archive.resolve(), args.sha256, report)
        report["passed"] = True
    except Exception as error:
        report["error"] = str(error)
        raise
    finally:
        args.report.parent.mkdir(exist_ok=True, parents=True)
        args.report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
