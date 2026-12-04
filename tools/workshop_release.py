#!/usr/bin/env python3
"""Prepare, publish or verify the existing Isaac LAN Workshop item (Windows/WSL)."""

import argparse
from extension_package import prepare_update
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
import urllib.request
import xml.etree.ElementTree as ET
from xml.sax.saxutils import escape

ROOT = Path(__file__).resolve().parents[1]
ITEM_ID = "3817760679"
TITLE = "Isaac LAN / 局域网联机"
LANGUAGES = ("english", "schinese")
BASE_FILES = ("main.lua", "metadata.xml", "preview.png", "安装说明.txt")
DESCRIPTION_LIMIT = 8000
PREVIEW_LIMIT = 1024 * 1024
PREVIEW_SUFFIXES = (".png", ".jpg", ".jpeg", ".gif")


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def write_json(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def file_hashes(directory):
    result = {}
    for path in sorted(directory.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"Symlinks are not allowed: {path}")
        if path.is_file():
            result[path.relative_to(directory).as_posix()] = digest(path)
    return result


def steam_notes(text):
    if not text.strip() or "\0" in text:
        raise ValueError("Release notes are empty or invalid")
    # Formatting only; preserve every word of the reviewed release notes.
    return re.sub(
        r"^(?:## (.+)|\*\*(.+)\*\*)$",
        lambda match: f"[b]{match[1] or match[2]}[/b]",
        text,
        flags=re.MULTILINE,
    )


def plain_guide(text):
    """Keep commands and URLs readable outside the Workshop BBCode renderer."""
    counters = []

    def render(match):
        if match["code"] is not None:
            return match["code"]
        if match["url"] is not None:
            return f"{match['label']} ({match['url']})"
        if match["list"]:
            counters.append(0 if match["list"] == "olist" else None)
        elif match["end"]:
            if not counters:
                return match[0]
            counters.pop()
        elif match["item"]:
            if not counters:
                return match[0]
            if counters[-1] is None:
                return "- "
            counters[-1] += 1
            return f"{counters[-1]}. "
        return ""

    return re.sub(
        r"\[code\](?P<code>.*?)\[/code\]"
        r"|\[url=(?P<url>https?://[^\]\n]+)\](?P<label>[^\n]*?)\[/url\]"
        r"|^\[(?P<list>o?list)\](?:\n|$)|^\[/(?P<end>o?list)\](?:\n|$)"
        r"|^(?P<item>\[\*\])|\[/?(?:h[1-3]|b)\]",
        render,
        text,
        flags=re.DOTALL | re.MULTILINE,
    ).rstrip("\n")


def windows_path(path):
    path = Path(path).resolve()
    if os.name == "nt":
        return str(path)
    return subprocess.check_output(["wslpath", "-w", str(path)], text=True).strip()


def local_path(path):
    if os.name == "nt":
        return Path(path)
    return Path(subprocess.check_output(["wslpath", "-u", path], text=True).strip())


class Steam:
    def __init__(self, helper, game):
        self.helper = helper.resolve()
        self.dll = game.resolve() / "steam_api.dll"

    def call(self, command, prefix, *arguments):
        args = [str(self.helper), command, windows_path(self.dll), ITEM_ID, windows_path(prefix)]
        args.extend(windows_path(arg) if isinstance(arg, Path) else arg for arg in arguments)
        with prefix.with_suffix(".log").open("wb") as log:
            result = subprocess.run(args, stdout=log, stderr=subprocess.STDOUT, timeout=210)
        if result.returncode:
            raise RuntimeError(f"Steam {command} failed; see {prefix.with_suffix('.log')}")
        response = read_json(prefix.with_suffix(".json"))
        if response.get("item_id") != ITEM_ID:
            raise ValueError("Steam returned a different Workshop item")
        return response

    def query(self, prefix, language):
        return self.call("query", prefix, language)

    def download(self, prefix):
        return local_path(self.call("download", prefix)["folder"])

    def update(self, prefix, content, notes):
        return self.call("update", prefix, content, notes)

    def update_page(self, prefix, content, notes, language, description, preview, title=None):
        return self.call(
            "update-page",
            prefix,
            content or "-",
            notes,
            language,
            description,
            preview or "-",
            *([title] if title else []),
        )


def query_metadata(steam, directory):
    directory.mkdir(parents=True, exist_ok=False)
    result = {}
    for language in LANGUAGES:
        value = steam.query(directory / language, language)
        if (
            value.get("item_id") != ITEM_ID
            or value.get("visibility") != 0
            or value.get("banned") is not False
            or not value.get("owner")
        ):
            raise ValueError("Unexpected Workshop identity or visibility")
        result[language] = value
    if result["english"]["title"] != TITLE:
        raise ValueError("Workshop title differs; review it before publishing")
    # Steam may return an empty localized title; preserve it instead of renaming it.
    return result


def check_archive(archive, tag):
    result = subprocess.run(
        [
            sys.executable,
            str(ROOT / "tools/check_release.py"),
            str(archive),
            "--tag",
            tag,
            "--allow-legacy",
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    return json.loads(result.stdout)


def description_with_notes(tag, formatted, original, replace_version=None, *, guide=None):
    if replace_version is not None:
        if not re.fullmatch(r"v\d+\.\d+\.\d+", replace_version):
            raise ValueError("Expected the version of the leading Workshop notes")
        previous = re.fullmatch(
            rf"Isaac LAN {re.escape(replace_version)}\r?\n\r?\n.+?"
            r"\r?\n\r?\n-----\r?\n\r?\n(.+)",
            original,
            flags=re.DOTALL,
        )
        if previous is None or not previous[1].strip():
            raise ValueError(f"Expected leading Workshop notes for {replace_version}")
        original = previous[1]
    if guide is not None:
        original = guide
    description = f"Isaac LAN {tag}\n\n{formatted.rstrip()}\n\n-----\n\n{original}"
    if "\0" in description or len(description.encode("utf-8")) >= DESCRIPTION_LIMIT:
        raise ValueError("Workshop description exceeds the Steam UTF-8 limit")
    return description


def preview_digest(url):
    if not url.startswith("https://"):
        raise ValueError("Workshop preview must use HTTPS")
    with urllib.request.urlopen(url, timeout=30) as response:
        return hashlib.sha256(response.read()).hexdigest()


def prepare(
    steam,
    archive,
    notes,
    output,
    tag,
    *,
    prepend_notes=False,
    replace_notes_version=None,
    guide=None,
    preview=None,
    preview_upload=None,
):
    if not re.fullmatch(r"v\d+\.\d+\.\d+", tag):
        raise ValueError("Expected a release tag such as v0.4.2")
    if prepend_notes and replace_notes_version is not None:
        raise ValueError("Choose either prepend or replacement notes")
    updates_notes = prepend_notes or replace_notes_version is not None
    guide_text = None
    if guide is not None:
        if not updates_notes:
            raise ValueError("A Workshop guide requires an update to both descriptions")
        guide_text = guide.read_text(encoding="utf-8-sig").rstrip("\n")
        if not guide_text.strip() or "\0" in guide_text or "-----" in guide_text.splitlines():
            raise ValueError("Expected a nonempty Workshop guide without a notes separator")
    checked = check_archive(archive, tag)
    reviewed = notes.read_text(encoding="utf-8-sig")
    formatted = steam_notes(reviewed)
    if preview is not None and (preview.is_symlink() or not preview.is_file()):
        raise ValueError("Preview must be a regular local file")
    if preview_upload is not None and preview is None:
        raise ValueError("An upload preview requires the original content preview")
    upload_image = preview_upload if preview_upload is not None else preview
    if upload_image is not None and (
        upload_image.is_symlink()
        or not upload_image.is_file()
        or upload_image.suffix.lower() not in PREVIEW_SUFFIXES
        or not 0 < upload_image.stat().st_size < PREVIEW_LIMIT
    ):
        raise ValueError("Workshop upload preview must be a regular PNG/JPG/GIF smaller than 1 MB")
    output.mkdir(parents=True, exist_ok=False)
    before = query_metadata(steam, output / "before")
    base = steam.download(output / "base-download")
    metadata = ET.parse(base / "metadata.xml")
    if metadata.getroot().findtext("id") != ITEM_ID:
        raise ValueError("Downloaded metadata belongs to another Workshop item")
    if metadata.getroot().find("version") is None:
        raise ValueError("Downloaded metadata has no version")
    content = output / "content"
    content.mkdir()
    for name in BASE_FILES:
        if (base / name).is_symlink():
            raise ValueError("Workshop base contains a symlink")
        shutil.copy2(base / name, content / name)
    original = (base / "metadata.xml").read_bytes().decode("utf-8")
    updated, count = re.subn(r"<version>[^<]*</version>", f"<version>{tag[1:]}</version>", original)
    if count != 1:
        raise ValueError("Expected one Workshop metadata version")
    if guide_text is not None:
        instructions = plain_guide(guide_text)
        updated, count = re.subn(
            r"<description>.*?</description>",
            lambda _: f"<description>{escape(instructions)}</description>",
            updated,
            flags=re.DOTALL,
        )
        if count != 1 or ET.fromstring(updated).findtext("description") != instructions:
            raise ValueError("Expected one Workshop metadata description")
        (content / "安装说明.txt").write_bytes((instructions + "\n").encode("utf-8"))
    (content / "metadata.xml").write_bytes(updated.encode("utf-8"))
    if preview is not None:
        shutil.copy2(preview, content / "preview.png")
    for source in (archive, archive.with_suffix(".zip.sha256")):
        shutil.copy2(source, content / source.name)
    if digest(content / archive.name) != checked["sha256"]:
        raise ValueError("Archive changed during preparation")
    prepare_update(content / archive.name, content)
    (output / "reviewed-notes.md").write_bytes(reviewed.encode("utf-8"))
    (output / "steam-change-notes.txt").write_bytes(formatted.encode("utf-8"))
    manifest = {
        "format": 1,
        "item_id": ITEM_ID,
        "title": TITLE,
        "tag": tag,
        "archive": archive.name,
        "files": file_hashes(content),
        "reviewed_notes_sha256": digest(output / "reviewed-notes.md"),
        "steam_notes_sha256": digest(output / "steam-change-notes.txt"),
        "before": before,
    }
    if updates_notes or preview is not None:
        descriptions = {}
        for language in LANGUAGES if updates_notes else ("english",):
            text = before[language]["description"]
            if updates_notes:
                text = description_with_notes(
                    tag, formatted, text, replace_notes_version, guide=guide_text
                )
            path = output / f"description-{language}.txt"
            path.write_bytes(text.encode("utf-8"))
            descriptions[language] = {"file": path.name, "sha256": digest(path), "text": text}
        (output / "silent-change-notes.txt").write_bytes(b"")
        manifest["presentation"] = {
            "prepend_notes": prepend_notes,
            "descriptions": descriptions,
            "preview_sha256": digest(upload_image) if upload_image is not None else None,
        }
        if replace_notes_version is not None:
            manifest["presentation"]["replace_notes_version"] = replace_notes_version
        if guide_text is not None:
            manifest["presentation"]["guide_sha256"] = digest(content / "安装说明.txt")
            guide_copy = output / "reviewed-guide.txt"
            guide_copy.write_bytes((guide_text + "\n").encode("utf-8"))
            manifest["presentation"]["reviewed_guide_sha256"] = digest(guide_copy)
        if preview_upload is not None:
            upload_copy = output / f"upload-preview{preview_upload.suffix.lower()}"
            shutil.copy2(preview_upload, upload_copy)
            manifest["presentation"]["preview_upload_file"] = upload_copy.name
    write_json(output / "preparation.json", manifest)
    return manifest


def load_prepared(output):
    manifest = read_json(output / "preparation.json")
    if (
        manifest.get("format") != 1
        or manifest.get("item_id") != ITEM_ID
        or manifest.get("title") != TITLE
    ):
        raise ValueError("Unexpected preparation manifest")
    if file_hashes(output / "content") != manifest["files"]:
        raise ValueError("Prepared content changed")
    for name, key in (
        ("reviewed-notes.md", "reviewed_notes_sha256"),
        ("steam-change-notes.txt", "steam_notes_sha256"),
    ):
        if digest(output / name) != manifest[key]:
            raise ValueError("Prepared notes changed; prepare and review again")
    if steam_notes((output / "reviewed-notes.md").read_text(encoding="utf-8")) != (
        output / "steam-change-notes.txt"
    ).read_text(encoding="utf-8"):
        raise ValueError("Steam notes differ from reviewed wording")
    presentation = manifest.get("presentation")
    if presentation:
        if (output / "silent-change-notes.txt").read_bytes() != b"":
            raise ValueError("Silent language update notes changed")
        replace_version = presentation.get("replace_notes_version")
        if presentation["prepend_notes"] and replace_version is not None:
            raise ValueError("Choose either prepend or replacement notes")
        updates_notes = presentation["prepend_notes"] or replace_version is not None
        guide_text = None
        if "guide_sha256" in presentation:
            guide_path = output / "content/安装说明.txt"
            guide_text = guide_path.read_text(encoding="utf-8").rstrip("\n")
            if (
                not updates_notes
                or digest(guide_path) != presentation["guide_sha256"]
                or ET.parse(output / "content/metadata.xml").findtext("description") != guide_text
            ):
                raise ValueError("Prepared Workshop guide differs from reviewed wording")
            if "reviewed_guide_sha256" in presentation:
                reviewed = output / "reviewed-guide.txt"
                markup = reviewed.read_text(encoding="utf-8").rstrip("\n")
                if (
                    digest(reviewed) != presentation["reviewed_guide_sha256"]
                    or plain_guide(markup) != guide_text
                ):
                    raise ValueError("Reviewed Workshop guide changed")
                guide_text = markup
        expected_languages = LANGUAGES if updates_notes else ("english",)
        if set(presentation["descriptions"]) != set(expected_languages):
            raise ValueError("Prepared description languages changed")
        for language, value in presentation["descriptions"].items():
            path = output / f"description-{language}.txt"
            expected = manifest["before"][language]["description"]
            if updates_notes:
                expected = description_with_notes(
                    manifest["tag"],
                    steam_notes((output / "reviewed-notes.md").read_text()),
                    expected,
                    replace_version,
                    guide=guide_text,
                )
            if (
                value["file"] != path.name
                or value["text"] != expected
                or digest(path) != value["sha256"]
            ):
                raise ValueError("Prepared description changed")
            if path.read_bytes() != expected.encode("utf-8"):
                raise ValueError("Prepared description differs from reviewed notes and original")
        if presentation["preview_sha256"]:
            preview_file = presentation.get("preview_upload_file", "content/preview.png")
            if preview_file not in ("content/preview.png",) + tuple(
                f"upload-preview{suffix}" for suffix in PREVIEW_SUFFIXES
            ):
                raise ValueError("Unexpected prepared preview path")
            upload_image = output / preview_file
            if (
                upload_image.is_symlink()
                or not upload_image.is_file()
                or digest(upload_image) != presentation["preview_sha256"]
            ):
                raise ValueError("Prepared preview changed")
    return manifest


def publish(steam, output):
    manifest = load_prepared(output)
    if (output / "upload-started.json").exists():
        raise ValueError("Upload already attempted; verify before deciding whether to retry")
    before = query_metadata(steam, output / f"preflight-{time.time_ns()}")
    if before != manifest["before"]:
        raise ValueError("Remote item changed since preparation; prepare again")
    # Exclusive creation prevents two publishers from submitting this preparation.
    with (output / "upload-started.json").open("x", encoding="utf-8") as marker:
        json.dump({"item_id": ITEM_ID, "tag": manifest["tag"]}, marker)
    presentation = manifest.get("presentation")
    if presentation:
        for index, language in enumerate(presentation["descriptions"]):
            result = steam.update_page(
                output / f"upload-{language}",
                output / "content" if index == 0 else None,
                output / ("steam-change-notes.txt" if index == 0 else "silent-change-notes.txt"),
                language,
                output / presentation["descriptions"][language]["file"],
                output / presentation.get("preview_upload_file", "content/preview.png")
                if index == 0 and presentation["preview_sha256"]
                else None,
                manifest["before"][language]["title"] or None,
            )
            write_json(output / f"upload-result-{language}.json", result)
            if result.get("result") != 1 or result.get("legal_agreement_required") is not False:
                raise ValueError("Steam did not confirm the language update")
    else:
        result = steam.update(
            output / "upload", output / "content", output / "steam-change-notes.txt"
        )
    write_json(output / "upload-result.json", result)
    if result.get("result") != 1 or result.get("legal_agreement_required") is not False:
        raise ValueError("Steam did not confirm publication or requires its legal agreement")
    return verify(steam, output)


def verify(steam, output):
    manifest = load_prepared(output)
    report = output / f"verify-{time.time_ns()}"
    after = query_metadata(steam, report)
    presentation = manifest.get("presentation", {})
    for language in LANGUAGES:
        for field in ("item_id", "owner", "title", "description", "visibility", "banned"):
            expected = manifest["before"][language][field]
            if field == "description" and language in presentation.get("descriptions", {}):
                expected = presentation["descriptions"][language]["text"]
            if after[language][field] != expected:
                raise ValueError(f"Workshop {language} {field} changed")
    if presentation.get("preview_sha256"):
        if preview_digest(after["english"]["preview_url"]) != presentation["preview_sha256"]:
            raise ValueError("Workshop preview differs from prepared image")
    downloaded = steam.download(report / "download")
    if file_hashes(downloaded) != manifest["files"]:
        raise ValueError("Downloaded Workshop files differ from the prepared release")
    result = {
        "item_id": ITEM_ID,
        "tag": manifest["tag"],
        "title": TITLE,
        "downloaded_files_match": True,
        "metadata_unchanged": not bool(presentation.get("descriptions")),
        "metadata_matches_expected": True,
        "preview_verified": bool(presentation.get("preview_sha256")),
        "archive_sha256": manifest["files"][manifest["archive"]],
        "upload_receipt_present": (output / "upload-result.json").is_file(),
    }
    write_json(report / "verification.json", result)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("prepare", "publish", "verify"))
    parser.add_argument("--helper", type=Path, required=True)
    parser.add_argument("--game", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--archive", type=Path)
    parser.add_argument("--notes", type=Path)
    parser.add_argument("--tag")
    description = parser.add_mutually_exclusive_group()
    description.add_argument("--prepend-notes", action="store_true")
    description.add_argument(
        "--replace-notes-version", help="Replace the leading notes for this exact version"
    )
    parser.add_argument(
        "--guide",
        type=Path,
        help="Reviewed guide for both pages, metadata and installation instructions",
    )
    parser.add_argument("--preview", type=Path)
    parser.add_argument("--preview-upload", type=Path)
    args = parser.parse_args()
    if args.command == "prepare" and not all((args.archive, args.notes, args.tag)):
        parser.error("prepare requires --archive, --notes and --tag")
    steam = Steam(args.helper, args.game)
    if args.command == "prepare":
        result = prepare(
            steam,
            args.archive,
            args.notes,
            args.output,
            args.tag,
            prepend_notes=args.prepend_notes,
            replace_notes_version=args.replace_notes_version,
            guide=args.guide,
            preview=args.preview,
            preview_upload=args.preview_upload,
        )
    else:
        result = {"publish": publish, "verify": verify}[args.command](steam, args.output)
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
