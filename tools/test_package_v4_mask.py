"""Regression tests for transactional component artifact imports."""

from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import io
import os
import pathlib
import sys
import subprocess
import tarfile
import tempfile
import unittest
import zipfile
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import package_v4_mask as package


COMMIT = "a" * 40


class FakeGitHubClient:
    workflow_event = "workflow_dispatch"

    def __init__(self, _token: str):
        pass

    def verify_run(self, component: dict, run_id: str, artifact_sha: str) -> dict:
        return {
            "repository": package.REPOSITORY,
            "workflow_path": component["workflow_path"],
            "workflow_event": self.workflow_event,
            "branch": package.BRANCH,
            "run_id": run_id,
            "build_commit": COMMIT,
            "artifact_name": component["artifact_name"],
            "artifact_id": 987654,
            "artifact_api_digest": None,
            "artifact_api_digest_matches_download": None,
            "input_blobs": {path: "b" * 40 for path in component["inputs"]},
        }


def add_tar_directory(archive: tarfile.TarFile, name: str) -> None:
    member = tarfile.TarInfo(name)
    member.type = tarfile.DIRTYPE
    member.mode = 0o755
    archive.addfile(member)


def add_tar_file(archive: tarfile.TarFile, name: str, contents: bytes, mode: int = 0o644) -> None:
    member = tarfile.TarInfo(name)
    member.mode = mode
    member.size = len(contents)
    archive.addfile(member, io.BytesIO(contents))


def write_focusmask_tar(path: pathlib.Path, extra_links: tuple[tuple[str, str], ...] = ()) -> None:
    files = {
        "macos-arm64/FocusMaskProcessor": (b"macOS executable", 0o755),
        "macos-arm64/_internal/library.dylib": (b"runtime library", 0o644),
        "macos-arm64/_internal/Python.framework/Versions/3.12/Python": (b"Python runtime", 0o755),
        "macos-arm64/_internal/Python.framework/Versions/3.12/Resources/Info.plist": (b"plist", 0o644),
    }
    links = [
        ("macos-arm64/_internal/Python.framework/Python", "Versions/Current/Python"),
        ("macos-arm64/_internal/Python.framework/Resources", "Versions/Current/Resources"),
        ("macos-arm64/_internal/Python.framework/Versions/Current", "3.12"),
        *extra_links,
    ]
    directory_names = {"macos-arm64", "macos-arm64/_internal"}
    for name in list(files) + [name for name, _ in links]:
        parts = name.split("/")
        directory_names.update("/".join(parts[:index]) for index in range(1, len(parts)))
    symlink_names = {name for name, _ in links}
    directory_names.difference_update(symlink_names)
    with tarfile.open(path, "w:gz") as archive:
        for name in sorted(directory_names, key=lambda value: (value.count("/"), value)):
            add_tar_directory(archive, name)
        for name, (contents, mode) in files.items():
            add_tar_file(archive, name, contents, mode)
        for name, target in links:
            member = tarfile.TarInfo(name)
            member.type = tarfile.SYMTYPE
            member.linkname = target
            member.mode = 0o777
            archive.addfile(member)


def write_imagemagick_tar(path: pathlib.Path) -> None:
    files = {
        "macos-arm64/bin/magick": (b"magick executable", 0o755),
        "macos-arm64/etc/ImageMagick-7/policy.xml": (b"policy", 0o644),
        "macos-arm64/share/ImageMagick-7/configure.xml": (b"configure", 0o644),
        "macos-arm64/LICENSE-ImageMagick": (b"ImageMagick license", 0o644),
        "macos-arm64/LICENSE-libjpeg-turbo.md": (b"JPEG license", 0o644),
        "macos-arm64/README.ijg": (b"JPEG readme", 0o644),
        "macos-arm64/NOTICE.txt": (b"Notices", 0o644),
    }
    directories = {"macos-arm64"}
    for name in files:
        parts = name.split("/")
        directories.update("/".join(parts[:index]) for index in range(1, len(parts)))
    with tarfile.open(path, "w:gz") as archive:
        for name in sorted(directories, key=lambda value: (value.count("/"), value)):
            add_tar_directory(archive, name)
        for name, (contents, mode) in files.items():
            add_tar_file(archive, name, contents, mode)


class ImportLifecycleTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        self.cache = self.root / "release cache"
        self.cache.mkdir()
        self.patches = (
            mock.patch.object(package, "get_github_token", return_value="test-token"),
            mock.patch.object(package, "GitHubClient", FakeGitHubClient),
        )
        for patcher in self.patches:
            patcher.start()
            self.addCleanup(patcher.stop)
        self.addCleanup(self.temp.cleanup)

    def import_component(self, key: str, run_id: str, artifact: pathlib.Path,
                         event: str = "workflow_dispatch") -> pathlib.Path:
        component = package.COMPONENTS[key]
        args = argparse.Namespace(component=key, run_id=run_id, artifact_zip=str(artifact))
        FakeGitHubClient.workflow_event = event
        package.import_artifact(args, self.root, self.cache)
        entry = package.expected_entry_path(self.cache, component, run_id, COMMIT)
        self.assertTrue(entry.is_dir())
        manifest = package.verify_entry(entry)
        self.assertEqual(manifest["component_id"], component["component_id"])
        self.assertEqual(manifest["workflow_event"], event)
        self.assertEqual(list(entry.parent.glob(".import-*")), [])
        return entry

    def test_windows_import_stages_validates_publishes_and_verifies(self) -> None:
        artifact = self.root / "windows artifact.zip"
        with zipfile.ZipFile(artifact, "w") as archive:
            archive.writestr("FocusMaskProcessor.exe", b"processor executable")
            archive.writestr("_internal/runtime.dll", b"runtime library")

        entry = self.import_component("windows-focusmask", "10001", artifact, event="push")
        self.assertEqual((entry / "payload/FocusMaskProcessor.exe").read_bytes(), b"processor executable")
        package.command_verify(argparse.Namespace(component="windows-focusmask"), self.root, self.cache)

    def test_macos_import_stages_validates_publishes_and_verifies_without_extracting_tar(self) -> None:
        tar_path = self.root / "FocusMaskProcessor-macos-arm64.tar.gz"
        write_focusmask_tar(tar_path, (("macos-arm64/processor-link", "FocusMaskProcessor"),))

        artifact = self.root / "macOS Actions artifact.zip"
        with zipfile.ZipFile(artifact, "w") as outer:
            outer.write(tar_path, arcname=tar_path.name)

        entry = self.import_component("macos-focusmask", "10002", artifact)
        cached_tar = entry / "payload" / package.COMPONENTS["macos-focusmask"]["payload_name"]
        self.assertEqual(cached_tar.read_bytes(), tar_path.read_bytes())
        manifest = package.verify_entry(entry)
        self.assertIn(
            {"path": "macos-arm64/processor-link", "type": "symlink", "mode": 0o777,
             "size": 0, "sha256": None, "target": "FocusMaskProcessor"},
            manifest["payload"]["inventory"],
        )
        package.command_verify(argparse.Namespace(component="macos-focusmask"), self.root, self.cache)
        self.assertFalse((entry / "payload/macos-arm64").exists())

    def test_failed_import_removes_staging_and_does_not_publish(self) -> None:
        artifact = self.root / "invalid artifact.zip"
        with zipfile.ZipFile(artifact, "w") as archive:
            archive.writestr("../escape", b"unsafe")
        run_id = "10003"
        component = package.COMPONENTS["windows-focusmask"]
        args = argparse.Namespace(component="windows-focusmask", run_id=run_id, artifact_zip=str(artifact))

        with self.assertRaises(package.PackageError):
            package.import_artifact(args, self.root, self.cache)

        component_root = self.cache / "components" / component["cache_path"]
        self.assertEqual(list(component_root.glob(".import-*")), [])
        self.assertFalse(package.expected_entry_path(self.cache, component, run_id, COMMIT).exists())

    def test_staging_inherits_parent_acl_and_is_validated_before_publication(self) -> None:
        artifact = self.root / "windows artifact.zip"
        with zipfile.ZipFile(artifact, "w") as archive:
            archive.writestr("FocusMaskProcessor.exe", b"processor")
            archive.writestr("_internal/runtime.dll", b"runtime")
        component = package.COMPONENTS["windows-focusmask"]
        target = package.expected_entry_path(self.cache, component, "10004", COMMIT)
        verify = package.verify_entry
        seen = []

        def check_staging(entry, *args, **kwargs):
            self.assertTrue(kwargs["allow_import_staging"])
            self.assertFalse(target.exists())
            self.assertTrue((entry / "manifest.json").is_file())
            if os.name == "nt":
                self.assert_inherited_windows_acl(entry)
            seen.append(entry)
            return verify(entry, *args, **kwargs)

        args = argparse.Namespace(component="windows-focusmask", run_id="10004", artifact_zip=str(artifact))
        with mock.patch.object(package, "verify_entry", side_effect=check_staging):
            package.import_artifact(args, self.root, self.cache)
        self.assertEqual(len(seen), 1)
        self.assertFalse(seen[0].exists())
        self.assertTrue(target.is_dir())
        if os.name == "nt":
            self.assert_inherited_windows_acl(target)
        verify(target, component)

    def assert_inherited_windows_acl(self, path: pathlib.Path) -> None:
        import ctypes
        from ctypes import wintypes

        class AclSizeInformation(ctypes.Structure):
            _fields_ = [("AceCount", wintypes.DWORD), ("AclBytesInUse", wintypes.DWORD),
                        ("AclBytesFree", wintypes.DWORD)]

        advapi = ctypes.WinDLL("advapi32", use_last_error=True)
        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        pointer = ctypes.c_void_p
        advapi.GetNamedSecurityInfoW.argtypes = [wintypes.LPWSTR, wintypes.DWORD, wintypes.DWORD,
                                                pointer, pointer, ctypes.POINTER(pointer), pointer,
                                                ctypes.POINTER(pointer)]
        advapi.GetNamedSecurityInfoW.restype = wintypes.DWORD
        advapi.GetSecurityDescriptorControl.argtypes = [pointer, ctypes.POINTER(wintypes.WORD),
                                                       ctypes.POINTER(wintypes.DWORD)]
        advapi.GetAclInformation.argtypes = [pointer, pointer, wintypes.DWORD, wintypes.DWORD]
        advapi.GetAce.argtypes = [pointer, wintypes.DWORD, ctypes.POINTER(pointer)]
        kernel.LocalFree.argtypes = [pointer]
        dacl, descriptor = pointer(), pointer()
        result = advapi.GetNamedSecurityInfoW(str(path), 1, 4, None, None,
                                              ctypes.byref(dacl), None, ctypes.byref(descriptor))
        self.assertEqual(result, 0, "GetNamedSecurityInfoW failed for {}".format(path))
        try:
            control, revision = wintypes.WORD(), wintypes.DWORD()
            self.assertTrue(advapi.GetSecurityDescriptorControl(descriptor, ctypes.byref(control), ctypes.byref(revision)))
            self.assertFalse(control.value & 0x1000, "DACL is protected from inheritance")
            info = AclSizeInformation()
            self.assertTrue(advapi.GetAclInformation(dacl, ctypes.byref(info), ctypes.sizeof(info), 2))
            inherited = 0
            for index in range(info.AceCount):
                ace = pointer()
                self.assertTrue(advapi.GetAce(dacl, index, ctypes.byref(ace)))
                inherited += bool(ctypes.cast(ace, ctypes.POINTER(ctypes.c_ubyte))[1] & 0x10)
            self.assertGreater(inherited, 0, "No inherited ACEs found")
        finally:
            kernel.LocalFree(descriptor)

    def test_interrupted_import_cleans_staging(self) -> None:
        artifact = self.root / "windows artifact.zip"
        with zipfile.ZipFile(artifact, "w") as archive:
            archive.writestr("FocusMaskProcessor.exe", b"processor")
            archive.writestr("_internal/runtime.dll", b"runtime")
        component = package.COMPONENTS["windows-focusmask"]
        args = argparse.Namespace(component="windows-focusmask", run_id="10005", artifact_zip=str(artifact))
        with mock.patch.object(package, "write_manifest", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                package.import_artifact(args, self.root, self.cache)
        parent = self.cache / "components" / component["cache_path"]
        self.assertEqual(list(parent.glob(".import-*")), [])
        self.assertFalse(package.expected_entry_path(self.cache, component, "10005", COMMIT).exists())

    def test_import_does_not_replace_entry_created_before_publication(self) -> None:
        artifact = self.root / "windows artifact.zip"
        with zipfile.ZipFile(artifact, "w") as archive:
            archive.writestr("FocusMaskProcessor.exe", b"processor")
            archive.writestr("_internal/runtime.dll", b"runtime")
        component = package.COMPONENTS["windows-focusmask"]
        target = package.expected_entry_path(self.cache, component, "10006", COMMIT)
        verify = package.verify_entry

        def create_competing_entry(*args, **kwargs):
            manifest = verify(*args, **kwargs)
            target.mkdir()
            (target / "sentinel").write_bytes(b"existing entry")
            return manifest

        args = argparse.Namespace(component="windows-focusmask", run_id="10006", artifact_zip=str(artifact))
        with mock.patch.object(package, "verify_entry", side_effect=create_competing_entry):
            with self.assertRaisesRegex(package.PackageError, "refusing to overwrite"):
                package.import_artifact(args, self.root, self.cache)
        self.assertEqual((target / "sentinel").read_bytes(), b"existing entry")
        self.assertEqual(list(target.parent.glob(".import-*")), [])


class MacArchiveSymlinkTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.component = package.COMPONENTS["macos-focusmask"]

    def inspect(self, extra_links: tuple[tuple[str, str], ...] = ()) -> list[dict]:
        archive = self.root / "processor.tar.gz"
        write_focusmask_tar(archive, extra_links)
        return package.inspect_macos_tar(archive, self.component)

    def test_python_framework_current_and_intermediate_links_resolve(self) -> None:
        inventory = self.inspect()
        links = {item["path"]: item["target"] for item in inventory if item["type"] == "symlink"}
        base = "macos-arm64/_internal/Python.framework/"
        self.assertEqual(links[base + "Versions/Current"], "3.12")
        self.assertEqual(links[base + "Python"], "Versions/Current/Python")
        self.assertEqual(links[base + "Resources"], "Versions/Current/Resources")

    def test_chained_file_and_directory_symlinks_resolve(self) -> None:
        inventory = self.inspect((
            ("macos-arm64/_internal/alias-one", "alias-two"),
            ("macos-arm64/_internal/alias-two", "alias-three"),
            ("macos-arm64/_internal/alias-three", "library.dylib"),
            ("macos-arm64/_internal/FrameworkAlias", "Python.framework/Versions/Current"),
        ))
        self.assertIn("macos-arm64/_internal/alias-one", {item["path"] for item in inventory})
        self.assertIn("macos-arm64/_internal/FrameworkAlias", {item["path"] for item in inventory})

    def test_circular_symlinks_are_rejected(self) -> None:
        with self.assertRaisesRegex(package.PackageError, "Cyclic link"):
            self.inspect((
                ("macos-arm64/_internal/cycle-a", "cycle-b"),
                ("macos-arm64/_internal/cycle-b", "cycle-a"),
            ))

    def test_dangling_symlinks_are_rejected(self) -> None:
        with self.assertRaisesRegex(package.PackageError, "does not exist"):
            self.inspect((("macos-arm64/_internal/dangling", "missing-file"),))

    def test_indirect_path_traversal_through_symlink_is_rejected(self) -> None:
        with self.assertRaisesRegex(package.PackageError, "escapes its component"):
            self.inspect((
                ("macos-arm64/_internal/indirect", "nested/escape/file"),
                ("macos-arm64/_internal/nested/escape", "../../../outside"),
            ))


class OfflineReleasePackageTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        self.repo = self.root / "source repo"
        self.repo.mkdir()
        subprocess.run(["git", "init", "-q"], cwd=self.repo, check=True)
        subprocess.run(["git", "config", "user.name", "Packaging Test"], cwd=self.repo, check=True)
        subprocess.run(["git", "config", "user.email", "packaging-test@example.invalid"], cwd=self.repo, check=True)

        input_paths = {path for component in package.COMPONENTS.values() for path in component["inputs"]}
        files = {path: b"build input\n" for path in input_paths}
        files.update({
            "focuspoints.lrplugin/Info.lua": b"return { LrSdkVersion = 5.0 }\n",
            "focuspoints.lrplugin/FocusMask.lua": b"-- production\n",
            "focuspoints.lrplugin/FocusPoint.lua": b"-- committed viewer\n",
            "focuspoints.lrplugin/FocusMaskResize.py": b"# committed processor source\n",
            "focuspoints.lrplugin/ExifTool.config": b"# config\n",
            "focuspoints.lrplugin/assets/marker.png": b"asset",
            "focuspoints.lrplugin/focus_points/renderer.lua": b"-- renderer\n",
            "focuspoints.lrplugin/bin/exiftool.exe": b"exiftool-windows",
            "focuspoints.lrplugin/bin/exiftool_files/lib.pm": b"runtime",
            "focuspoints.lrplugin/bin/exiftool/exiftool": b"#!/usr/bin/perl\n",
            "focuspoints.lrplugin/bin/exiftool/lib/ExifTool.pm": b"runtime",
            "focuspoints.lrplugin/bin/ImageMagick/magick.exe": b"windows-magick",
            "focuspoints.lrplugin/bin/ImageMagick/colors.xml": b"windows config",
            "focuspoints.lrplugin/docs/guide.md": b"must not ship",
            "focuspoints.lrplugin/build/dev.py": b"must not ship",
        })
        for name, contents in files.items():
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(contents)
        (self.repo / "focuspoints.lrplugin/bin/exiftool/exiftool").chmod(0o755)
        subprocess.run(["git", "add", "-A"], cwd=self.repo, check=True)
        subprocess.run(["git", "update-index", "--chmod=+x",
                        "focuspoints.lrplugin/bin/exiftool/exiftool"], cwd=self.repo, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "test package source"], cwd=self.repo, check=True)
        self.commit = subprocess.run(
            ["git", "rev-parse", "HEAD"], cwd=self.repo, check=True,
            stdout=subprocess.PIPE, text=True,
        ).stdout.strip().lower()
        # A dirty working tree must not leak into a package based on this commit.
        (self.repo / "focuspoints.lrplugin/FocusPoint.lua").write_bytes(b"-- uncommitted change\n")
        (self.repo / "focuspoints.lrplugin/UNTRACKED.lua").write_text("return true\n", encoding="utf-8")

        self.cache = self.root / "cache"
        self.cache.mkdir()
        self.run_ids = {"windows-focusmask": "20001", "macos-focusmask": "20002",
                        "macos-imagemagick": "20003"}
        self._create_cached_components()

    def _create_cache_entry(self, key: str, create_payload) -> None:
        component = package.COMPONENTS[key]
        run_id = self.run_ids[key]
        entry = self.cache / "components" / component["cache_path"] / (run_id + "-" + self.commit)
        payload_dir = entry / "payload"
        payload_dir.mkdir(parents=True)
        payload_record = create_payload(payload_dir)
        build_inputs = [{
            "path": path,
            "git_blob_sha": package.git_blob_at_revision(self.repo, self.commit, path),
        } for path in component["inputs"]]
        manifest = {
            "schema_version": package.SCHEMA_VERSION,
            "component_id": component["component_id"],
            "component_key": key,
            "repository": package.REPOSITORY,
            "workflow_path": component["workflow_path"],
            "workflow_event": "workflow_dispatch",
            "branch": package.BRANCH,
            "workflow_run_id": run_id,
            "build_commit_sha": self.commit,
            "artifact_name": component["artifact_name"],
            "artifact_id": int(run_id),
            "imported_at": "2026-12-14T12:00:00+00:00",
            "original_artifact": {"filename": "artifact.zip", "size": 1,
                                  "sha256": "1" * 64, "github_digest": None,
                                  "github_digest_matches_download": None},
            "build_inputs": build_inputs,
            "payload": payload_record,
        }
        package.write_manifest(entry / "manifest.json", manifest)

    def _create_cached_components(self) -> None:
        def windows_payload(payload_dir: pathlib.Path) -> dict:
            (payload_dir / "_internal").mkdir()
            (payload_dir / "FocusMaskProcessor.exe").write_bytes(b"windows processor")
            (payload_dir / "_internal/runtime.dll").write_bytes(b"windows dll")
            inventory = package.windows_payload_inventory(payload_dir)
            for item in inventory:
                item["mode"] = 0o755 if item["path"].endswith(".exe") else 0o644
            return {"format": "directory", "sha256": package.tree_digest(inventory), "inventory": inventory}

        self._create_cache_entry("windows-focusmask", windows_payload)

        def macos_processor_payload(payload_dir: pathlib.Path) -> dict:
            filename = package.COMPONENTS["macos-focusmask"]["payload_name"]
            archive = payload_dir / filename
            write_focusmask_tar(archive)
            inventory = package.inspect_macos_tar(archive, package.COMPONENTS["macos-focusmask"])
            return {"format": "tar.gz", "filename": filename, "size": archive.stat().st_size,
                    "sha256": package.sha256_file(archive), "inventory": inventory}

        self._create_cache_entry("macos-focusmask", macos_processor_payload)

        def imagemagick_payload(payload_dir: pathlib.Path) -> dict:
            filename = package.COMPONENTS["macos-imagemagick"]["payload_name"]
            archive = payload_dir / filename
            write_imagemagick_tar(archive)
            inventory = package.inspect_macos_tar(archive, package.COMPONENTS["macos-imagemagick"])
            return {"format": "tar.gz", "filename": filename, "size": archive.stat().st_size,
                    "sha256": package.sha256_file(archive), "inventory": inventory}

        self._create_cache_entry("macos-imagemagick", imagemagick_payload)

    def test_selection_does_not_read_unrelated_manifest(self) -> None:
        component = package.COMPONENTS["windows-focusmask"]
        selected = package.expected_entry_path(self.cache, component, self.run_ids["windows-focusmask"], self.commit)
        unrelated = selected.parent / ("99999-" + "f" * 40)
        unrelated.mkdir()
        load_manifest = package.load_manifest

        def guarded_load(entry):
            if entry == unrelated:
                raise PermissionError("unrelated manifest is inaccessible")
            return load_manifest(entry)

        with mock.patch.object(package, "load_manifest", side_effect=guarded_load) as load:
            path, manifest = package.select_cached_component(self.cache, "windows-focusmask", self.run_ids["windows-focusmask"])
        self.assertEqual(path, selected)
        self.assertEqual(manifest["workflow_run_id"], self.run_ids["windows-focusmask"])
        self.assertNotIn(mock.call(unrelated), load.call_args_list)

    def test_selection_rejects_inaccessible_selected_manifest(self) -> None:
        with mock.patch.object(package, "load_manifest", side_effect=PermissionError("access denied")):
            with self.assertRaises(PermissionError):
                package.select_cached_component(self.cache, "windows-focusmask", self.run_ids["windows-focusmask"])

    def test_selection_rejects_ambiguous_run_id_before_reading_manifests(self) -> None:
        component = package.COMPONENTS["windows-focusmask"]
        selected = package.expected_entry_path(self.cache, component, self.run_ids["windows-focusmask"], self.commit)
        (selected.parent / (self.run_ids["windows-focusmask"] + "-" + "f" * 40)).mkdir()
        with mock.patch.object(package, "load_manifest") as load:
            with self.assertRaisesRegex(package.PackageError, "ambiguous"):
                package.select_cached_component(self.cache, "windows-focusmask", self.run_ids["windows-focusmask"])
        load.assert_not_called()

    def test_diagnostics_continue_and_return_failure_for_invalid_entries(self) -> None:
        component = package.COMPONENTS["windows-focusmask"]
        selected = package.expected_entry_path(self.cache, component, self.run_ids["windows-focusmask"], self.commit)
        mac_component = package.COMPONENTS["macos-focusmask"]
        mac_entry = package.expected_entry_path(self.cache, mac_component, self.run_ids["macos-focusmask"], self.commit)
        (mac_entry / "payload" / mac_component["payload_name"]).write_bytes(b"corrupted archive")
        load_manifest = package.load_manifest

        def guarded_load(entry):
            if entry == selected:
                raise PermissionError("access denied")
            return load_manifest(entry)

        for command in ("list", "verify", "compatibility"):
            with self.subTest(command=command):
                stdout, stderr = io.StringIO(), io.StringIO()
                with mock.patch.object(package, "repo_root_for_script", return_value=self.repo), \
                     mock.patch.object(package, "load_manifest", side_effect=guarded_load), \
                     contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                    status = package.main([command, "--cache-dir", str(self.cache)])
                self.assertEqual(status, 1)
                self.assertIn("1 successful, 2 failed", stdout.getvalue())
                self.assertIn("imagemagick-macos-arm64", stdout.getvalue())
                self.assertIn(str(selected).casefold(), stderr.getvalue().casefold())
                self.assertIn(str(mac_entry).casefold(), stderr.getvalue().casefold())

    def test_package_from_commit_and_validate_python_framework_zip_links(self) -> None:
        output = self.root / "output directory" / "Focus-Points-V4-Mask-PRE1.zip"
        args = argparse.Namespace(
            windows_run_id=self.run_ids["windows-focusmask"],
            macos_run_id=self.run_ids["macos-focusmask"],
            imagemagick_run_id=self.run_ids["macos-imagemagick"],
            source_revision=self.commit,
            output=str(output),
        )
        package_time = dt.datetime(2026, 4, 5, 13, 47, 39, 123000,
                                   tzinfo=dt.timezone(dt.timedelta(hours=5, minutes=30)))
        with mock.patch.object(package, "capture_package_timestamp", return_value=package_time) as capture_time:
            package.command_package(args, self.repo, self.cache)
        capture_time.assert_called_once_with()

        self.assertTrue(output.is_file())
        manifest_path = pathlib.Path(str(output) + ".manifest.json")
        release_manifest = package.json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(release_manifest["source_commit_sha"], self.commit)
        self.assertEqual(release_manifest["packaged_at"], "2026-04-05T08:17:39+00:00")
        self.assertEqual(release_manifest["validation"]["native_macos_runtime_validation"], "not performed")
        self.assertEqual(release_manifest["release_zip"]["sha256"], package.sha256_file(output))

        with zipfile.ZipFile(output) as archive:
            self.assertIsNone(archive.testzip())
            self.assertEqual({info.date_time for info in archive.infolist()}, {(2026, 4, 5, 13, 47, 38)})
            self.assertTrue(any(info.is_dir() for info in archive.infolist()))
            parent = output.stem + "/"
            self.assertEqual(archive.namelist().count(parent), 1)
            self.assertTrue(all(n == parent or n.startswith(parent + "focuspoints.lrplugin/")
                                for n in archive.namelist()))
            self.assertEqual(len(archive.infolist()), release_manifest["validation"]["entry_count"])
            self.assertIn(parent + "focuspoints.lrplugin/FocusPoint.lua", archive.namelist())
            self.assertNotIn(parent + "focuspoints.lrplugin/UNTRACKED.lua", archive.namelist())
            self.assertNotIn(parent + "focuspoints.lrplugin/docs/guide.md", archive.namelist())
            self.assertNotIn(parent + "focuspoints.lrplugin/build/dev.py", archive.namelist())
            self.assertEqual(archive.read(parent + "focuspoints.lrplugin/FocusPoint.lua"), b"-- committed viewer\n")
            python_link = parent + "focuspoints.lrplugin/bin/FocusMaskProcessor/macos-arm64/_internal/Python.framework/Python"
            current_link = parent + "focuspoints.lrplugin/bin/FocusMaskProcessor/macos-arm64/_internal/Python.framework/Versions/Current"
            self.assertEqual(archive.read(python_link), b"Versions/Current/Python")
            self.assertEqual(archive.read(current_link), b"3.12")
            for name in (python_link, current_link):
                info = archive.getinfo(name)
                self.assertEqual(info.create_system, 3)
                mode = (info.external_attr >> 16) & 0xFFFF
                self.assertEqual(package.stat.S_IFMT(mode), package.stat.S_IFLNK)
            magick = archive.getinfo(parent + "focuspoints.lrplugin/bin/ImageMagick/macos-arm64/bin/magick")
            self.assertTrue(((magick.external_attr >> 16) & 0o111) != 0)
            self.assertFalse(any(name.startswith(parent + "focuspoints.lrplugin/docs/") for name in archive.namelist()))

        renamed = output.with_name("wrong-parent.zip")
        renamed.write_bytes(output.read_bytes())
        with self.assertRaisesRegex(package.PackageError, "Unexpected release ZIP root"):
            package.validate_release_zip(renamed, package.PackagePlan(), {})

        previous_hash = package.sha256_file(output)
        with self.assertRaisesRegex(package.PackageError, "already exists"):
            package.command_package(args, self.repo, self.cache)
        self.assertEqual(package.sha256_file(output), previous_hash)

    def test_package_rejects_build_input_mismatch_without_creating_output(self) -> None:
        component = package.COMPONENTS["windows-focusmask"]
        run_id = self.run_ids["windows-focusmask"]
        entry = package.expected_entry_path(self.cache, component, run_id, self.commit)
        manifest_path = entry / "manifest.json"
        manifest = package.load_manifest(entry)
        manifest["build_inputs"][0]["git_blob_sha"] = "0" * 40
        package.write_manifest(manifest_path, manifest)
        output = self.root / "must-not-exist.zip"
        args = argparse.Namespace(
            windows_run_id=self.run_ids["windows-focusmask"],
            macos_run_id=self.run_ids["macos-focusmask"],
            imagemagick_run_id=self.run_ids["macos-imagemagick"],
            source_revision=self.commit,
            output=str(output),
        )
        with self.assertRaisesRegex(package.PackageError, "compatibility check failed"):
            package.command_package(args, self.repo, self.cache)
        self.assertFalse(output.exists())
        self.assertFalse(pathlib.Path(str(output) + ".manifest.json").exists())

class CacheLocationTests(unittest.TestCase):
    def test_default_and_explicit_cache_override(self) -> None:
        self.assertEqual(package.DEFAULT_CACHE, pathlib.Path(r"D:\GitHub\Focus-Points-ReleaseCache"))
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp).resolve()
            repo = root / "repo"
            override = root / "custom cache"
            args = package.build_parser().parse_args(["list", "--cache-dir", str(override)])
            self.assertEqual(package.cache_root_from_args(args.cache_dir, repo), override)
            with mock.patch.object(package, "DEFAULT_CACHE", root / "default cache"):
                self.assertEqual(package.cache_root_from_args(None, repo), root / "default cache")


class WorkflowEventValidationTests(unittest.TestCase):
    def make_client(self, event: str) -> package.GitHubClient:
        component = package.COMPONENTS["windows-focusmask"]
        run = {
            "repository": {"full_name": package.REPOSITORY},
            "head_repository": {"full_name": package.REPOSITORY},
            "head_branch": package.BRANCH,
            "path": component["workflow_path"] + "@refs/heads/" + package.BRANCH,
            "event": event,
            "status": "completed",
            "conclusion": "success",
            "head_sha": COMMIT,
        }

        def fake_get(path: str) -> dict:
            if path == "/actions/runs/12345":
                return run
            if path.startswith("/actions/runs/12345/artifacts?"):
                return {"artifacts": [{
                    "name": component["artifact_name"],
                    "id": 123,
                    "expired": False,
                    "size_in_bytes": 10,
                }]}
            if path.startswith("/contents/"):
                return {"type": "file", "sha": "b" * 40}
            raise AssertionError("Unexpected GitHub API path: " + path)

        client = package.GitHubClient("test-token")
        client.get = fake_get
        return client

    def test_push_and_workflow_dispatch_are_accepted_and_recorded(self) -> None:
        component = package.COMPONENTS["windows-focusmask"]
        for event in ("push", "workflow_dispatch"):
            with self.subTest(event=event):
                provenance = self.make_client(event).verify_run(component, "12345", "0" * 64)
                self.assertEqual(provenance["workflow_event"], event)
                self.assertEqual(provenance["build_commit"], COMMIT)

    def test_unsupported_event_is_rejected(self) -> None:
        component = package.COMPONENTS["windows-focusmask"]
        with self.assertRaisesRegex(package.PackageError, "unsupported event"):
            self.make_client("pull_request").verify_run(component, "12345", "0" * 64)


class InfrastructureTests(unittest.TestCase):
    def setUp(self):
        import json
        self.lock = json.loads((pathlib.Path(__file__).parent / "fixtures/synthetic-layout2.json").read_bytes())
        self.pins = self.lock["components"]
        self.im = self.pins["windows-imagemagick"]

    def test_m65a_signed_processor_approval(self):
        import json
        lock = json.loads((pathlib.Path(__file__).parent / "v4-mask.lock.json").read_bytes())
        pin = lock["components"]["macos-focusmask"]
        path = "focuspoints.lrplugin/FocusMaskResize.py"
        replacement = "d8ae67b84c4b044bc81e33968b65597f282b160f"
        blobs = {k: v for p in lock["components"].values() if p["source_kind"] == "actions"
                 for k, v in p["compatibility"].items()}
        blobs[path] = replacement
        with mock.patch.object(package, "git_blob_at_revision", side_effect=lambda r,c,p: blobs[p]):
            package.check_lock_inputs(None, COMMIT, lock, "combined")
            for field, value in (("configuration", "original"), ("distribution_sha256", "0"*64),
                                 ("platform", "windows-x86_64")):
                with self.subTest(field=field), mock.patch.dict(pin, {field: value}):
                    with self.assertRaisesRegex(package.PackageError, "Incompatible lock input"):
                        package.check_lock_inputs(None, COMMIT, lock, "macos")
            for mapping, name in ((blobs, path), (pin["compatibility"], path),
                                  (blobs, "focuspoints.lrplugin/build/macos-arm64/build.sh"),
                                  (pin["source"], "artifact_id")):
                with self.subTest(name=name), mock.patch.dict(mapping, {name: "0"*40}):
                    with self.assertRaises(package.PackageError):
                        package.check_lock_inputs(None, COMMIT, lock, "macos")
            with mock.patch.dict(lock["components"]["windows-focusmask"]["compatibility"],
                                 {path: pin["compatibility"][path]}):
                with self.assertRaisesRegex(package.PackageError, "windows-focusmask"):
                    package.check_lock_inputs(None, COMMIT, lock, "windows")

    def test_descriptors(self):
        import copy
        package.validate_descriptors(package.CATALOG)
        for field in ("destination", "source_kind", "files", "compatibility", "configurations"):
            bad = copy.deepcopy(package.CATALOG)
            bad["windows-exiftool"][field] = "../other"
            with self.assertRaises(package.PackageError):
                package.validate_descriptors(bad)

    def test_invalid_lock(self):
        import copy
        for field, value in (("layout", 3), ("schema", True), ("schema", 2)):
            with self.assertRaises(package.PackageError):
                package.validate_lock(dict(self.lock, **{field:value}))
        for field, value in (("transformations", []), ("configuration", "C"),
                             ("platform", "macos-perl"), ("payload_sha256", "bad")):
            bad = copy.deepcopy(self.lock)
            bad["components"]["windows-imagemagick"][field] = value
            with self.assertRaises(package.PackageError):
                package.validate_lock(bad)
        with self.assertRaises(package.PackageError):
            package._unique_json([("layout", 2), ("layout", 2)])
        self.pins["macos-exiftool"]["source"]["version"] = "13.69"
        with self.assertRaises(package.PackageError):
            package.validate_lock(self.lock)

    def test_targets_and_foreign_isolation(self):
        for target in package.TARGETS:
            def lookup(key, pin):
                if target != "combined" and not key.startswith(target + "-"):
                    raise PermissionError(key)
                return [self.pins[key]]
            plan = package.locked_plan(self.lock, target, lookup)
            self.assertEqual(len(plan), 6 if target == "combined" else 3)
        self.assertEqual(len(package.target_keys(layout=1)), 3)
        with self.assertRaises(package.PackageError):
            package.target_keys(layout=7)

    def test_missing_ambiguous_and_explicit(self):
        for count in (0, 2):
            with self.assertRaises(package.PackageError):
                package.locked_plan(self.lock, "windows", lambda k,p: [p]*count)
        with self.assertRaises(package.PackageError):
            package.locked_plan(self.lock, "combined", None, {"windows-focusmask":"1"})
        self.im["source"]["artifact_id"] = 1
        with self.assertRaises(package.PackageError):
            package.validate_lock(self.lock)

    def test_same_run_different_variant(self):
        import copy
        other = copy.deepcopy(self.lock)
        b = other["components"]["windows-imagemagick"]
        b.update(configuration="B", transformations=[], distribution_sha256=b["payload_sha256"])
        b["source"].update(variant="B", artifact_id=42, artifact_name="ImageMagick-windows-x86_64-B")
        package.validate_lock(other)
        with self.assertRaises(package.PackageError):
            package.locked_plan(self.lock, "windows", lambda k,p: [other["components"][k]])

    def test_committed_lock_and_input_check(self):
        import json
        with mock.patch.object(package, "resolve_git_commit", return_value=COMMIT), \
                mock.patch.object(package, "git_blob_at_revision", return_value="c"*40) as blob, \
                mock.patch.object(package.subprocess, "check_output", return_value=json.dumps(self.lock).encode()):
            lock = package.read_lock(None, "HEAD")
            package.check_lock_inputs(None, COMMIT, lock, "windows")
            self.assertFalse(any("macos" in call.args[-1] for call in blob.call_args_list))
            blob.return_value = "b"*40
            with self.assertRaises(package.PackageError):
                package.check_lock_inputs(None, COMMIT, lock, "macos")

    def test_historical_single_platform_rejected(self):
        for target in ("macos","windows"):
            with self.assertRaisesRegex(package.PackageError, "disabled"):
                package.command_package(argparse.Namespace(platform=target, windows_run_id="1",
                                                          macos_run_id="2", imagemagick_run_id="3"), None, None)
        plan = package.PackagePlan()
        plan.add("bin/test", "file", 0o644)
        with self.assertRaises(package.PackageError):
            plan.add("bin/Test", "file", 0o644)


class Build8Tests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.cache = pathlib.Path(temp.name).resolve()
        source = os.environ.get("FPV_BUILD8_ORIGINALS")
        self.source = pathlib.Path(source) if source else None

    def originals(self):
        if not self.source:
            self.skipTest("Set FPV_BUILD8_ORIGINALS to the directory of six original GitHub ZIPs")
        return self.source

    def target(self, variant):
        return self.cache / package.IM_ROOT / variant / package.IM_LEAF

    def test_pinned_ids(self):
        ids = [row["id"] for v in "BD" for row in package.build8_profile(v)["artifacts"]]
        self.assertEqual(len(set(ids)), 6)
        for v in ("D-system", "D-bundled", "C"):
            with self.assertRaises(package.PackageError):
                package.build8_profile(v)

    def test_unsafe_duplicate_and_missing_notice(self):
        for names in (["../x"], ["NUL"], ["a", "A"], ["magick.exe"]):
            data = io.BytesIO()
            with zipfile.ZipFile(data, "w") as archive:
                for name in names:
                    archive.writestr(name, b"fixture")
            expected = {"magick.exe","NOTICE.txt"} if names == ["magick.exe"] else {n.lower() for n in names}
            with self.assertRaises(package.PackageError):
                package.im_zip(data.getvalue(), expected)

    def test_digest_mismatch_and_cleanup(self):
        for pin in package.build8_profile("B")["artifacts"]:
            (self.cache/(pin["name"]+".zip")).write_bytes(b"corrupt")
        with self.assertRaisesRegex(package.PackageError, "GitHub artifact digest"):
            package.import_build8(self.cache, self.cache, "B")
        self.assertEqual(list(self.target("B").parent.iterdir()), [])

    def test_interrupted_import(self):
        with mock.patch.object(package, "im_read", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                package.import_build8(self.cache, self.cache, "D")
        self.assertEqual(list(self.target("D").parent.iterdir()), [])

    def test_conflict(self):
        self.target("B").mkdir(parents=True)
        with self.assertRaisesRegex(package.PackageError, "conflicting"):
            package.import_build8(self.cache, self.cache, "B")
        self.assertTrue(self.target("B").exists())

    def test_originals_and_offline_verification(self):
        for v in "BD":
            package.import_build8(self.cache, self.originals(), v)
            with self.assertRaises(package.PackageError):
                package.import_build8(self.cache, self.originals(), v)
        with mock.patch.object(package, "im_signature", side_effect=AssertionError), \
                mock.patch.object(package, "GitHubClient", side_effect=AssertionError):
            package.command_verify(argparse.Namespace(component=package.IM_KEY), None, self.cache)
        entry = self.target("D")
        (entry/"original.zip").write_bytes(b"tamper")
        with self.assertRaises(package.PackageError):
            package.verify_build8(entry, "D")

    def test_inner_digest_manifest_and_logs(self):
        source = self.originals()
        name = "ImageMagick-windows-x86_64-B"
        with zipfile.ZipFile(source/(name+".zip")) as z:
            inner = z.read(name+".zip")
        with zipfile.ZipFile(source/(name+"-logs.zip")) as z:
            logs = {n:z.read(n) for n in z.namelist()}
        manifest = logs["manifest-B.json"]
        profile = package.build8_profile("B")
        for changed, raw, evidence in [(inner+b"x", manifest, logs), (inner, b"{}", logs),
                                      (inner, manifest, dict(logs, extra=b"x"))]:
            with self.assertRaises(package.PackageError):
                package.im_validate("B", changed, raw, evidence, profile)
        with self.assertRaises(package.PackageError):
            package.im_validate("D", inner, manifest, logs, profile)
        with mock.patch.dict(package.CATALOG[package.IM_KEY], files=("bin/magick.exe",)):
            with self.assertRaises(package.PackageError):
                package.im_validate("B", inner, manifest, logs, profile)

    def test_failed_authenticode(self):
        with mock.patch.object(package, "im_signature", return_value=["invalid"]):
            with self.assertRaises(package.PackageError):
                package.import_build8(self.cache, self.originals(), "D")
        self.assertFalse(self.target("D").exists())


class LockedPackageTests(unittest.TestCase):
    def setUp(self):
        import json
        self.lock = json.loads(pathlib.Path(__file__).with_name("v4-mask.lock.json").read_bytes())
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name).resolve()

    def test_default_is_locked_for_all_targets(self):
        for target in package.TARGETS:
            args = package.build_parser().parse_args(["package", "--platform", target, "--source-revision", COMMIT,
                                                      "--output", str(self.root / "test.zip")])
            with mock.patch.object(package, "resolve_git_commit", return_value=COMMIT), \
                    mock.patch.object(package, "prepare_locked", side_effect=package.PackageError("selected")) as plan:
                with self.assertRaisesRegex(package.PackageError, "selected"):
                    package.command_package(args, self.root, self.root / "cache")
                self.assertEqual(plan.call_args.args[3], target)
            self.assertEqual(list(self.root.iterdir()), [])

    def test_legacy_rejects_active_source(self):
        args = package.build_parser().parse_args(["package", "--windows-run-id", "1", "--macos-run-id", "2",
                                                  "--imagemagick-run-id", "3"])
        with mock.patch.object(package, "resolve_git_commit", return_value=COMMIT), \
                mock.patch.object(package, "git_tree_records", return_value={"PlatformUtils.lua": {}}), \
                mock.patch.object(subprocess, "check_output", return_value=b"local activeLayout = 2"):
            with self.assertRaisesRegex(package.PackageError, "layout 2 source"):
                package.command_package(args, self.root, self.root / "cache")

    def test_explicit_revision_and_no_mixed_selection(self):
        for args in ([], ["--source-revision", COMMIT, "--windows-run-id", "123"]):
            parsed = package.build_parser().parse_args(["package", "--locked"] + args)
            with self.assertRaisesRegex(package.PackageError, "explicit"):
                package.command_package(parsed, None, None)

    def test_missing_component(self):
        key = "macos-imagemagick"
        with self.assertRaisesRegex(package.PackageError, "Missing"):
            package.locked_payload(self.root, key, self.lock["components"][key])

    def test_pin_mismatch(self):
        import copy
        key = "macos-focusmask"
        for field in ("archive_sha256", "attempt", "payload_sha256", "distribution_sha256"):
            bad = copy.deepcopy(self.lock)
            pin = bad["components"][key]
            obj = pin if field in pin else pin["source"]
            obj[field] = 1 if field == "attempt" else "0" * 64
            with self.subTest(field=field), self.assertRaises(package.PackageError):
                package.locked_plan(bad, "macos", lambda k, pin: [self.lock["components"][k]])

    def test_case_collision(self):
        plan = package.PackagePlan()
        plan.add("focuspoints.lrplugin/bin/ExifTool", "directory", 0o755, explicit=True)
        with self.assertRaises(package.PackageError):
            plan.add("focuspoints.lrplugin/bin/exiftool", "directory", 0o755, explicit=True)

    def test_staged_file_hash(self):
        item = dict(type="file", size=1, sha256=package.im_hash(b"a"))
        with self.assertRaises(package.PackageError):
            package.stage_member(self.root, package.PackagePlan(), "focuspoints.lrplugin/foo", item, b"b")

    def test_failed_validation_does_not_publish(self):
        with mock.patch.object(package, "validate_release_zip", side_effect=package.PackageError("CRC")):
            with self.assertRaisesRegex(package.PackageError, "CRC"):
                package.emit_package(self.root / "bad.zip", COMMIT, package.capture_package_timestamp(),
                                     package.PackagePlan(), {})
        self.assertEqual(list(self.root.iterdir()), [])

    def test_layout_guard_and_cleanup(self):
        def stage(repo, commit, root, plan):
            path = root / "focuspoints.lrplugin/PlatformUtils.lua"
            path.parent.mkdir()
            path.write_bytes(b"local activeLayout = 1")
        args = package.build_parser().parse_args(["package", "--locked", "--source-revision", COMMIT,
                                                  "--output", str(self.root / "bad.zip")])
        with mock.patch.object(package, "resolve_git_commit", return_value=COMMIT), \
                mock.patch.object(package, "read_lock", return_value=self.lock), \
                mock.patch.object(package, "check_lock_inputs"), mock.patch.object(package, "stage_common", stage):
            with self.assertRaisesRegex(package.PackageError, "layout 2"):
                package.command_package(args, self.root, self.root / "cache")
        self.assertEqual(list(self.root.iterdir()), [])

    @unittest.skipUnless(os.getenv("FPV_LAYOUT2_CACHE"), "requires qualified offline cache")
    def test_offline_projections_and_corrupt_copies(self):
        import shutil
        cache = pathlib.Path(os.environ["FPV_LAYOUT2_CACHE"]).resolve()
        def lookup(key, pin):
            verified, items, data = package.locked_payload(cache, key, pin)
            self.assertTrue(items)
            return [verified]
        for target in ("windows", "macos", "combined"):
            self.assertEqual(len(package.locked_plan(self.lock, target, lookup)), 6 if target == "combined" else 3)
        key = "macos-imagemagick"
        pin = self.lock["components"][key]
        src = pin["source"]
        rel = pathlib.Path("components", pin["family"], pin["platform"], src["run_id"] + "-" + src["commit"])
        dest = self.root / rel
        shutil.copytree(cache / rel, dest)
        if pin["configuration"] == "developer-id":
            signed = rel.parents[1] / "macos-arm64-signed" / pin["distribution_sha256"]
            shutil.copytree(cache / signed, self.root / signed)
        package.locked_payload(self.root, key, pin)
        for file in (dest / (src["artifact_name"] + ".zip"), next((dest / "payload").glob("*.tar.gz")),
                     dest / "manifest.json"):
            saved = file.read_bytes()
            file.write_bytes(saved + b"x")
            with self.subTest(file=file.name), self.assertRaises(package.PackageError):
                package.locked_payload(self.root, key, pin)
            file.write_bytes(saved)



if __name__ == "__main__":
    unittest.main()
