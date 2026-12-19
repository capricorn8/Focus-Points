"""Focused offline checks. All writes are confined to temporary trees."""
import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import update_exiftool as u
from update_exiftool import p


def fixture(folder, version, bad=None):
    """Inert format fixtures, no real executable or upstream release."""
    check = []
    for key in u.KEYS:
        win = key == u.KEYS[0]
        root, name, checks = p.exiftool_names(version, win)
        files = {path: b"test" for path in p.CATALOG[key]["files"]}
        base = "exiftool_files/" if win else ""
        if win:
            fake = b"MZ" + bytes(58) + (64).to_bytes(4, "little") + b"PE\0\0\x64\x86"
            files[base + "readme_windows.txt"] = files[base + "windows_exiftool.txt"] = b"fixture"
            files.pop("exiftool.exe")
            files["exiftool(-k).exe"] = files[base + "perl555.dll"] = fake
            files[base + "perl.exe"] = fake + b"perl555.dll"
            if bad == "unsafe":
                files["../bad"] = b"x"
            if bad == "collision":
                files["readme.TXT"] = b"x"
            if bad == "missing":
                del files[base + "LICENSE"]
        files[base + "lib/Image/ExifTool.pm"] = f"$VERSION = '{version}';".encode()
        v = "0.01" if bad == key else version
        files[base + "exiftool.pl" if win else "exiftool"] = f"my $version = '{v}';".encode()
        archive = folder / name
        dirs = {d.as_posix() for f in files for d in Path(f).parents if d != Path(".")}
        with (zipfile.ZipFile(archive, "w") if win else tarfile.open(archive, "w:gz")) as writer:
            for path in sorted(dirs) + list(files):
                directory = path in dirs
                content = files.get(path, b"")
                full = root + "/" + path
                if win:
                    item = zipfile.ZipInfo(full + ("/" if directory else ""))
                    item.create_system = 3
                    item.external_attr = (0o40755 if directory else 0o100644) << 16
                    writer.writestr(item, content)
                else:
                    item = tarfile.TarInfo(full)
                    item.type = tarfile.DIRTYPE if directory else tarfile.REGTYPE
                    item.mode = 0o755 if directory or path == "exiftool" else 0o644
                    item.size = len(content)
                    writer.addfile(item, io.BytesIO(content))
        check.append(f"SHA2-256({name})= {p.sha256_file(archive)}")
    (folder / checks).write_text("\n".join(check))


class Lifecycle(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.cache = self.root / "cache"
        self.src = self.root / "Original files"
        self.cache.mkdir()
        self.src.mkdir()
        self.plugin = self.root / "Test.lrdevplugin"
        self.live = self.plugin / "bin/ExifTool"
        for key in u.KEYS:
            folder = self.live / p.CATALOG[key]["platform"]
            folder.mkdir(parents=True)
            (folder / "old").write_bytes(b"old")
        (self.plugin / "PlatformUtils.lua").touch()
        self.before = u.snapshot(self.live)
        self.lock = self.root / "lock.json"
        shutil.copyfile(u.LOCK, self.lock)
        self.initial = self.lock.read_bytes()
        for change in (patch.multiple(u, PLUGIN=self.plugin, STATE=self.root / "state", LOCK=self.lock),
                       patch.object(p, "DEFAULT_CACHE", self.cache)):
            change.start()
            self.addCleanup(change.stop)

    def cli(self, *args):
        with patch.object(sys, "argv", ["update_exiftool.py", *args]), contextlib.redirect_stdout(io.StringIO()):
            u.main()

    def prepare(self, version="0.02"):
        self.cli("prepare", version, "--source", str(self.src))

    def test_postpone_rollback_reactivate_and_promote(self):
        fixture(self.src, "0.02")
        self.prepare()
        self.assertEqual(self.before, u.snapshot(self.live))
        with self.assertRaises(p.PackageError):
            self.prepare()
        with self.assertRaises((FileNotFoundError, p.PackageError)):
            self.cli("promote", "0.02", "--accepted")
        self.cli("activate", "0.02")
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self.cli("promote", "0.02")
        self.cli("rollback")
        self.assertEqual(self.before, u.snapshot(self.live))
        self.assertEqual(self.lock.read_bytes(), self.initial)
        shutil.rmtree(self.src)
        self.cli("activate", "0.02")
        self.assertEqual(self.lock.read_bytes(), self.initial)
        self.cli("promote", "0.02", "--accepted")
        new = p.validate_lock(u.read(self.lock))
        old = json.loads(self.initial)
        for key, pin in new["components"].items():
            if key in u.KEYS:
                self.assertEqual(pin["configuration"], "0.02")
                self.assertEqual(p.locked_payload(self.cache, key, pin)[0], pin)
            else:
                self.assertEqual(old["components"][key], pin)
        self.cli("rollback")
        self.assertEqual(new, u.read(self.lock))

    def test_two_candidates_restore_previous_pair_and_protect_rollback(self):
        for v in ("0.02", "0.03"):
            fixture(self.src, v)
            self.prepare(v)
            self.cli("activate", v)
            if v == "0.02":
                first = u.snapshot(self.live)
        second = u.snapshot(self.live)
        self.assertNotEqual(first, second)
        with self.assertRaises(p.PackageError):
            self.cli("promote", "0.02", "--accepted")
        with patch.object(u, "atomic", side_effect=OSError("state locked")), self.assertRaises(OSError):
            self.cli("rollback")
        self.assertEqual(second, u.snapshot(self.live))
        with patch.object(p, "locked_payload", side_effect=AssertionError("cache accessed")):
            self.cli("rollback")
            self.assertEqual(first, u.snapshot(self.live))
            self.cli("rollback")
        self.assertEqual(self.before, u.snapshot(self.live))
        self.assertEqual(self.initial, self.lock.read_bytes())

    def test_auto_restore(self):
        fixture(self.src, "0.02")
        self.prepare()
        with patch.object(u, "atomic", side_effect=OSError("receipt failed")), self.assertRaises(OSError):
            self.cli("activate", "0.02")
        self.assertEqual(self.before, u.snapshot(self.live))
        original = Path.rename

        def denied(src, dst):
            if src.name == "candidate":
                raise PermissionError("locked")
            return original(src, dst)

        with patch.object(Path, "rename", denied), self.assertRaises(PermissionError):
            self.cli("activate", "0.02")
        self.assertEqual(self.before, u.snapshot(self.live))
        self.assertEqual(self.lock.read_bytes(), self.initial)

    def test_reject_invalid_pair(self):
        for bad in (*u.KEYS, "unsafe", "collision", "missing", "checksum"):
            with self.subTest(bad=bad):
                fixture(self.src, "0.02", bad)
                if bad == "checksum":
                    (self.src / "checksums-0.02.txt").write_text("wrong")
                with self.assertRaises(p.PackageError):
                    self.prepare()
                for key in u.KEYS:
                    self.assertFalse(u.entry(self.cache, key, "0.02").exists())

    def test_overwrite_and_tamper(self):
        fixture(self.src, "0.02")
        self.prepare()
        proof = u.receipt(u.STATE, "0.02")
        old = proof.read_bytes()
        proof.unlink()
        with self.assertRaises(p.PackageError):
            self.prepare()
        proof.write_bytes(old)
        entry = u.entry(self.cache, u.KEYS[1], "0.02")
        (entry / "Verified.csv").write_bytes(b"bad")
        with self.assertRaises(p.PackageError):
            self.cli("activate", "0.02")
        self.assertEqual(self.before, u.snapshot(self.live))

    @unittest.skipUnless(os.getenv("FPV_EXIFTOOL_ORIGINALS"), "set FPV_EXIFTOOL_ORIGINALS to 13.66 originals")
    def test_originals(self):
        self.src = Path(os.environ["FPV_EXIFTOOL_ORIGINALS"]).resolve()
        self.prepare("13.66")
        for key, pin in u.read(u.receipt(u.STATE, "13.66")).items():
            accepted = {
                "windows-exiftool": ("b9c8cefa6884698f645bca9f676596c9f06840b25261f43f32dd2b823856788c", "a9c0b7dc5a744cdaf19fa2c76b2733eb305022a47e7a3e0c7d984c08df6e6796"),
                "macos-exiftool": ("be9c8de50a16c122b19737d3793db9c4b8846aaaa6443f75ad358e3b405e3acc", "ae4dfaa73b2a8840ae8a7b0304988eb02404ce4503a0709ae8ba846e242f53c1"),
            }
            self.assertEqual((pin["payload_sha256"], pin["distribution_sha256"]), accepted[key])
        self.cli("activate", "13.66")
        self.assertEqual(len([f for f in self.live.rglob("*") if f.is_file()]), 762)
        self.cli("rollback")
        self.assertEqual(self.before, u.snapshot(self.live))
        self.assertEqual(self.lock.read_bytes(), self.initial)


if __name__ == "__main__":
    unittest.main()
