"""Workshop publication boundaries without Steam, credentials or public writes."""

from copy import deepcopy
import hashlib
import json
import shutil
import xml.etree.ElementTree as ET

import pytest
from zipfile import ZipFile
import extension_package

import workshop_release as workshop


class FakeSteam:
    def __init__(self, base):
        self.base = base
        self.calls = []
        self.fail_upload = False
        self.fail_language = None
        self.metadata = {
            language: {
                "item_id": workshop.ITEM_ID,
                "owner": "42",
                "title": workshop.TITLE if language == "english" else "",
                "description": "Existing description / 保留原介绍",
                "visibility": 0,
                "banned": False,
                "updated": 1,
            }
            for language in workshop.LANGUAGES
        }

    def query(self, prefix, language):
        self.calls.append("query")
        return deepcopy(self.metadata[language])

    def download(self, prefix):
        self.calls.append("download")
        return self.base

    def update(self, prefix, content, notes):
        self.calls.append("update")
        if self.fail_upload:
            raise TimeoutError("unknown submission outcome")
        self.uploaded_notes = notes.read_text(encoding="utf-8")
        shutil.rmtree(self.base)
        shutil.copytree(content, self.base)
        for value in self.metadata.values():
            value["updated"] += 1
        return {"item_id": workshop.ITEM_ID, "result": 1, "legal_agreement_required": False}

    def update_page(self, prefix, content, notes, language, description, preview, title=None):
        self.calls.append("update-page-" + language)
        if language == self.fail_language:
            raise TimeoutError("unknown language update outcome")
        if content is not None:
            self.update(prefix, content, notes)
        else:
            assert notes.read_bytes() == b""
        self.metadata[language]["description"] = description.read_bytes().decode("utf-8")
        if title is not None:
            self.metadata[language]["title"] = title
        if preview is not None:
            self.preview_bytes = preview.read_bytes()
            for value in self.metadata.values():
                value["preview_url"] = "https://steam.example/new-preview"
        self.metadata[language]["updated"] += 1
        return {"item_id": workshop.ITEM_ID, "result": 1, "legal_agreement_required": False}


@pytest.fixture
def release(tmp_path, monkeypatch):
    base = tmp_path / "downloaded"
    base.mkdir()
    (base / "metadata.xml").write_text(
        f"<metadata><id>{workshop.ITEM_ID}</id><name>Isaac LAN</name>"
        "<description>Existing description / 保留原介绍</description>"
        "<version>0.4.1</version></metadata>",
        encoding="utf-8",
    )
    for name in ("main.lua", "preview.png", "安装说明.txt", "old-version.zip"):
        (base / name).write_bytes(b"existing content")
    archive = tmp_path / "Isaac-LAN-v0.4.2-windows-x86.zip"
    dll = b"native release bytes validated by the package checker"
    with ZipFile(archive, "w") as zipped:
        prefix = archive.stem + "/"
        zipped.writestr(prefix + "isaac_lan_probe.dll", dll)
        zipped.writestr(
            prefix + "payload.json",
            json.dumps(
                {
                    "extension_version": "0.4.2",
                    "game_build": "1.9.7.19.J511",
                    "loader_abi": extension_package.LOADER_ABI,
                    "files": {"isaac_lan_probe.dll": hashlib.sha256(dll).hexdigest()},
                }
            ),
        )
    archive.with_suffix(".zip.sha256").write_text(
        f"{workshop.digest(archive)}  {archive.name}\n", encoding="ascii"
    )
    notes = tmp_path / "notes.md"
    notes.write_text("**BUG修复**\n\n- 修复崩溃。\n", encoding="utf-8")
    # PE and archive contracts have their own packaging tests; exercise the
    # publisher's trust boundary using the checker's already validated digest.
    expected = hashlib.sha256(archive.read_bytes()).hexdigest()
    monkeypatch.setattr(workshop, "check_archive", lambda *_: {"sha256": expected})
    return FakeSteam(base), archive, notes, tmp_path / "prepared"


def prepare(release):
    steam, archive, notes, output = release
    return workshop.prepare(steam, archive, notes, output, "v0.4.2")


def test_prepare_uses_fresh_content_and_never_publishes(release):
    steam, archive, notes, output = release
    before = workshop.file_hashes(steam.base)
    manifest = prepare(release)
    assert "update" not in steam.calls
    assert workshop.file_hashes(steam.base) == before
    assert set(manifest["files"]) == set(workshop.BASE_FILES) | {
        archive.name,
        archive.with_suffix(".zip.sha256").name,
        "isaac-lan-update/manifest.txt",
        "isaac-lan-update/isaac_lan_probe.dll",
    }
    assert manifest["files"][archive.name] == workshop.digest(archive)
    assert "<version>0.4.2</version>" in (output / "content/metadata.xml").read_text()
    assert manifest["before"]["schinese"]["title"] == ""
    assert (output / "reviewed-notes.md").read_bytes() == notes.read_bytes()
    assert (output / "steam-change-notes.txt").read_text() == "[b]BUG修复[/b]\n\n- 修复崩溃。\n"
    with pytest.raises(FileExistsError):
        prepare(release)


def test_package_failure_prevents_steam_access(release, monkeypatch):
    def reject(*args):
        raise ValueError("archive checksum differs")

    monkeypatch.setattr(workshop, "check_archive", reject)
    with pytest.raises(ValueError, match="checksum"):
        prepare(release)
    assert not release[0].calls


def test_metadata_changes_only_version_and_preserves_line_endings(release):
    steam, _, _, output = release
    path = steam.base / "metadata.xml"
    original = path.read_bytes().replace(b"><", b">\r\n<")
    path.write_bytes(original)
    prepare(release)
    assert (output / "content/metadata.xml").read_bytes() == original.replace(b"0.4.1", b"0.4.2")


@pytest.mark.parametrize(
    "field,value",
    [("item_id", "other"), ("title", "Other mod"), ("visibility", 2), ("banned", True)],
)
def test_wrong_item_or_visibility_cannot_be_prepared(release, field, value):
    release[0].metadata["english"][field] = value
    with pytest.raises(ValueError):
        prepare(release)
    assert "update" not in release[0].calls


@pytest.mark.parametrize(
    "path", ["reviewed-notes.md", "steam-change-notes.txt", "content/main.lua", "content/extra.txt"]
)
def test_changed_preparation_is_rejected_before_upload(release, path):
    prepare(release)
    steam, _, _, output = release
    (output / path).write_text("changed", encoding="utf-8")
    steam.calls.clear()
    with pytest.raises(ValueError, match="changed"):
        workshop.publish(steam, output)
    assert steam.calls == []
    assert not (output / "upload-started.json").exists()


def test_symlink_is_not_uploaded(release):
    prepare(release)
    steam, _, notes, output = release
    (output / "content/unapproved.txt").symlink_to(notes)
    with pytest.raises(ValueError, match="Symlinks"):
        workshop.publish(steam, output)
    assert "update" not in steam.calls


def test_changed_remote_item_prevents_upload(release):
    prepare(release)
    steam, _, _, output = release
    steam.metadata["english"]["updated"] += 1
    with pytest.raises(ValueError, match="Remote item changed"):
        workshop.publish(steam, output)
    assert "update" not in steam.calls
    assert not (output / "upload-started.json").exists()


def test_publish_downloads_and_verifies_without_changing_metadata(release):
    manifest = prepare(release)
    steam, _, _, output = release
    result = workshop.publish(steam, output)
    assert result["downloaded_files_match"] and result["metadata_unchanged"]
    assert result["upload_receipt_present"]
    assert steam.calls.count("update") == 1
    assert workshop.file_hashes(steam.base) == manifest["files"]
    assert steam.uploaded_notes == (output / "steam-change-notes.txt").read_text()
    with pytest.raises(ValueError, match="already attempted"):
        workshop.publish(steam, output)
    assert steam.calls.count("update") == 1


def test_unknown_upload_outcome_is_never_automatically_retried(release):
    prepare(release)
    steam, _, _, output = release
    steam.fail_upload = True
    with pytest.raises(TimeoutError):
        workshop.publish(steam, output)
    assert (output / "upload-started.json").exists()
    with pytest.raises(ValueError, match="already attempted"):
        workshop.publish(steam, output)
    assert steam.calls.count("update") == 1


@pytest.mark.parametrize(
    "problem", ["old-archive", "missing-file", "different-file", "description"]
)
def test_verification_does_not_hide_partial_or_changed_publication(release, problem):
    prepare(release)
    steam, _, _, output = release
    workshop.publish(steam, output)
    if problem == "old-archive":
        (steam.base / "old-version.zip").write_bytes(b"old")
    elif problem == "missing-file":
        (steam.base / "main.lua").unlink()
    elif problem == "different-file":
        (steam.base / "main.lua").write_bytes(b"wrong")
    else:
        steam.metadata["schinese"]["description"] = "unexpected edit"
    with pytest.raises(ValueError):
        workshop.verify(steam, output)
    assert steam.calls.count("update") == 1
    assert len(list(output.glob("verify-*/verification.json"))) == 1


def test_verify_existing_release_does_not_upload(release):
    prepare(release)
    steam, _, _, output = release
    shutil.rmtree(steam.base)
    shutil.copytree(output / "content", steam.base)
    result = workshop.verify(steam, output)
    assert result["downloaded_files_match"]
    assert not result["upload_receipt_present"]
    assert "update" not in steam.calls


def prepare_page(release, monkeypatch):
    steam, archive, notes, output = release
    preview = output.parent / "cover.png"
    preview.write_bytes(b"user-selected repository cover")
    monkeypatch.setattr(
        workshop, "preview_digest", lambda _: hashlib.sha256(steam.preview_bytes).hexdigest()
    )
    return workshop.prepare(
        steam, archive, notes, output, "v0.4.2", prepend_notes=True, preview=preview
    )


def test_page_prefix_preserves_both_original_descriptions(release, monkeypatch):
    steam, _, notes, output = release
    steam.metadata["english"]["description"] = "Existing\r\n\r\nOriginal / 中文\r\n"
    before = deepcopy(steam.metadata)
    manifest = prepare_page(release, monkeypatch)
    assert "update" not in steam.calls
    for language in workshop.LANGUAGES:
        expected = (
            "Isaac LAN v0.4.2\n\n[b]BUG修复[/b]\n\n- 修复崩溃。\n\n-----\n\n"
            + before[language]["description"]
        )
        assert (output / f"description-{language}.txt").read_bytes().decode() == expected
        assert manifest["presentation"]["descriptions"][language]["text"] == expected
    result = workshop.publish(steam, output)
    assert result["metadata_matches_expected"] and result["preview_verified"]
    assert result["downloaded_files_match"]
    assert steam.calls.count("update") == 1
    assert steam.calls.count("update-page-english") == 1
    assert steam.calls.count("update-page-schinese") == 1
    assert steam.uploaded_notes == workshop.steam_notes(notes.read_text())
    assert (output / "upload-result-english.json").exists()
    assert (output / "upload-result-schinese.json").exists()
    for language in workshop.LANGUAGES:
        for field in ("title", "owner", "visibility", "banned"):
            assert steam.metadata[language][field] == before[language][field]


def test_localized_description_update_retains_previously_visible_title(release, monkeypatch):
    steam, _, _, output = release
    steam.metadata["schinese"]["title"] = workshop.TITLE
    update = steam.update_page

    def recreate_localization(prefix, content, notes, language, description, preview, title=None):
        if language == "schinese":
            steam.metadata[language]["title"] = ""
        return update(prefix, content, notes, language, description, preview, title)

    steam.update_page = recreate_localization
    prepare_page(release, monkeypatch)
    result = workshop.publish(steam, output)
    assert result["metadata_matches_expected"] and result["downloaded_files_match"]
    assert steam.metadata["schinese"]["title"] == workshop.TITLE
    assert steam.calls.count("update") == 1
    assert steam.calls.count("update-page-schinese") == 1


def test_page_command_forwards_existing_title_without_content_upload(tmp_path, monkeypatch):
    steam = workshop.Steam(tmp_path / "helper.exe", tmp_path / "game")
    calls = []
    monkeypatch.setattr(steam, "call", lambda *args: calls.append(args))
    prefix, notes, description = (tmp_path / name for name in ("result", "notes", "description"))
    steam.update_page(prefix, None, notes, "schinese", description, None, workshop.TITLE)
    assert calls == [
        ("update-page", prefix, "-", notes, "schinese", description, "-", workshop.TITLE)
    ]


def test_replace_notes_updates_both_languages_and_preserves_base_description(release):
    steam, archive, notes, output = release
    originals = {
        "english": "Original installation instructions\r\nFeedback URL / 群号\r\n",
        "schinese": "原有安装说明\n反馈入口和群号\n",
    }
    for language, newline in zip(workshop.LANGUAGES, ("\n", "\r\n")):
        steam.metadata[language]["description"] = (
            newline.join(("Isaac LAN v0.4.1", "", "Old release notes", "", "-----", "", ""))
            + originals[language]
        )
    before = deepcopy(steam.metadata)
    manifest = workshop.prepare(
        steam, archive, notes, output, "v0.4.2", replace_notes_version="v0.4.1"
    )
    assert "update" not in steam.calls
    assert manifest["before"] == before
    assert manifest["presentation"]["replace_notes_version"] == "v0.4.1"
    for language in workshop.LANGUAGES:
        expected = (
            "Isaac LAN v0.4.2\n\n[b]BUG修复[/b]\n\n- 修复崩溃。\n\n-----\n\n" + originals[language]
        )
        assert (output / f"description-{language}.txt").read_bytes().decode() == expected
    result = workshop.publish(steam, output)
    assert result["metadata_matches_expected"] and result["downloaded_files_match"]
    assert not result["preview_verified"]
    assert steam.calls.count("update") == 1
    assert steam.calls.count("update-page-english") == 1
    assert steam.calls.count("update-page-schinese") == 1
    for language in workshop.LANGUAGES:
        assert "v0.4.1" not in steam.metadata[language]["description"]
        for field in ("title", "owner", "visibility", "banned"):
            assert steam.metadata[language][field] == before[language][field]


@pytest.mark.parametrize(
    "wording, instructions",
    [
        ("联机 & 安装\n选择 <game> 目录。", "联机 & 安装\n选择 <game> 目录。"),
        (
            "[h2]Windows 安装[/h2]\n[b]Install.cmd[/b]\n\n[h2]Proton[/h2]\n"
            "[olist]\n[*]运行命令\n[code]echo [b]\n[*]literal[/code]\n[*]启动游戏\n[/olist]\n\n"
            "[list]\n[*][url=https://example.org/issues]反馈[/url]\n[/list]",
            "Windows 安装\nInstall.cmd\n\nProton\n1. 运行命令\necho [b]\n[*]literal\n"
            "2. 启动游戏\n\n- 反馈 (https://example.org/issues)",
        ),
    ],
)
def test_reviewed_guide_reaches_pages_mod_and_downloaded_instructions(
    release, wording, instructions
):
    steam, archive, notes, output = release
    for value in steam.metadata.values():
        value["description"] = "Isaac LAN v0.4.1\n\nNotes\n\n-----\n\nOld guide"
    guide = notes.with_name("guide.txt")
    guide.write_text(wording + "\n", encoding="utf-8")
    workshop.prepare(
        steam, archive, notes, output, "v0.4.2", replace_notes_version="v0.4.1", guide=guide
    )
    assert workshop.publish(steam, output)["downloaded_files_match"]
    for value in steam.metadata.values():
        assert value["description"].split("\n\n-----\n\n") == [
            "Isaac LAN v0.4.2\n\n[b]BUG修复[/b]\n\n- 修复崩溃。",
            wording,
        ]
    assert ET.parse(steam.base / "metadata.xml").findtext("description") == instructions
    assert (steam.base / "安装说明.txt").read_text(encoding="utf-8") == instructions + "\n"


def test_format_only_edit_after_guide_review_stops_publication(release):
    steam, archive, notes, output = release
    guide = notes.with_name("guide.txt")
    guide.write_text("[h2]Windows[/h2]", encoding="utf-8")
    workshop.prepare(steam, archive, notes, output, "v0.4.2", prepend_notes=True, guide=guide)
    (output / "reviewed-guide.txt").write_text("[b]Windows[/b]\n", encoding="utf-8")
    steam.calls.clear()
    with pytest.raises(ValueError, match="Reviewed Workshop guide changed"):
        workshop.publish(steam, output)
    assert steam.calls == []


def test_reviewed_guide_cannot_update_download_without_pages(release):
    steam, archive, notes, output = release
    with pytest.raises(ValueError, match="both descriptions"):
        workshop.prepare(steam, archive, notes, output, "v0.4.2", guide=notes)
    assert not steam.calls


@pytest.mark.parametrize(
    "description",
    [
        "Isaac LAN v0.4.0\n\nOther version\n\n-----\n\nOriginal",
        "Isaac LAN v0.4.1\n\nNo separator or base description",
        "Isaac LAN v0.4.1\n\nNotes\n\n-----\n\n   ",
        "Original\n\nIsaac LAN v0.4.1\n\nNotes\n\n-----\n\nMore text",
    ],
)
def test_replace_notes_requires_matching_leading_section_in_both_languages(release, description):
    steam, archive, notes, output = release
    steam.metadata["english"]["description"] = "Isaac LAN v0.4.1\n\nNotes\n\n-----\n\nOriginal"
    steam.metadata["schinese"]["description"] = description
    with pytest.raises(ValueError, match="Expected leading Workshop notes"):
        workshop.prepare(steam, archive, notes, output, "v0.4.2", replace_notes_version="v0.4.1")
    assert "update" not in steam.calls
    assert not (output / "preparation.json").exists()


def test_changed_replacement_version_prevents_publication(release):
    steam, archive, notes, output = release
    for value in steam.metadata.values():
        value["description"] = "Isaac LAN v0.4.1\n\nNotes\n\n-----\n\nOriginal"
    workshop.prepare(steam, archive, notes, output, "v0.4.2", replace_notes_version="v0.4.1")
    path = output / "preparation.json"
    manifest = workshop.read_json(path)
    manifest["presentation"]["replace_notes_version"] = "v0.4.0"
    workshop.write_json(path, manifest)
    steam.calls.clear()
    with pytest.raises(ValueError, match="Expected leading Workshop notes"):
        workshop.publish(steam, output)
    assert not steam.calls


def test_prepend_and_replace_cannot_be_combined(release):
    steam, archive, notes, output = release
    with pytest.raises(ValueError, match="either prepend or replacement"):
        workshop.prepare(
            steam,
            archive,
            notes,
            output,
            "v0.4.2",
            prepend_notes=True,
            replace_notes_version="v0.4.1",
        )
    assert not steam.calls


@pytest.mark.parametrize(
    "name",
    [
        "description-english.txt",
        "description-schinese.txt",
        "silent-change-notes.txt",
        "content/preview.png",
    ],
)
def test_changed_page_files_prevent_any_public_write(release, monkeypatch, name):
    prepare_page(release, monkeypatch)
    steam, _, _, output = release
    (output / name).write_text("unapproved edit")
    steam.calls.clear()
    with pytest.raises(ValueError, match="changed"):
        workshop.publish(steam, output)
    assert steam.calls == []


def test_partial_language_update_is_neither_success_nor_retried(release, monkeypatch):
    prepare_page(release, monkeypatch)
    steam, _, _, output = release
    steam.fail_language = "schinese"
    with pytest.raises(TimeoutError):
        workshop.publish(steam, output)
    assert (output / "upload-result-english.json").exists()
    assert not (output / "upload-result.json").exists()
    with pytest.raises(ValueError, match="already attempted"):
        workshop.publish(steam, output)
    with pytest.raises(ValueError, match="schinese description"):
        workshop.verify(steam, output)
    assert steam.calls.count("update") == 1


def test_wrong_remote_preview_is_rejected(release, monkeypatch):
    prepare_page(release, monkeypatch)
    steam, _, _, output = release
    monkeypatch.setattr(workshop, "preview_digest", lambda _: "wrong")
    with pytest.raises(ValueError, match="preview differs"):
        workshop.publish(steam, output)
    assert not list(output.glob("verify-*/verification.json"))


def test_large_cover_is_rejected_before_steam_access(release):
    steam, archive, notes, output = release
    preview = output.parent / "cover.png"
    preview.write_bytes(b"x" * workshop.PREVIEW_LIMIT)
    with pytest.raises(ValueError, match="smaller than 1 MB"):
        workshop.prepare(steam, archive, notes, output, "v0.4.2", preview=preview)
    assert steam.calls == []
    assert not output.exists()


def test_upload_copy_keeps_original_cover_in_downloaded_content(release, monkeypatch):
    steam, archive, notes, output = release
    preview = output.parent / "cover.png"
    preview.write_bytes(b"x" * workshop.PREVIEW_LIMIT)
    upload = output.parent / "cover.jpg"
    upload.write_bytes(b"compressed upload copy")
    monkeypatch.setattr(
        workshop, "preview_digest", lambda _: hashlib.sha256(steam.preview_bytes).hexdigest()
    )
    workshop.prepare(
        steam, archive, notes, output, "v0.4.2", preview=preview, preview_upload=upload
    )
    result = workshop.publish(steam, output)
    assert result["preview_verified"] and result["downloaded_files_match"]
    assert steam.preview_bytes == upload.read_bytes()
    assert (steam.base / "preview.png").read_bytes() == preview.read_bytes()
    (output / "upload-preview.jpg").write_bytes(b"unapproved replacement")
    steam.calls.clear()
    with pytest.raises(ValueError, match="Prepared preview changed"):
        workshop.verify(steam, output)
    assert not steam.calls


def test_description_limit_counts_utf8_bytes(release):
    steam, archive, notes, output = release
    steam.metadata["english"]["description"] = "字" * 2700
    with pytest.raises(ValueError, match="UTF-8 limit"):
        workshop.prepare(steam, archive, notes, output, "v0.4.2", prepend_notes=True)
    assert "update" not in steam.calls
