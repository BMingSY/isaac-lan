"""Exercise Windows PowerShell in disposable folders, without starting Isaac.

Runs with the standard library on Windows or WSL; other platforms skip it.
The checker executable is a test double: native PE validation has its own tests.
"""

import csv
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
POWERSHELL = shutil.which("powershell.exe")
OWNED = ("winmm.dll", "isaac_lan_probe.dll")


def windows_path(path):
    if os.name == "nt":
        return str(path.resolve())
    return subprocess.check_output(["wslpath", "-w", str(path.resolve())], text=True).strip()


def powershell(script, *args):
    return subprocess.run(
        [
            POWERSHELL,
            "-NoProfile",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            windows_path(script),
            *args,
        ],
        capture_output=True,
        input="\n",
        text=True,
        errors="replace",
        timeout=30,
    )


@unittest.skipUnless(
    POWERSHELL and (os.name == "nt" or shutil.which("wslpath")), "Windows PowerShell required"
)
class WindowsInstallerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp_parent = None
        if os.name != "nt":
            # Use the Windows filesystem for lock/replace behavior even under WSL.
            parent = subprocess.check_output(
                [
                    POWERSHELL,
                    "-NoProfile",
                    "-Command",
                    '[IO.Path]::Combine([Environment]::GetFolderPath("LocalApplicationData"), "Temp")',
                ],
                text=True,
                timeout=30,
            ).strip()
            cls.temp_parent = subprocess.check_output(
                ["wslpath", "-u", parent],
                text=True,
                timeout=30,
            ).strip()
        cls.shared = tempfile.TemporaryDirectory(prefix="isaac-lan-checker-")
        cls.addClassCleanup(cls.shared.cleanup)
        root = Path(cls.shared.name)
        script = root / "compile.ps1"
        cls.checker = root / "checker.exe"
        script.write_text(
            """param([string]$Output)
$ErrorActionPreference = 'Stop'
Add-Type -OutputAssembly $Output -OutputType ConsoleApplication -TypeDefinition @'
using System;
using System.IO;
public class Checker {
    public static int Main(string[] args) {
        string content = File.ReadAllText(args[0]);
        Console.WriteLine(content);
        if (content == "repentance_plus" || content == "repentance")
            return content == new DirectoryInfo(AppDomain.CurrentDomain.BaseDirectory).Name ? 0 : 1;
        return content == "compatible" ? 0 : content == "unsupported" ? 1 : 7;
    }
}
'@
""",
            encoding="utf-8",
        )
        result = powershell(script, windows_path(cls.checker))
        if result.returncode or not cls.checker.is_file():
            raise RuntimeError(result.stdout + result.stderr)

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="isaac-lan-installer-", dir=self.temp_parent)
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.package = self.root / "package [test]"
        self.game = self.root / "game [test]"
        self.package.mkdir()
        self.game.mkdir()
        (self.game / "isaac-ng.exe").write_text("compatible")
        (self.game / "save.dat").write_bytes(b"preserve saves")
        shutil.copy2(ROOT / "package/install.ps1", self.package)
        shutil.copy2(self.checker, self.package / "isaac_lan_check.exe")
        for name in OWNED:
            (self.package / name).write_bytes(name.encode())
        subprocess.run(
            [
                sys.executable,
                str(ROOT / "tools/generate_game_profile.py"),
                "--backend",
                "repentance_plus",
                "--output",
                str(self.package),
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        self.write_payload()

    def write_payload(self):
        payload = {
            "format": 1,
            "extension_version": "0.8.0",
            "loader_abi": 1,
            "game_build": json.loads((self.package / "game-profile.json").read_text())[
                "game_build"
            ],
            "backend": "repentance_plus",
            "linux_files": {
                "game-profile.json": hashlib.sha256(
                    (self.package / "game-profile.json").read_bytes()
                ).hexdigest(),
            },
            "files": {
                name: hashlib.sha256((self.package / name).read_bytes()).hexdigest()
                for name in (*OWNED, "isaac_lan_check.exe")
            },
        }
        (self.package / "payload.json").write_text(json.dumps(payload))

    def installed_files(self):
        paths = [self.game / name for name in OWNED] + [
            self.game / "isaac-lan/installation.json",
            self.game / ".isaac-lan-install",
        ]
        return {path.name: path.read_bytes() if path.exists() else None for path in paths}

    def run_installer(self, mode="Install", code=None, inject="", game=None, interactive=False):
        wrapper = self.root / "run.ps1"
        wrapper.write_text(
            "param([string]$Installer, [string]$GameDirectory, [string]$Mode)\n"
            "$ErrorActionPreference = 'Stop'\n$global:LASTEXITCODE = 0\n"
            + inject
            + "\n& $Installer -Mode $Mode"
            + ("" if interactive else " -GameDirectory $GameDirectory")
            + "\nexit $LASTEXITCODE\n",
            encoding="utf-8",
        )
        result = powershell(
            wrapper,
            windows_path(self.package / "install.ps1"),
            windows_path(game or self.game),
            mode,
        )
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 1 if code else 0, output)
        if code:
            codes = (code,) if isinstance(code, str) else code
            self.assertTrue(any(f"Isaac LAN [{value}]" in output for value in codes), output)
            self.assertIn("Next step:", output)
            self.assertNotIn("CategoryInfo", output)
        self.assertEqual((self.game / "save.dat").read_bytes(), b"preserve saves")
        return output

    def test_bundle_dispatch_and_legacy_upgrade(self):
        self.run_installer()
        root = self.package
        parent = root / "backends"
        plus = parent / "repentance_plus"
        plus.mkdir(parents=True)
        for name in (
            "isaac_lan_probe.dll",
            "isaac_lan_check.exe",
            "game-profile.json",
            "payload.json",
        ):
            (root / name).rename(plus / name)
        vanilla = parent / "repentance"
        shutil.copytree(plus, vanilla)
        profile = json.loads((vanilla / "game-profile.json").read_text())
        profile.update(
            json.loads((ROOT / "src/engine/versions/repentance/profile.json").read_text())
        )
        (vanilla / "game-profile.json").write_text(json.dumps(profile))
        manifest = json.loads((vanilla / "payload.json").read_text())
        manifest.update(backend=profile["backend"], game_build=profile["game_build"])
        manifest["linux_files"]["game-profile.json"] = hashlib.sha256(
            (vanilla / "game-profile.json").read_bytes()
        ).hexdigest()
        probe = "isaac_lan_probe.dll"
        (vanilla / probe).write_bytes(b"repentance probe")
        manifest["files"][probe] = hashlib.sha256((vanilla / probe).read_bytes()).hexdigest()
        (vanilla / "payload.json").write_text(json.dumps(manifest))
        (root / "payload.json").write_text(
            json.dumps({"format": 3, "backends": ["repentance_plus", "repentance"]})
        )
        executable = self.game / "isaac-ng.exe"
        executable.write_text("repentance")
        # Both identically named DLLs and the old root DLL must roll back together.
        legacy = self.installed_files()
        self.run_installer(
            code="IO_ERROR",
            inject=r"""
function Move-Item {
    param($LiteralPath, $Destination, [switch]$Force)
    if ((Split-Path -Leaf $Destination) -eq 'installation.json') { throw 'injected record failure' }
    Microsoft.PowerShell.Management\Move-Item @PSBoundParameters
}
""",
        )
        self.assertEqual(self.installed_files(), legacy)
        self.assertFalse((self.game / "isaac-lan/backends").exists())
        self.run_installer()
        record = json.loads((self.game / "isaac-lan/installation.json").read_text())
        self.assertEqual(record["format"], 2)
        self.assertFalse((self.game / probe).exists())
        for backend in ("repentance", "repentance_plus"):
            executable.write_text(backend)
            self.assertEqual(
                json.loads(self.run_installer("Status"))["gameBuild"], record["backends"][backend]
            )
            target = self.game / "isaac-lan/backends" / backend / probe
            self.assertEqual(target.read_bytes(), (parent / backend / probe).read_bytes())
        self.assertEqual((self.game / "winmm.dll").read_bytes(), (root / "winmm.dll").read_bytes())
        before = self.installed_files()
        executable.write_text("compatible")
        self.run_installer(code="PACKAGE_INVALID")
        executable.write_text("unsupported")
        self.run_installer(code="GAME_INCOMPATIBLE")
        self.assertEqual(self.installed_files(), before)
        self.run_installer("Uninstall")
        self.assertFalse(any(self.installed_files().values()))
        self.assertFalse((self.game / "isaac-lan/backends").exists())

    def test_install_repair_upgrade_status_uninstall(self):
        self.run_installer()
        self.run_installer()
        (self.game / "winmm.dll").unlink()
        (self.package / "isaac_lan_probe.dll").write_bytes(b"new version")
        self.write_payload()
        self.run_installer()
        for name in OWNED:
            self.assertEqual((self.game / name).read_bytes(), (self.package / name).read_bytes())
        status = json.loads(self.run_installer("Status"))
        self.assertTrue(status["installed"])
        self.assertTrue(status["gameCompatible"])
        (self.game / "isaac-lan/session.keep").write_bytes(b"session")
        (self.game / "winmm.dll").unlink()
        # Removing the payload must not prevent uninstalling an owned installation.
        (self.package / "payload.json").unlink()
        self.run_installer("Uninstall")
        self.run_installer("Uninstall")
        self.assertTrue(all(value is None for value in self.installed_files().values()))
        self.assertEqual((self.game / "isaac-lan/session.keep").read_bytes(), b"session")
        self.assertFalse(list(self.game.glob(".isaac-lan-transaction-*")))

    def test_hash_verification_without_get_file_hash(self):
        # Reproduce the missing Get-FileHash function observed in Windows CI
        # while keeping the other core cmdlets available.
        inject = r"""
ConvertFrom-Json '{}' | Out-Null
Remove-Item Function:\Get-FileHash -ErrorAction SilentlyContinue
$PSModuleAutoLoadingPreference = 'None'
if (Get-Command Get-FileHash -ErrorAction SilentlyContinue) { throw 'Get-FileHash still available' }
"""
        self.run_installer(inject=inject)
        self.run_installer(inject=inject)
        before = self.installed_files()
        (self.package / "winmm.dll").write_bytes(b"tampered package file")
        output = self.run_installer(code="PACKAGE_INVALID", inject=inject)
        self.assertIn("Package file failed verification: winmm.dll", output)
        self.assertEqual(self.installed_files(), before)
        self.run_installer("Uninstall", inject=inject)
        self.assertTrue(all(value is None for value in self.installed_files().values()))

    @unittest.skipIf(os.name == "nt", "WSL supplies the UNC fixture")
    def test_unc_game_path(self):
        with tempfile.TemporaryDirectory(prefix="isaac-lan-unc-", dir="/tmp") as temporary:
            game = Path(temporary) / "game [test]"
            shutil.copytree(self.game, game)
            self.run_installer(game=game)
            for name in OWNED:
                self.assertEqual((game / name).read_bytes(), (self.package / name).read_bytes())
            self.run_installer("Uninstall", game=game)
            self.assertFalse((game / ".isaac-lan-install").exists())
            self.assertEqual((game / "save.dat").read_bytes(), b"preserve saves")

    def test_path_package_and_checker_errors(self):
        self.run_installer(code="GAME_PATH", game=self.game / "missing")
        original = (self.package / "payload.json").read_bytes()
        for content in (
            "{",
            "null",
            "[]",
            "[" + original.decode() + "]",
            '{"format":1}',
            '{"format":1,"files":[]}',
        ):
            with self.subTest(content=content):
                (self.package / "payload.json").write_text(content)
                self.run_installer(code="PACKAGE_INVALID")
        (self.package / "payload.json").write_bytes(original)
        for name in ("payload.json", *OWNED, "isaac_lan_check.exe"):
            with self.subTest(missing=name):
                path = self.package / name
                data = path.read_bytes()
                path.unlink()
                try:
                    self.assertIn(name, self.run_installer(code="PACKAGE_INVALID"))
                finally:
                    path.write_bytes(data)
        (self.game / "isaac-ng.exe").write_text("unsupported")
        self.run_installer(code="GAME_INCOMPATIBLE")
        self.assertFalse(json.loads(self.run_installer("Status"))["gameCompatible"])
        (self.game / "isaac-ng.exe").write_text("checker crashed")
        self.run_installer(code="CHECKER_FAILED")
        self.assertTrue(all(value is None for value in self.installed_files().values()))

    def test_invalid_records_and_conflicting_files_are_preserved(self):
        (self.game / "winmm.dll").write_bytes(b"foreign proxy")
        self.run_installer(code="FILE_CONFLICT")
        self.assertEqual((self.game / "winmm.dll").read_bytes(), b"foreign proxy")
        (self.game / "winmm.dll").unlink()
        (self.game / "isaac-lan").write_bytes(b"not a directory")
        self.run_installer(code="INSTALLATION_INVALID")
        (self.game / "isaac-lan").unlink()
        self.run_installer()
        marker = self.game / ".isaac-lan-install"
        marker.write_bytes(b"damaged")
        self.assertIn("Previous files backed up", self.run_installer())
        self.assertEqual(marker.read_text().strip(), "IsaacLAN/1")
        self.assertTrue(
            any(
                p.read_bytes() == b"damaged"
                for p in self.game.glob(".isaac-lan-transaction-*/old-.isaac-lan-install")
            )
        )
        record = self.game / "isaac-lan/installation.json"
        for content in ("{", "null", "[]", '{"format":1}', '{"format":1,"files":[]}'):
            with self.subTest(content=content):
                record.write_text(content)
                output = self.run_installer()
                self.assertIn("Previous files backed up", output)
                self.assertEqual(json.loads(record.read_text())["format"], 1)
                self.assertTrue(
                    any(
                        p.read_text() == content
                        for p in self.game.glob(".isaac-lan-transaction-*/old-installation.json")
                    )
                )
        (self.game / "winmm.dll").write_bytes(b"changed file")
        (self.game / "isaac-ng.exe").unlink()
        self.assertIn("Preserved existing files: winmm.dll", self.run_installer("Uninstall"))
        self.assertEqual((self.game / "winmm.dll").read_bytes(), b"changed file")
        self.assertFalse((self.game / "isaac_lan_probe.dll").exists())
        self.assertFalse(record.exists())

    def test_manual_files_and_partial_installation(self):
        (self.package / "game-profile.json").unlink()
        for name in OWNED:
            shutil.copy2(self.package / name, self.game / name)
        self.run_installer(game=self.game / "isaac-ng.exe")
        (self.game / ".isaac-lan-install").unlink()
        self.run_installer()
        self.assertTrue((self.game / ".isaac-lan-install").exists())
        (self.game / "isaac-lan/installation.json").unlink()
        (self.package / "isaac_lan_check.exe").unlink()
        self.run_installer("Uninstall")
        self.assertFalse(any(self.installed_files().values()))

    def test_uninstall_manual_binaries_after_game_removal(self):
        for name in OWNED:
            shutil.copy2(self.package / name, self.game / name)
        (self.game / "isaac-ng.exe").unlink()
        (self.package / "isaac_lan_check.exe").unlink()
        self.run_installer("Uninstall")
        self.assertTrue(all(value is None for value in self.installed_files().values()))
        (self.package / "payload.json").write_text("damaged")
        self.assertIn("not installed", self.run_installer("Uninstall"))

    def test_incomplete_bundle_uninstall_without_installation_record(self):
        backend = "repentance_plus"
        name = f"isaac-lan/backends/{backend}/isaac_lan_probe.dll"
        target = self.game / name
        target.parent.mkdir(parents=True)
        target.write_bytes(b"installed extension")
        (self.game / "winmm.dll").write_bytes(b"another extension")
        index = {
            "format": 3,
            "backends": [backend, "repentance"],
            "files": {
                name: hashlib.sha256(target.read_bytes()).hexdigest(),
                "winmm.dll": hashlib.sha256(b"our loader").hexdigest(),
                "save.dat": hashlib.sha256((self.game / "save.dat").read_bytes()).hexdigest(),
            },
        }
        for file in (*OWNED, "isaac_lan_check.exe"):
            (self.package / file).unlink()
        (self.package / "payload.json").write_text(json.dumps(index))
        output = self.run_installer("Uninstall")
        self.assertIn("Preserved existing files: winmm.dll", output)
        self.assertFalse(target.exists())
        self.assertEqual((self.game / "winmm.dll").read_bytes(), b"another extension")
        # Old bundles lack root hashes. One surviving backend manifest is enough.
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(b"installed extension")
        del index["files"]
        (self.package / "payload.json").write_text(json.dumps(index))
        self.assertIn("Preserved existing files:", self.run_installer("Uninstall"))
        self.assertTrue(target.is_file())
        manifest = self.package / "backends" / backend / "payload.json"
        manifest.parent.mkdir(parents=True)
        manifest.write_text(
            json.dumps(
                {
                    "format": 1,
                    "backend": backend,
                    "files": {
                        "isaac_lan_probe.dll": hashlib.sha256(target.read_bytes()).hexdigest(),
                        "winmm.dll": hashlib.sha256(b"our loader").hexdigest(),
                    },
                }
            )
        )
        self.run_installer("Uninstall")
        self.assertFalse(target.exists())
        self.assertEqual((self.game / "winmm.dll").read_bytes(), b"another extension")

    def test_install_and_uninstall_pickers_select_the_steam_executable(self):
        steam = self.root / "Steam"
        library = self.root / "library [two]"
        game = library / "steamapps" / "common" / "The Binding of Isaac Rebirth"
        game.mkdir(parents=True)
        (game / "isaac-ng.exe").write_text("compatible")
        self.run_installer(game=game)
        (game / "isaac-ng.exe").unlink()
        (steam / "steamapps").mkdir(parents=True)
        (steam / "steamapps/libraryfolders.vdf").write_text(
            '"libraryfolders"\n{\n "1"\n {\n "path" '
            + json.dumps(windows_path(library))
            + "\n }\n}\n"
        )
        mock = r"""
$global:expectedGame = $GameDirectory
$global:expectedMode = $Mode
$global:fixtureRoot = $PSScriptRoot
function Get-ItemPropertyValue {
    param($LiteralPath, $Name, $ErrorAction)
    if ($Name -eq 'SteamPath') { return (Join-Path $global:fixtureRoot 'Steam') }
    if ($Name -eq 'InstallLocation') { return (Join-Path $global:fixtureRoot 'game [test]') }
}
function New-Object {
    param($TypeName)
    if ($TypeName -ne 'System.Windows.Forms.OpenFileDialog') { throw "Unexpected dialog: $TypeName" }
    $dialog = [pscustomobject]@{ Title=''; Filter=''; FileName=''; InitialDirectory=''; CheckFileExists=$true }
    $dialog | Add-Member ScriptMethod ShowDialog {
        if ($this.InitialDirectory -ne $global:expectedGame -or $this.FileName -ne 'isaac-ng.exe' -or
            $this.Filter.Split('|')[-1] -ne 'isaac-ng.exe' -or $this.CheckFileExists -ne ($global:expectedMode -eq 'Install')) {
            throw "Unexpected suggestion: $($this.InitialDirectory) / $($this.FileName)"
        }
        $this.FileName = Join-Path $this.InitialDirectory $this.FileName
        return $global:result
    }
    $dialog | Add-Member ScriptMethod Dispose {}
    return $dialog
}
"""
        confirm = mock + "\n$global:result = 1"
        cancel = mock + "\n$global:result = 2"
        self.run_installer("Install", game=self.game, interactive=True, inject=confirm)
        self.assertTrue((self.game / "winmm.dll").is_file())
        self.run_installer("Uninstall", game=self.game, interactive=True, inject=confirm)
        self.assertFalse((self.game / "winmm.dll").exists())
        self.assertTrue((self.game / "isaac-ng.exe").is_file())
        # The other Steam library still has a recorded installation, without the executable.
        self.run_installer("Uninstall", game=game, interactive=True, inject=cancel)
        self.assertTrue((game / ".isaac-lan-install").is_file())
        self.run_installer("Uninstall", game=game, interactive=True, inject=confirm)
        self.assertFalse((game / ".isaac-lan-install").exists())
        self.assertFalse((game / "winmm.dll").exists())
        (self.game / "isaac-ng.exe").unlink()
        self.run_installer("Uninstall", game=self.game, interactive=True, inject=cancel)

    def test_picker_ignores_uninstall_key_without_install_location(self):
        mock = r'''
$global:expectedGame = $GameDirectory
$global:expectedMode = $Mode
function Get-ItemPropertyValue {
    param($LiteralPath, $Name, $ErrorAction)
    if ($LiteralPath -eq 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Steam App 250900' -and
        $Name -eq 'InstallLocation') {
        throw "The property '$Name' cannot be found on this object."
    }
    if ($Name -eq 'InstallLocation') { return $global:expectedGame }
    return $null
}
function New-Object {
    param($TypeName)
    if ($TypeName -ne 'System.Windows.Forms.OpenFileDialog') { throw "Unexpected dialog: $TypeName" }
    $dialog = [pscustomobject]@{ Title=''; Filter=''; FileName=''; InitialDirectory=''; CheckFileExists=$true }
    $dialog | Add-Member ScriptMethod ShowDialog {
        if ($this.InitialDirectory -ne $global:expectedGame -or $this.FileName -ne 'isaac-ng.exe' -or
            $this.Filter.Split('|')[-1] -ne 'isaac-ng.exe' -or $this.CheckFileExists -ne ($global:expectedMode -eq 'Install')) {
            throw "Unexpected suggestion: $($this.InitialDirectory) / $($this.FileName)"
        }
        $this.FileName = Join-Path $this.InitialDirectory $this.FileName
        return 1
    }
    $dialog | Add-Member ScriptMethod Dispose {}
    return $dialog
}
'''
        self.run_installer("Install", game=self.game, interactive=True, inject=mock)
        self.assertTrue((self.game / "winmm.dll").is_file())

    def test_running_game_and_locked_file(self):
        self.run_installer(
            code="GAME_RUNNING",
            inject="""
function Get-Process { [pscustomobject]@{Path = (Join-Path $GameDirectory 'isaac-ng.exe')} }
""",
        )
        self.run_installer()
        self.assertIn(
            "already installed",
            self.run_installer(
                inject="""
function Get-Process { [pscustomobject]@{Path = (Join-Path $GameDirectory 'isaac-ng.exe')} }
"""
            ),
        )
        (self.game / "isaac_lan_probe.dll").unlink()
        before = self.installed_files()
        output = self.run_installer(
            code=("FILE_IN_USE", "PERMISSION_DENIED", "FILE_EXISTS"),
            inject="""
$lock = [IO.File]::Open((Join-Path $GameDirectory 'winmm.dll'), 'Open', 'Read', 'Read')
""",
        )
        # A failed replacement of an unchanged file does not require a restore.
        self.assertIn("Close", output)
        self.assertEqual(self.installed_files(), before)
        self.assertFalse(list(self.game.glob(".isaac-lan-transaction-*")))

    def test_failed_uninstall_restores_files(self):
        self.run_installer()
        before = self.installed_files()
        self.run_installer(
            "Uninstall",
            code="PERMISSION_DENIED",
            inject=r"""
function Remove-Item {
    param($LiteralPath, [switch]$Recurse, [switch]$Force)
    if ((Split-Path -Leaf $LiteralPath) -eq 'installation.json') {
        throw [UnauthorizedAccessException]::new('injected delete failure')
    }
    Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters
}
""",
        )
        self.assertEqual(self.installed_files(), before)
        self.assertFalse(list(self.game.glob(".isaac-lan-transaction-*")))

    def test_io_errors_roll_back_all_files(self):
        self.run_installer()
        before = self.installed_files()
        (self.package / "winmm.dll").write_bytes(b"new version")
        self.write_payload()
        for native_code, code in (
            (5, "PERMISSION_DENIED"),
            (32, "FILE_IN_USE"),
            (80, "FILE_EXISTS"),
            (112, "DISK_FULL"),
            (183, "FILE_EXISTS"),
        ):
            with self.subTest(code=code):
                self.run_installer(
                    code=code,
                    inject=r"""
function Move-Item {
    param($LiteralPath, $Destination, [switch]$Force)
    if ((Split-Path -Leaf $Destination) -eq 'installation.json') {
        throw [ComponentModel.Win32Exception]::new(NATIVE_CODE, 'injected write failure')
    }
    Microsoft.PowerShell.Management\Move-Item @PSBoundParameters
}
""".replace("NATIVE_CODE", str(native_code)),
                )
                self.assertEqual(self.installed_files(), before)
                self.assertFalse(list(self.game.glob(".isaac-lan-transaction-*")))

    def test_fresh_install_failure_removes_new_files(self):
        self.run_installer(
            code="IO_ERROR",
            inject=r"""
function Move-Item {
    param($LiteralPath, $Destination, [switch]$Force)
    if ((Split-Path -Leaf $Destination) -eq 'installation.json') { throw 'injected write failure' }
    Microsoft.PowerShell.Management\Move-Item @PSBoundParameters
}
""",
        )
        self.assertTrue(all(value is None for value in self.installed_files().values()))
        self.assertFalse(list(self.game.glob(".isaac-lan-transaction-*")))

    def test_failed_rollback_preserves_backups_and_continues_restoring(self):
        self.run_installer()
        before = self.installed_files()
        for name in OWNED:
            (self.package / name).write_bytes(b"new version")
        self.write_payload()
        output = self.run_installer(
            code="ROLLBACK_FAILED",
            inject=r"""
function Move-Item {
    param($LiteralPath, $Destination, [switch]$Force)
    if ((Split-Path -Leaf $Destination) -eq 'installation.json') { throw 'injected write failure' }
    Microsoft.PowerShell.Management\Move-Item @PSBoundParameters
}
function Copy-Item {
    param($LiteralPath, $Destination, [switch]$Force)
    if ((Split-Path -Leaf $LiteralPath) -eq 'old-isaac_lan_probe.dll') { throw 'injected restore failure' }
    Microsoft.PowerShell.Management\Copy-Item @PSBoundParameters
}
""",
        )
        self.assertIn("injected write failure", output)
        self.assertIn("injected restore failure", output)
        self.assertIn("Do not start the game", output)
        self.assertEqual((self.game / "winmm.dll").read_bytes(), before["winmm.dll"])
        self.assertEqual((self.game / "isaac_lan_probe.dll").read_bytes(), b"new version")
        (recovery,) = self.game.glob(".isaac-lan-transaction-*")
        self.assertIn(windows_path(recovery), output)
        record = json.loads((recovery / "recovery.json").read_text())
        for entry in record["files"]:
            name = entry["path"].replace("\\", "/").rsplit("/", 1)[-1]
            self.assertEqual((recovery / entry["backup"]).read_bytes(), before[name])

    def test_cleanup_failure_preserves_success_result(self):
        output = self.run_installer(
            inject=r"""
function Remove-Item {
    param($LiteralPath, [switch]$Recurse, [switch]$Force)
    throw [UnauthorizedAccessException]::new('injected cleanup failure')
}
"""
        )
        self.assertIn("Installed.", output)
        self.assertIn("Could not remove temporary folder", output)
        for name in OWNED:
            self.assertEqual((self.game / name).read_bytes(), (self.package / name).read_bytes())

    def collect_steam_logs(self, documents, output):
        result = powershell(
            ROOT / "tools/collect_steam_logs.ps1",
            "-MyGamesDirectory",
            windows_path(documents),
            "-OutputDirectory",
            windows_path(output),
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        (archive,) = output.glob("Isaac-LAN-Steam-Logs-*.zip")
        with ZipFile(archive) as zipped:
            self.assertEqual(set(zipped.namelist()), {"events.log", "routes.csv", "summary.txt"})
            return tuple(
                zipped.read(f).decode("utf-8-sig")
                for f in ("events.log", "routes.csv", "summary.txt")
            )

    def test_steam_logs_capture_both_paths_and_previous_launch(self):
        documents = self.root / "My Games"
        profile = documents / "Binding of Isaac Repentance+"
        logs = profile / "isaac-lan/logs"
        line = "[2026-11-27 18:00:00.000+08:00] [INFO] [pid=23] "
        for day, label in ((20, "stale"), (21, "previous"), (22, "current")):
            launch = logs / f"202611{day}-181500-000-p23"
            launch.mkdir(parents=True)
            (launch / "startup.log").write_text(
                line.replace("18:00", "18:15") + "steam_lobby=" + label + "\n", encoding="utf-8"
            )
        run = logs / "20261121-181500-000-p23/001-ABCDEFGH-host"
        run.mkdir()
        (run / "runtime.log").write_text(
            line
            + "steam_p2p=admitted link=7 state=1 end_reason=0\n"
            + "unrelated game data\n" * 80000
            + line
            + r"network_failure=read C:\Users\Jane Doe\file for 76561198000000000"
            + "\n"
            + line
            + "steam_route=relay pop=- rtt_ms=99999999999 max_jitter_us=1 delivery_quality=-1\n"
            + line
            + " steam_route=SDR pop=hkg rtt_ms=42 max_jitter_us=-1 delivery_quality=0.99 link=7"
            + " steam_route=direct pop=- rtt_ms=-1 max_jitter_us=25 delivery_quality=-1 link=8\n",
            encoding="utf-8",
        )
        (profile / "crash.dmp").write_bytes(b"unrelated private dump")
        events, routes, summary = self.collect_steam_logs(documents, self.root / "Log output")
        self.assertIn("steam_lobby=previous", events)
        self.assertIn("steam_lobby=current", events)
        self.assertIn("steam_p2p=admitted", events)
        self.assertLess(events.index("steam_p2p=admitted"), events.index("steam_lobby=previous"))
        self.assertIn("%USERPROFILE%", events)
        for unrelated in ("stale", "Jane Doe", "76561198000000000", "unrelated game data"):
            self.assertNotIn(unrelated, events)
        samples = list(csv.DictReader(io.StringIO(routes)))
        self.assertEqual(
            [(r["Route"], r["POP"], r["RTT_ms"], r["Link"]) for r in samples],
            [("SDR", "hkg", "42", "7"), ("direct", "-", "-1", "8")],
        )
        self.assertIn("Windowed:", summary)
        self.assertIn("mean RTT ms=n/a", summary)

    def test_steam_logs_without_mod_launch(self):
        documents = self.root / "My Games"
        profile = documents / "Binding of Isaac Repentance"
        profile.mkdir(parents=True)
        (profile / "log.txt").write_text(
            "[INFO] - Binding of Isaac: Repentance v1.7.9b.J835\nOther private content\n"
        )
        events, routes, summary = self.collect_steam_logs(documents, self.root / "No launch")
        self.assertEqual(events, "")
        self.assertEqual(list(csv.DictReader(io.StringIO(routes))), [])
        self.assertIn("No Isaac LAN launch logs", summary)
        self.assertIn("v1.7.9b.J835", summary)
        self.assertNotIn("private content", summary)

    def build_installer_directory(self, name):
        launchers = self.root / name
        subprocess.run(
            [
                sys.executable,
                str(ROOT / "tools/build_package.py"),
                "--build",
                str(self.package),
                "--output",
                str(launchers),
            ],
            check=True,
            capture_output=True,
            text=True,
            timeout=30,
        )
        return launchers

    def test_packaged_startup_diagnostic_entry_points(self):
        package = self.build_installer_directory("安装包 [test]")
        support = package / "startup-diagnostics"
        wrapper = self.root / "invoke.ps1"
        wrapper.write_text(
            "param($Launcher, $Pml)\nif ($Pml) { & $Launcher $Pml } else { & $Launcher }\nexit $LASTEXITCODE\n"
        )
        # Record what a double click or a dropped file passes to the real Windows hosts.
        # Use the shipped report and policy reader without recording or opening the desktop.
        (support / "Capture.ps1").write_text(
            """param([switch]$ReplayLatest, [string]$ReplayPml)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Report.ps1')
. (Join-Path $PSScriptRoot 'ReplayFacts.ps1')
Import-LaunchPolicy
$observed = @{
    Width = [IntPtr]::Size
    NativeWidth = if ([Environment]::Is64BitOperatingSystem) { 8 } else { 4 }
    Latest = $ReplayLatest.IsPresent
    Pml = $ReplayPml
    Report = @(New-StartupReport $null @() @() @() $null '')
}
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'observed.json'), ($observed | ConvertTo-Json))
""",
            encoding="utf-8-sig",
        )
        recording = self.root / "启动 记录.pml"
        recording.touch()
        observed = support / "observed.json"
        for launcher, latest, args in (
            ("Diagnose-Startup.cmd", False, ()),
            ("Analyze-Startup-Trace.cmd", True, ()),
            ("Analyze-Startup-Trace.cmd", False, (windows_path(recording),)),
        ):
            with self.subTest(launcher=launcher, args=args):
                result = powershell(wrapper, windows_path(package / launcher), *args)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                actual = json.loads(observed.read_bytes())
                observed.unlink()
                self.assertEqual(
                    actual["Width"],
                    4 if launcher == "Diagnose-Startup.cmd" else actual["NativeWidth"],
                )
                self.assertEqual(actual["Latest"], latest)
                self.assertEqual(actual["Pml"], args[0] if args else "")
                self.assertIn("结果　未观察到本次游戏启动。", actual["Report"])

    def test_system_dll_alone_does_not_identify_the_cause(self):
        package = self.build_installer_directory("diagnostic evidence")
        script = self.root / "policy-report.ps1"
        output = self.root / "policy-report.json"
        script.write_text(
            r"""param($Report, $Output)
$ErrorActionPreference = 'Stop'
. $Report
$snapshot = [pscustomobject]@{
    Id = 42; Exe = 'D:\Game\isaac-ng.exe'; Started = [DateTime]::UtcNow; Complete = $true
    Modules = @('C:\Windows\SysWOW64\winmm.dll', 'D:\Game\language_unlocker.dll')
    Install = @{ State = 'Match'; Evidence = 'The installed loader matches the manifest.' }
    Launch = @{ PreferSystem32 = 'OFF' }; LogLines = @()
}
$reports = @{}
foreach ($policy in 'ON', 'OFF', 'UNKNOWN') {
    $snapshot.Launch.PreferSystem32 = $policy
    $reports[$policy] = @(New-StartupReport $null @($snapshot) @() @() $null '' -TraceOnly)
}
[IO.File]::WriteAllText($Output, ($reports | ConvertTo-Json))
"""
        )
        result = powershell(
            script, windows_path(package / "startup-diagnostics/Report.ps1"), windows_path(output)
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        reports = json.loads(output.read_bytes())
        for state in ("ON", "OFF", "UNKNOWN"):
            with self.subTest(policy=state):
                (finding,) = (line for line in reports[state] if line.startswith("结果　"))
                if state == "ON":
                    self.assertIn("最符合现有证据", finding)
                    self.assertIn("系统目录优先", finding)
                else:
                    self.assertIn("原因待确认", finding)
                self.assertNotIn("language_unlocker", finding)

    def test_startup_compatibility_advice_and_replay(self):
        package = self.build_installer_directory("诊断 [compatibility]")
        output = self.root / "reports.json"
        result = powershell(
            ROOT / "tests/fixtures/startup_compatibility.ps1",
            windows_path(package / "startup-diagnostics"),
            windows_path(output),
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        reports = json.loads(output.read_bytes())
        for case in ("steam", "replay"):
            with self.subTest(case=case):
                report = reports[case]
                self.assertIn(r"D:\Steam\steam.exe", report)
                self.assertIn("当前用户", report)
                self.assertIn("Windows 8", report)
                self.assertIn("以兼容模式运行这个程序", report)
                self.assertEqual(report.count("禁用全屏优化"), 1)
                self.assertIn("Steam → 退出", report)
                self.assertIn("局域网联机", report)
                self.assertNotIn("【已定位】", report)
                self.assertNotIn("RUNASADMIN", report)
        self.assertIn("录制时", reports["replay"])
        self.assertIn("Windows 8", reports["versionOnly"])
        self.assertNotIn("禁用全屏优化", reports["versionOnly"])
        self.assertIn("更改所有用户的设置", reports["game"])
        self.assertIn("禁用全屏优化", reports["game"])
        self.assertNotIn("以兼容模式运行这个程序", reports["game"])
        self.assertNotIn(r"D:\Steam\steam.exe", reports["game"])
        self.assertIn(
            r"E:\Game\isaac-ng.exe（打开「更改所有用户的设置」）　「禁用全屏优化」",
            reports["bothPrograms"],
        )
        self.assertIn(
            r"D:\Steam\steam.exe（当前用户）　「以兼容模式运行这个程序」", reports["bothPrograms"]
        )
        self.assertIn("系统目录优先", reports["policy"])
        self.assertIn("Windows 8", reports["policy"])
        self.assertIn("未能完整读取兼容性设置", reports["unreadable"])
        self.assertIn("菜单代码已就绪", reports["ready"])
        self.assertIn("缺少安装文件", reports["missing"])
        self.assertIn("被拒绝", reports["denied"])
        for case in (
            "ready",
            "missing",
            "mismatch",
            "denied",
            "local",
            "partial",
            "unrelated",
            "reusedChild",
            "reusedParent",
            "otherSession",
            "otherParent",
            "unreadable",
            "oldReplay",
        ):
            with self.subTest(case=case):
                self.assertNotIn("取消勾选", reports[case])
                self.assertNotIn("Windows 8", reports[case])
        self.assertIn("Diagnose-Startup.cmd", reports["oldReplay"])

    def test_packaged_launchers_preserve_exit_code_after_pause(self):
        launchers = self.build_installer_directory("launchers with spaces")
        wrapper = self.root / "run-launcher.ps1"
        wrapper.write_text("param([string]$Launcher)\n& $Launcher\nexit $LASTEXITCODE\n")
        for code in (0, 7):
            for script in ("install.ps1", "collect_steam_logs.ps1"):
                (launchers / script).write_text(f"exit {code}\n")
            for mode in ("Install", "Uninstall", "Collect-Steam-Logs"):
                with self.subTest(mode=mode, exit_code=code):
                    result = powershell(wrapper, windows_path(launchers / f"{mode}.cmd"))
                    self.assertEqual(result.returncode, code, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
