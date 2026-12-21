#!/usr/bin/env python3
"""Import, list, and verify Focus-Points V4 Mask build artifacts."""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import io
import json
import os
import posixpath
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile
import tarfile
from pathlib import Path, PurePosixPath


REPOSITORY = "capricorn8/Focus-Points"
BRANCH = "v4_mask"
SCHEMA_VERSION = 2
DEFAULT_CACHE = Path(r"D:\GitHub\Focus-Points-ReleaseCache")
SUPPORTED_WORKFLOW_EVENTS = ("push", "workflow_dispatch")
MAX_ARCHIVE_MEMBERS = 250_000
MAX_TOTAL_UNCOMPRESSED = 80 * 1024**3
SHA_RE = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$", re.IGNORECASE)

# Keep this table synchronized with the component build-input lists in
# .github/workflows/package-focuspoints-v4-mask.yml.
COMPONENTS = {
    "windows-focusmask": {
        "component_id": "focusmask-windows-x86_64",
        "cache_path": Path("FocusMaskProcessor/windows-x86_64"),
        "artifact_name": "FocusMaskProcessor-windows-x86_64-windows2022",
        "workflow_path": ".github/workflows/build-focusmask-windows-x86_64.yml",
        "payload_name": None,
        "payload_format": "directory",
        "inputs": (
            "focuspoints.lrplugin/FocusMaskResize.py",
            "focuspoints.lrplugin/build/windows-x86_64/build.ps1",
            "focuspoints.lrplugin/build/windows-x86_64/requirements.lock",
            ".github/workflows/build-focusmask-windows-x86_64.yml",
            "focuspoints.lrplugin/assets/imgs/corner/red/normal_fat_0.png",
            "focuspoints.lrplugin/assets/imgs/corner/blue/normal_90.png",
            "focuspoints.lrplugin/assets/imgs/center/green/normal.png",
            "focuspoints.lrplugin/assets/imgs/corner/yellow/normal_270.png",
            "focuspoints.lrplugin/assets/imgs/corner/grey/normal_0.png",
        ),
        "required": (
            "FocusMaskProcessor.exe",
            "_internal",
        ),
    },
    "macos-focusmask": {
        "component_id": "focusmask-macos-arm64",
        "cache_path": Path("FocusMaskProcessor/macos-arm64"),
        "artifact_name": "FocusMaskProcessor-macos-arm64-macos15",
        "workflow_path": ".github/workflows/build-focusmask-macos-arm64.yml",
        "payload_name": "FocusMaskProcessor-macos-arm64.tar.gz",
        "payload_format": "tar.gz",
        "inputs": (
            "focuspoints.lrplugin/FocusMaskResize.py",
            "focuspoints.lrplugin/build/macos-arm64/build.sh",
            "focuspoints.lrplugin/build/macos-arm64/requirements.lock",
            ".github/workflows/build-focusmask-macos-arm64.yml",
            "focuspoints.lrplugin/assets/imgs/corner/red/normal_fat_0.png",
            "focuspoints.lrplugin/assets/imgs/corner/blue/normal_90.png",
            "focuspoints.lrplugin/assets/imgs/center/green/normal.png",
            "focuspoints.lrplugin/assets/imgs/corner/yellow/normal_270.png",
            "focuspoints.lrplugin/assets/imgs/corner/grey/normal_0.png",
        ),
        "required": (
            "macos-arm64/FocusMaskProcessor",
            "macos-arm64/_internal",
        ),
    },
    "macos-imagemagick": {
        "component_id": "imagemagick-macos-arm64",
        "cache_path": Path("ImageMagick/macos-arm64"),
        "artifact_name": "ImageMagick-macos-arm64-macos15",
        "workflow_path": ".github/workflows/build-imagemagick-macos-arm64.yml",
        "payload_name": "ImageMagick-macos-arm64.tar.gz",
        "payload_format": "tar.gz",
        "inputs": (
            "focuspoints.lrplugin/build/imagemagick-macos-arm64/build.sh",
            ".github/workflows/build-imagemagick-macos-arm64.yml",
        ),
        "required": (
            "macos-arm64/bin/magick",
            "macos-arm64/etc/ImageMagick-7",
            "macos-arm64/etc/ImageMagick-7/policy.xml",
            "macos-arm64/share/ImageMagick-7",
            "macos-arm64/share/ImageMagick-7/configure.xml",
            "macos-arm64/LICENSE-ImageMagick",
            "macos-arm64/LICENSE-libjpeg-turbo.md",
            "macos-arm64/README.ijg",
            "macos-arm64/NOTICE.txt",
        ),
    },
}


class PackageError(Exception):
    pass


def fail(message: str) -> None:
    raise PackageError(message)


# Layout 1 keeps the Git payloads. Only these three descriptors are importable.
TARGETS = ("combined", "windows", "macos")
LOCK_PATH = "tools/v4-mask.lock.json"


def descriptor(family, platform, source, fmt, required, directories, configurations):
    host = platform.split("-")[0]
    return dict(family=family, platform=platform, host=host, source_kind=source,
                component_id=family.lower() + "-" + platform,
                destination=f"bin/{family}/{platform}", payload_format=fmt,
                files=tuple(required), directories=tuple(directories),
                integrity="archive-and-tree-sha256",
                compatibility="git-inputs" if source == "actions" else "upstream-version",
                configurations=configurations)


def component_catalog():
    catalog = {}
    for key, old in COMPONENTS.items():
        family, platform = old["cache_path"].parts
        prefix = platform + "/" if platform == "macos-arm64" else ""
        required = [name.removeprefix(prefix) for name in old["required"]]
        dirs = [name for name in required if name == "_internal" or name.endswith("ImageMagick-7")]
        spec = descriptor(family, platform, "actions", old["payload_format"],
                          [x for x in required if x not in dirs], dirs, {"original": ()})
        if key in ("macos-focusmask", "macos-imagemagick"):
            spec["configurations"]["developer-id"] = ("select:developer-id-tar",)
        spec.update(old)
        catalog[key] = spec
    catalog["windows-imagemagick"] = descriptor(
        "ImageMagick", "windows-x86_64", "actions", "nested-zip",
        ("bin/magick.exe", "bin/sRGB.icc", "LICENSE-ImageMagick.md", "LICENSE-libjpeg-turbo.md",
         "NOTICE.txt", "README.ijg") + tuple("bin/" + name + ".xml" for name in
         "colors configure delegates english locale log mime policy thresholds type".split()),
        ("bin",), {"D-system": ("omit:bin/vcomp140.dll",), "D-bundled": (), "B": ()})
    catalog["windows-imagemagick"].update(
        artifact_name="ImageMagick-windows-x86_64-{variant}",
        workflow_path=".github/workflows/build-imagemagick-windows-x86_64.yml",
        inputs=("focuspoints.lrplugin/build/imagemagick-windows-x86_64/build.ps1",
                ".github/workflows/build-imagemagick-windows-x86_64.yml"))
    catalog["windows-exiftool"] = descriptor(
        "ExifTool", "windows-x86_64", "upstream", "zip",
        ("exiftool.exe", "exiftool_files/exiftool.pl", "exiftool_files/perl.exe",
         "README.txt", "exiftool_files/LICENSE",
         "exiftool_files/Licenses_Strawberry_Perl.zip", "exiftool_files/lib/Image/ExifTool.pm"),
        ("exiftool_files", "exiftool_files/lib"), {"upstream": ("rename-launcher",)})
    catalog["macos-exiftool"] = descriptor(
        "ExifTool", "macos-perl", "upstream", "tar.gz",
        ("exiftool", "lib/Image/ExifTool.pm", "README"), ("lib",), {"upstream": ("perl-subtree",)})
    return catalog


CATALOG = component_catalog()


def validate_descriptors(specs):
    # Closed registry. New identities or policies require a reviewed schema change.
    canonical = component_catalog()
    if not isinstance(specs, dict) or set(specs) != set(canonical):
        fail("Incomplete or unknown descriptor set")
    destinations = set()
    for key, spec in specs.items():
        if spec != canonical[key]:
            fail(f"Invalid component descriptor: {key}")
        destination = validate_rel_path(spec["destination"]).casefold()
        if any(destination == d or destination.startswith(d + "/") or
               d.startswith(destination + "/") for d in destinations):
            fail("Component destination collision")
        destinations.add(destination)
        seen = set()
        for path in spec["files"] + spec["directories"]:
            name = validate_rel_path(path).casefold()
            if name in seen:
                fail(f"Duplicate descriptor path: {name}")
            seen.add(name)


def target_keys(platform="combined", layout=2):
    if platform not in TARGETS or type(layout) is not int or layout not in (1, 2):
        fail("Unsupported target or layout")
    validate_descriptors(CATALOG)
    return tuple(k for k, spec in CATALOG.items()
                 if (layout == 2 or k in COMPONENTS) and
                 (platform == "combined" or spec["host"] == platform))


def _unique_json(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            fail(f"Duplicate lock field: {key}")
        result[key] = value
    return result


def _fields(value, expected):
    if not isinstance(value, dict) or set(value) != set(expected):
        fail(f"Expected exactly these lock fields: {sorted(expected)}")


def _digest(value):
    if not isinstance(value, str) or not re.fullmatch("[0-9a-f]{64}", value):
        fail("Invalid SHA-256 pin")


def exiftool_names(version, windows):
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]{1,3}\.[0-9]{2}", version):
        fail("Expected an exact ExifTool version such as 13.66")
    root = f"exiftool-{version}_64" if windows else f"Image-ExifTool-{version}"
    return root, root + (".zip" if windows else ".tar.gz"), f"checksums-{version}.txt"


def validate_lock(lock):
    _fields(lock, ("schema", "layout", "components"))
    if (type(lock["schema"]) is not int or lock["schema"] != 1 or
            type(lock["layout"]) is not int or lock["layout"] != 2):
        fail("Unsupported lock schema or layout")
    pins = lock["components"]
    _fields(pins, target_keys())
    artifacts = set()
    for key, pin in pins.items():
        spec = CATALOG[key]
        _fields(pin, ("family", "platform", "component_id", "source_kind", "source",
                      "payload_sha256", "distribution_sha256", "configuration",
                      "transformations", "compatibility"))
        for field in ("family", "platform", "component_id", "source_kind"):
            if pin[field] != spec[field]:
                fail(f"Identity conflict for {key}: {field}")
        config = pin["configuration"]
        policy = "upstream" if spec["source_kind"] == "upstream" else config
        if (not isinstance(config, str) or policy not in spec["configurations"] or
                pin["transformations"] != list(spec["configurations"][policy])):
            fail(f"Invalid configuration or transformations for {key}")
        for field in ("payload_sha256", "distribution_sha256"):
            _digest(pin[field])
        if not pin["transformations"] and pin["payload_sha256"] != pin["distribution_sha256"]:
            fail(f"Unexplained payload change for {key}")
        src = pin["source"]
        if spec["source_kind"] == "upstream":
            fields = ["version", "archive_sha256", "filename"]
            if "manifest_sha256" in src:
                fields.append("manifest_sha256")
                _digest(src["manifest_sha256"])
                if pin["payload_sha256"] != src["archive_sha256"]:
                    fail("Upstream payload must be the original archive")
            elif config != "13.66":  # P4.3.3 only, immutable ADMISSION receipts below
                fail("Missing upstream manifest digest")
            _fields(src, fields)
            _digest(src["archive_sha256"])
            _, expected, _ = exiftool_names(config, spec["host"] == "windows")
            if src["version"] != config or src["filename"] != expected or pin["compatibility"] != config:
                fail(f"Upstream version conflict for {key}")
            continue
        _fields(src, ("run_id", "attempt", "artifact_id", "artifact_name", "commit",
                      "variant", "archive_sha256"))
        _digest(src["archive_sha256"])
        variant = config[0] if key == "windows-imagemagick" else None
        if (src["variant"] != variant or src["artifact_name"] != spec["artifact_name"].format(variant=variant)
                or not isinstance(src["commit"], str) or not SHA_RE.fullmatch(src["commit"])
                or not isinstance(src["run_id"], str) or not re.fullmatch("[1-9][0-9]*", src["run_id"])
                or any(type(src[f]) is not int or src[f] <= 0 for f in ("attempt", "artifact_id"))
                or src["artifact_id"] in artifacts):
            fail(f"Invalid or ambiguous Actions identity for {key}")
        artifacts.add(src["artifact_id"])
        _fields(pin["compatibility"], spec["inputs"])
        if any(not isinstance(v, str) or not SHA_RE.fullmatch(v) for v in pin["compatibility"].values()):
            fail(f"Invalid input blob for {key}")
    if pins["windows-exiftool"]["configuration"] != pins["macos-exiftool"]["configuration"]:
        fail("Mixed ExifTool releases")
    return lock


def read_lock(repo_root, revision):
    commit = resolve_git_commit(repo_root, revision)
    blob = git_blob_at_revision(repo_root, commit, LOCK_PATH)
    try:
        raw = subprocess.check_output(["git", "cat-file", "blob", blob], cwd=repo_root)
        return validate_lock(json.loads(raw, object_pairs_hook=_unique_json))
    except (ValueError, subprocess.CalledProcessError) as exc:
        fail(f"Cannot read component lock: {exc}")


def approved_m65a_input(key, component_id, artifact_id, path, original, current):
    # M6.5a: only Windows sends the new single-color command. See Component-Infrastructure.md.
    return (key == "macos-focusmask" and component_id == "focusmask-macos-arm64"
            and artifact_id == 17024150755
            and path == "focuspoints.lrplugin/FocusMaskResize.py"
            and original == "ad2b707c492eae5b111abd11c15dde437fb48a88"
            and current == "d8ae67b84c4b044bc81e33968b65597f282b160f")


def check_lock_inputs(repo_root, commit, lock, platform):
    for key in target_keys(platform):
        pin = lock["components"][key]
        if pin["source_kind"] == "actions":
            for path, expected in pin["compatibility"].items():
                current = git_blob_at_revision(repo_root, commit, path)
                if current == expected:
                    continue
                if (pin["platform"] == "macos-arm64" and pin["configuration"] == "developer-id"
                        and pin["distribution_sha256"] == "e5efdd03552fab005b70be5751a958bab568e38f0c7cae5ef11e7474cadbfd95"
                        and approved_m65a_input(key, pin["component_id"], pin["source"]["artifact_id"],
                                                path, expected, current)):
                    print(f"M6.5a approved {key}: {path} {expected} -> {current}")
                else:
                    fail(f"Incompatible lock input for {key}: {path}")


def baseline_files(repo_root):
    """Return the complete historical comparison tree without consulting the checkout."""
    pin = json.loads(Path(__file__).with_name("imagemagick-baseline.json").read_bytes(),
                     object_pairs_hook=_unique_json)
    root = "focuspoints.lrplugin/bin/ImageMagick"
    if pin["root"] != root or pin["commit"] != "44f40b61ec9eaae1fb301c02ce3a849f7dd3c74c":
        fail("Unexpected ImageMagick baseline")
    records = subprocess.check_output(
        ["git", "ls-tree", "-r", pin["commit"], "--", root], cwd=repo_root).decode().splitlines()
    result = {}
    for row in records:
        meta, path = row.split("\t", 1)
        mode, kind, oid = meta.split()
        name = path.removeprefix(root + "/")
        if kind != "blob" or "/" in name or name in result or name not in pin["files"]:
            fail(f"Unexpected baseline member: {path}")
        data = subprocess.check_output(["git", "cat-file", "blob", oid], cwd=repo_root)
        if pin["files"][name] != dict(mode=mode, blob=oid, bytes=len(data),
                                      sha256=hashlib.sha256(data).hexdigest()):
            fail(f"Baseline mismatch: {path}")
        result[name] = data
    if len(result) != 16 or set(result) != set(pin["files"]) or "magick.exe" not in result:
        fail("Incomplete historical baseline")
    return result


def locked_plan(lock, platform, lookup, explicit=None):
    """lookup(key, pin) yields verified candidate pins. No foreign cache scans."""
    if explicit:
        fail("Explicit run IDs cannot be mixed with a component lock")
    pins = validate_lock(lock)["components"]
    plan = {}
    for key in target_keys(platform):
        pin = pins[key]
        matches = [item for item in lookup(key, pin) if canonical_json_bytes(item) == canonical_json_bytes(pin)]
        if len(matches) != 1:
            fail(f"Missing or ambiguous verified component: {key}")
        plan[CATALOG[key]["destination"]] = matches[0]
    return plan


def canonical_json_bytes(value) -> bytes:
    return json.dumps(value, sort_keys=True, ensure_ascii=False,
                      separators=(",", ":")).encode("utf-8")


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def sha256_stream(stream, destination=None) -> tuple[str, int]:
    digest = hashlib.sha256()
    total = 0
    while True:
        block = stream.read(1024 * 1024)
        if not block:
            break
        total += len(block)
        digest.update(block)
        if destination is not None:
            destination.write(block)
    return digest.hexdigest(), total


def tree_digest(inventory: list[dict]) -> str:
    canonical = []
    for item in sorted(inventory, key=lambda entry: entry["path"]):
        canonical.append({key: item[key] for key in (
            "path", "type", "size", "sha256", "target"
        ) if key in item})
    return hashlib.sha256(canonical_json_bytes(canonical)).hexdigest()


def validate_rel_path(name: str, *, allow_directory_suffix: bool = True) -> str:
    if not name or "\x00" in name or "\\" in name:
        fail("Unsafe archive path: {!r}".format(name))
    raw = name[:-1] if allow_directory_suffix and name.endswith("/") else name
    path = PurePosixPath(raw)
    if path.is_absolute() or not path.parts:
        fail("Archive path must be relative: {!r}".format(name))
    if any(part in ("", ".", "..") for part in path.parts):
        fail("Archive path contains traversal or dot components: {!r}".format(name))
    if re.match(r"^[A-Za-z]:", raw):
        fail("Archive path has a drive prefix: {!r}".format(name))
    normalized = "/".join(path.parts)
    if normalized != raw:
        fail("Archive path is not normalized: {!r}".format(name))
    return normalized


def validate_link_target(member_path: str, target: str, *, hardlink: bool = False) -> str:
    if not target or "\x00" in target or "\\" in target:
        fail("Unsafe archive link target {!r} at {}".format(target, member_path))
    target_path = PurePosixPath(target)
    if target_path.is_absolute() or re.match(r"^[A-Za-z]:", target):
        fail("Absolute archive link target {!r} at {}".format(target, member_path))
    if hardlink:
        base = ""
    else:
        base = posixpath.dirname(member_path)
    resolved = posixpath.normpath(posixpath.join(base, target))
    if (resolved in ("", ".") or resolved != "macos-arm64"
            and not resolved.startswith("macos-arm64/")):
        fail("Archive link escapes its component at {} -> {}".format(member_path, target))
    return resolved


def cache_root_from_args(value: str | None, repo_root: Path) -> Path:
    path = Path(value).expanduser() if value else DEFAULT_CACHE
    path = path.resolve()
    repo_root = repo_root.resolve()
    plugin_root = repo_root / "focuspoints.lrplugin"
    for protected in (repo_root, plugin_root):
        try:
            path.relative_to(protected)
            fail("Cache must be outside the repository and plugin directories: {}".format(path))
        except ValueError:
            pass
        try:
            protected.relative_to(path)
            fail("Cache must not be a parent of the repository or plugin: {}".format(path))
        except ValueError:
            pass
    return path


def repo_root_for_script() -> Path:
    root = Path(__file__).resolve().parent.parent
    try:
        result = subprocess.run(
            ["git", "rev-parse", "--show-toplevel"], cwd=root,
            check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True,
        )
    except (OSError, subprocess.CalledProcessError) as error:
        fail("Unable to locate the local Git repository: {}".format(error))
    detected = Path(result.stdout.strip()).resolve()
    if os.path.normcase(str(detected)) != os.path.normcase(str(root)):
        fail("Script is not located at the repository's tools/ directory: {}".format(root))
    return root


def get_github_token() -> str:
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        return token.strip()
    try:
        result = subprocess.run(
            ["gh", "auth", "token"], check=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            timeout=10,
        )
        token = result.stdout.strip()
        if token:
            return token
    except FileNotFoundError:
        pass
    except subprocess.SubprocessError as error:
        fail("GitHub CLI authentication failed: {}".format(error))
    fail("Authenticated GitHub metadata is required to verify artifact provenance. "
         "Set GH_TOKEN/GITHUB_TOKEN or run 'gh auth login'; no component was imported.")


class GitHubClient:
    def __init__(self, token: str):
        self.api_root = "https://api.github.com/repos/" + REPOSITORY
        self.token = token

    def get(self, path: str):
        request = urllib.request.Request(
            self.api_root + path,
            headers={
                "Accept": "application/vnd.github+json",
                "Authorization": "Bearer " + self.token,
                "X-GitHub-Api-Version": "2022-11-28",
                "User-Agent": "Focus-Points-local-release-importer",
            },
        )
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            if error.code in (401, 403):
                fail("GitHub denied authenticated metadata access (HTTP {}). Check token scopes and repository access."
                     .format(error.code))
            if error.code == 404:
                fail("GitHub metadata was not found (HTTP 404): {}. Check the run ID and artifact retention.".format(path))
            fail("GitHub API request failed (HTTP {}): {}".format(error.code, path))
        except Exception as error:
            fail("Unable to retrieve authenticated GitHub metadata for {}: {}".format(path, error))

    def verify_run(self, component: dict, run_id: str, downloaded_artifact_sha: str):
        run = self.get("/actions/runs/" + urllib.parse.quote(run_id, safe=""))
        run_repository = (run.get("repository") or {}).get("full_name", "")
        head_repository = (run.get("head_repository") or {}).get("full_name", "")
        if run_repository.casefold() != REPOSITORY.casefold() or head_repository.casefold() != REPOSITORY.casefold():
            fail("Run {} does not originate from {} (run repository={!r}, head repository={!r}).".format(
                run_id, REPOSITORY, run_repository, head_repository))
        if run.get("head_branch") != BRANCH:
            fail("Run {} targets branch {!r}; expected {}.".format(run_id, run.get("head_branch"), BRANCH))
        actual_workflow = (run.get("path") or "").split("@", 1)[0]
        if actual_workflow != component["workflow_path"]:
            fail("Run {} used workflow {!r}; expected {!r}.".format(
                run_id, actual_workflow, component["workflow_path"]))
        workflow_event = run.get("event")
        if workflow_event not in SUPPORTED_WORKFLOW_EVENTS:
            fail("Run {} used unsupported event {!r}; expected push or workflow_dispatch."
                 .format(run_id, workflow_event))
        if run.get("status") != "completed" or run.get("conclusion") != "success":
            fail("Run {} did not complete successfully (status={}, conclusion={}).".format(
                run_id, run.get("status"), run.get("conclusion")))
        commit = run.get("head_sha", "")
        if not SHA_RE.fullmatch(commit):
            fail("Run {} has an invalid or missing build commit SHA.".format(run_id))

        query = urllib.parse.urlencode({"name": component["artifact_name"], "per_page": 100})
        response = self.get("/actions/runs/{}/artifacts?{}".format(run_id, query))
        matches = [item for item in response.get("artifacts", [])
                   if item.get("name") == component["artifact_name"]]
        if len(matches) != 1:
            fail("Run {} must contain exactly one artifact named {!r}.".format(
                run_id, component["artifact_name"]))
        artifact = matches[0]
        if artifact.get("expired") or not artifact.get("size_in_bytes", 0):
            fail("Artifact {!r} from run {} is expired or empty.".format(component["artifact_name"], run_id))

        remote_digest = artifact.get("digest")
        digest_match = None
        if isinstance(remote_digest, str) and remote_digest.startswith("sha256:"):
            expected = remote_digest.split(":", 1)[1].lower()
            digest_match = expected == downloaded_artifact_sha.lower()
            if not digest_match:
                fail("Downloaded artifact ZIP SHA-256 does not match GitHub's artifact digest for run {}. "
                     "Downloaded {}, GitHub reports {}.".format(run_id, downloaded_artifact_sha, remote_digest))

        blobs = {}
        for path in component["inputs"]:
            encoded_path = urllib.parse.quote(path, safe="/")
            encoded_commit = urllib.parse.quote(commit, safe="")
            content = self.get("/contents/{}?ref={}".format(encoded_path, encoded_commit))
            blob = content.get("sha")
            if content.get("type") != "file" or not isinstance(blob, str) or not SHA_RE.fullmatch(blob):
                fail("Cannot verify build input {!r} at build commit {}.".format(path, commit))
            blobs[path] = blob.lower()

        return {
            "repository": REPOSITORY,
            "workflow_path": component["workflow_path"],
            "workflow_event": workflow_event,
            "branch": BRANCH,
            "run_id": run_id,
            "build_commit": commit.lower(),
            "artifact_name": component["artifact_name"],
            "artifact_id": artifact.get("id"),
            "artifact_api_digest": remote_digest,
            "artifact_api_digest_matches_download": digest_match,
            "input_blobs": blobs,
        }


def validate_zip_member_name(name: str) -> str:
    if name.endswith("/"):
        normalized = validate_rel_path(name, allow_directory_suffix=True)
    else:
        normalized = validate_rel_path(name, allow_directory_suffix=False)
    return normalized


def validate_windows_zip_member_name(name: str) -> str:
    """Reject names that are unsafe or ambiguous on a Windows cache filesystem."""
    normalized = validate_zip_member_name(name)
    reserved = {"CON", "PRN", "AUX", "NUL"}
    reserved.update(f"COM{i}" for i in range(1, 10))
    reserved.update(f"LPT{i}" for i in range(1, 10))
    for part in PurePosixPath(normalized).parts:
        if any(char in part for char in '<>:"|?*') or part.endswith((" ", ".")):
            fail(f"Windows artifact contains a non-portable path component: {name!r}")
        if part.split(".", 1)[0].upper() in reserved:
            fail(f"Windows artifact contains a reserved Windows filename: {name!r}")
    return normalized


def windows_artifact_inventory(zip_path: Path) -> list[dict]:
    try:
        archive = zipfile.ZipFile(zip_path, "r")
    except (OSError, zipfile.BadZipFile) as error:
        fail("Unable to read downloaded Windows artifact ZIP: {}".format(error))
    with archive:
        entries = {}
        case_keys = set()
        files = [entry for entry in archive.infolist() if not entry.is_dir()]
        dirs = [entry for entry in archive.infolist() if entry.is_dir()]
        if len(archive.infolist()) > MAX_ARCHIVE_MEMBERS:
            fail("Windows artifact contains too many entries.")
        total_size = sum(entry.file_size for entry in files)
        if total_size > MAX_TOTAL_UNCOMPRESSED:
            fail("Windows artifact expands beyond the safety size limit.")
        for info in archive.infolist():
            name = validate_windows_zip_member_name(info.filename)
            if name in entries:
                fail("Duplicate path in Windows artifact ZIP: {}".format(name))
            case_key = name.casefold()
            if case_key in case_keys:
                fail("Case-insensitive path collision in Windows artifact ZIP: {}".format(name))
            case_keys.add(case_key)
            unix_mode = (info.external_attr >> 16) & 0xFFFF if info.create_system == 3 else 0
            file_type = stat.S_IFMT(unix_mode)
            if file_type not in (0, stat.S_IFDIR, stat.S_IFREG):
                fail("Unexpected special entry in Windows artifact ZIP: {}".format(name))
            is_dir = info.is_dir() or file_type == stat.S_IFDIR
            if is_dir and not info.is_dir():
                fail("Directory entry lacks a directory name marker: {}".format(name))
            entries[name] = {
                "path": name,
                "type": "directory" if is_dir else "file",
                "mode": unix_mode & 0o777 if unix_mode else None,
                "size": 0 if is_dir else info.file_size,
                "sha256": None,
                "target": None,
            }
        # GitHub artifact ZIPs may omit explicit directory entries. Add those
        # implied by file paths so the extracted tree and cached inventory are
        # still complete and the expected _internal/ directory is verifiable.
        for name in list(entries):
            parts = name.split("/")
            for index in range(1, len(parts)):
                parent = "/".join(parts[:index])
                if parent not in entries:
                    entries[parent] = {
                        "path": parent, "type": "directory", "mode": None,
                        "size": 0, "sha256": None, "target": None,
                    }
                elif entries[parent]["type"] != "directory":
                    fail("Windows artifact path is nested beneath a non-directory: {}".format(name))
        root_items = {name.split("/", 1)[0] for name in entries}
        if root_items != {"FocusMaskProcessor.exe", "_internal"}:
            fail("Windows artifact must contain only FocusMaskProcessor.exe and _internal/ at its root; found {}."
                 .format(sorted(root_items)))
        if "FocusMaskProcessor.exe" not in entries or entries["FocusMaskProcessor.exe"]["type"] != "file":
            fail("Windows artifact is missing a regular FocusMaskProcessor.exe.")
        if "_internal" not in entries or entries["_internal"]["type"] != "directory":
            fail("Windows artifact is missing its _internal directory entry.")
        internal_files = [name for name, item in entries.items()
                          if name.startswith("_internal/") and item["type"] == "file"]
        if not internal_files:
            fail("Windows artifact _internal directory is empty.")
        for name, item in entries.items():
            parts = name.split("/")
            for index in range(1, len(parts)):
                parent = "/".join(parts[:index])
                if parent in entries and entries[parent]["type"] != "directory":
                    fail("Windows artifact path is nested beneath a non-directory: {}".format(name))
        inventory = []
        for name in sorted(entries):
            item = entries[name]
            if item["type"] == "file":
                info = archive.getinfo(name)
                with archive.open(info, "r") as stream:
                    digest, size = sha256_stream(stream)
                if size != info.file_size:
                    fail("Unexpected uncompressed size for Windows artifact entry {}.".format(name))
                item["sha256"] = digest
            inventory.append(item)
        return inventory


def extract_windows_artifact(zip_path: Path, destination: Path, expected_inventory: list[dict]) -> None:
    by_name = {item["path"]: item for item in expected_inventory}
    with zipfile.ZipFile(zip_path, "r") as archive:
        for info in archive.infolist():
            name = validate_windows_zip_member_name(info.filename)
            target = destination.joinpath(*PurePosixPath(name).parts)
            item = by_name[name]
            if item["type"] == "directory":
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            digest = hashlib.sha256()
            total = 0
            with archive.open(info, "r") as source, target.open("xb") as output:
                while True:
                    block = source.read(1024 * 1024)
                    if not block:
                        break
                    total += len(block)
                    digest.update(block)
                    output.write(block)
            if total != item["size"] or digest.hexdigest() != item["sha256"]:
                fail("Windows artifact entry changed while extracting: {}".format(name))


def inspect_macos_tar(tar_path: Path, component: dict) -> list[dict]:
    try:
        archive = tarfile.open(tar_path, "r:gz")
    except (OSError, tarfile.TarError) as error:
        fail("Unable to inspect macOS component tar archive: {}".format(error))
    with archive:
        members = archive.getmembers()
        if not members:
            fail("macOS component tar archive is empty.")
        if len(members) > MAX_ARCHIVE_MEMBERS:
            fail("macOS component tar archive contains too many entries.")
        entries = {}
        case_keys = set()
        total_uncompressed = 0
        for member in members:
            name = validate_rel_path(member.name, allow_directory_suffix=True)
            if name in entries:
                fail("Duplicate path in macOS component tar archive: {}".format(name))
            folded = name.casefold()
            if folded in case_keys:
                fail("Case-insensitive path collision in macOS tar archive: {}".format(name))
            case_keys.add(folded)
            mode = member.mode & 0o7777
            if mode & 0o7000:
                fail("Unsafe special permission bits in tar member {}.".format(name))
            if member.isdir():
                kind = "directory"
            elif member.isfile():
                kind = "file"
                total_uncompressed += member.size
            elif member.issym():
                kind = "symlink"
            elif member.islnk():
                kind = "hardlink"
            else:
                fail("Unsupported special tar member type at {}.".format(name))
            entries[name] = {
                "path": name,
                "type": kind,
                "mode": mode,
                "size": member.size if kind == "file" else 0,
                "sha256": None,
                "target": member.linkname if kind in ("symlink", "hardlink") else None,
                "_member": member,
            }
        if total_uncompressed > MAX_TOTAL_UNCOMPRESSED:
            fail("macOS component tar expands beyond the safety size limit.")

        roots = {name.split("/", 1)[0] for name in entries}
        if roots != {"macos-arm64"}:
            fail("macOS tar must contain only a macos-arm64/ root; found {}.".format(sorted(roots)))
        root_entry = entries.get("macos-arm64")
        if root_entry is None or root_entry["type"] != "directory":
            fail("macOS tar is missing the macos-arm64 directory entry.")

        for name, item in entries.items():
            parts = name.split("/")
            for index in range(1, len(parts)):
                parent = "/".join(parts[:index])
                if parent in entries and entries[parent]["type"] != "directory":
                    fail("Tar member is nested beneath a non-directory entry: {}".format(name))
            if item["type"] == "symlink":
                item["_resolved_target"] = validate_link_target(name, item["target"])
            elif item["type"] == "hardlink":
                item["_resolved_target"] = validate_link_target(name, item["target"], hardlink=True)

        implicit_directories = set()
        for name in entries:
            parts = name.split("/")
            implicit_directories.update("/".join(parts[:index]) for index in range(1, len(parts)))

        def resolve_archive_path(path, active_links=None):
            """Resolve archive path components, following symlinks without extraction."""
            active_links = set() if active_links is None else set(active_links)
            pending = path.split("/")
            resolved = []
            while pending:
                part = pending.pop(0)
                if part in ("", "."):
                    continue
                if part == "..":
                    if not resolved:
                        fail("Link path escapes the macos-arm64 component: {}.".format(path))
                    resolved.pop()
                    continue

                candidate = "/".join(resolved + [part])
                item = entries.get(candidate)
                if item is None:
                    if candidate not in implicit_directories:
                        fail("Link target does not exist in macOS tar archive: {}.".format(candidate))
                    item_type = "directory"
                else:
                    item_type = item["type"]

                if item_type in ("symlink", "hardlink"):
                    if candidate in active_links:
                        fail("Cyclic link in macOS tar archive at {}.".format(candidate))
                    if item_type == "hardlink" and pending:
                        fail("Hard link is used as a directory in macOS tar archive: {}.".format(candidate))
                    active_links.add(candidate)
                    pending = item["_resolved_target"].split("/") + pending
                    resolved = []
                    continue

                if pending and item_type != "directory":
                    fail("Link path continues through a non-directory member: {}.".format(candidate))
                resolved.append(part)

            resolved_path = "/".join(resolved)
            terminal = entries.get(resolved_path)
            if terminal is None and resolved_path not in implicit_directories:
                fail("Link target does not exist in macOS tar archive: {}.".format(resolved_path))
            return resolved_path, terminal["type"] if terminal is not None else "directory"

        for name, item in entries.items():
            if item["type"] in ("symlink", "hardlink"):
                resolved_path, target_type = resolve_archive_path(name)
                if item["type"] == "hardlink":
                    if target_type != "file":
                        fail("Hard link does not resolve to a regular file: {}.".format(name))
                    item["_hardlink_file"] = resolved_path

        # Hash file bytes without materializing any macOS paths on the host filesystem.
        for name, item in entries.items():
            if item["type"] != "file":
                continue
            member = item["_member"]
            try:
                stream = archive.extractfile(member)
            except (OSError, tarfile.TarError) as error:
                fail("Unable to read tar member {}: {}".format(name, error))
            if stream is None:
                fail("Tar member has no readable content: {}".format(name))
            with stream:
                digest, size = sha256_stream(stream)
            if size != item["size"]:
                fail("Tar member size mismatch at {} (expected {}, got {}).".format(name, item["size"], size))
            item["sha256"] = digest

        for name, item in entries.items():
            if item["type"] == "hardlink":
                target_item = entries[item["_hardlink_file"]]
                item["size"] = target_item["size"]
                item["sha256"] = target_item["sha256"]

        for required in component["required"]:
            item = entries.get(required)
            if item is None:
                fail("Required path is missing from {} archive: {}".format(component["component_id"], required))
            required_type = "directory" if required in (
                "macos-arm64/_internal",
                "macos-arm64/etc/ImageMagick-7",
                "macos-arm64/share/ImageMagick-7",
            ) else "file"
            if item["type"] != required_type:
                fail("Required path has the wrong type in tar archive: {} (expected {}).".format(
                    required, required_type))
        if component["component_id"] == "focusmask-macos-arm64":
            executable = entries["macos-arm64/FocusMaskProcessor"]
            if executable["type"] != "file" or not executable["mode"] & 0o111:
                fail("FocusMaskProcessor in the macOS archive is not an executable regular file.")
            if not any(name.startswith("macos-arm64/_internal/") and item["type"] == "file"
                       for name, item in entries.items()):
                fail("macOS Focus Mask archive has no files in _internal/.")
        else:
            executable = entries["macos-arm64/bin/magick"]
            if executable["type"] != "file" or not executable["mode"] & 0o111:
                fail("ImageMagick in the macOS archive is not an executable regular file.")

        inventory = []
        for name in sorted(entries):
            item = dict(entries[name])
            item.pop("_member", None)
            item.pop("_resolved_target", None)
            item.pop("_hardlink_file", None)
            inventory.append(item)
        return inventory


def validate_outer_macos_artifact(zip_path: Path, component: dict, tar_destination: Path) -> tuple[str, int, list[dict]]:
    expected_tar = component["payload_name"]
    try:
        archive = zipfile.ZipFile(zip_path, "r")
    except (OSError, zipfile.BadZipFile) as error:
        fail("Unable to read downloaded macOS Actions artifact ZIP: {}".format(error))
    with archive:
        infos = archive.infolist()
        if len(infos) != 1:
            fail("macOS Actions artifact must contain exactly one file, {!r}; found {} entries."
                 .format(expected_tar, len(infos)))
        info = infos[0]
        if info.filename != expected_tar or info.is_dir():
            fail("macOS Actions artifact must contain only {!r}; found {!r}.".format(expected_tar, info.filename))
        if info.file_size <= 0 or info.file_size > MAX_TOTAL_UNCOMPRESSED:
            fail("The embedded macOS tar archive has an invalid size.")
        with archive.open(info, "r") as source, tar_destination.open("xb") as output:
            digest, size = sha256_stream(source, output)
        if size != info.file_size:
            fail("Embedded macOS tar archive size changed while copying.")
    inventory = inspect_macos_tar(tar_destination, component)
    return digest, size, inventory


def windows_payload_inventory(root: Path) -> list[dict]:
    entries = []
    for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        dirs.sort()
        files.sort()
        for dirname in list(dirs):
            path = current_path / dirname
            metadata = path.lstat()
            if (path.is_symlink()
                    or getattr(metadata, "st_file_attributes", 0)
                    & getattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT", 0x400)):
                fail("Windows payload must not contain links or reparse points: {}".format(path))
            entries.append({
                "path": path.relative_to(root).as_posix(),
                "type": "directory", "mode": None, "size": 0,
                "sha256": None, "target": None,
            })
        for filename in files:
            path = current_path / filename
            metadata = path.lstat()
            if (path.is_symlink()
                    or getattr(metadata, "st_file_attributes", 0)
                    & getattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT", 0x400)
                    or not path.is_file()):
                fail("Unexpected non-regular Windows payload entry: {}".format(path))
            entries.append({
                "path": path.relative_to(root).as_posix(),
                "type": "file", "mode": None, "size": path.stat().st_size,
                "sha256": sha256_file(path), "target": None,
            })
    return sorted(entries, key=lambda item: item["path"])


def write_manifest(path: Path, manifest: dict) -> None:
    path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def expected_entry_path(cache_root: Path, component: dict, run_id: str, commit: str) -> Path:
    return cache_root / "components" / component["cache_path"] / (run_id + "-" + commit)


# Historical admission profile. No layout or distribution transformation here.
IM_KEY = "windows-imagemagick"
IM_RUN = "49613968266"
IM_COMMIT = "a56abef3c6e5f6b27f8936c4f12742dd344ac74a"
IM_LEAF = IM_RUN + "-" + IM_COMMIT
IM_ROOT = Path("components/ImageMagick/windows-x86_64")
IM_INPUTS = ("8505a93b4df5d7c038a87a28c87920d7c489ddfb", "ce70473117b3b1d141e69a911fbd4ce037693d1f")


def build8_profile(variant):
    if variant not in ("B", "D"):
        fail("Expected original variant B or D")
    data = Path(__file__).with_name("build8-evidence.json").read_bytes()
    if im_hash(data.replace(b"\r\n", b"\n")) != "34d8e58b58b182e5de75bfbc64b4bc76b3eac23c7885eba3b4164f25c80e5cf5":
        fail("Build 8 evidence pin mismatch")
    return json.loads(data, object_pairs_hook=_unique_json)[variant]


def im_hash(data):
    return hashlib.sha256(data).hexdigest()


def im_zip(data, expected):
    files = {}
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        if len(archive.infolist()) != len(expected):
            fail("Incorrect Build 8 member count")
        for info in archive.infolist():
            name = validate_windows_zip_member_name(info.orig_filename)
            if (name != info.orig_filename or name not in expected or name in files
                    or info.flag_bits & 1 or info.is_dir() or info.external_attr & 0x10
                    or stat.S_IFMT(info.external_attr >> 16) not in (0, stat.S_IFREG)
                    or not 0 < info.file_size <= 16 * 1024**2):
                fail(f"Unexpected or unsafe Build 8 member: {name}")
            files[name] = archive.read(info)
    return files


def im_signature(data):
    # Only called after comparison with the historical file digest.
    with tempfile.TemporaryDirectory() as temp:
        path = Path(temp) / "vcomp140.dll"
        path.write_bytes(data)
        script = """
        $ErrorActionPreference = 'Stop'
        $s = Get-AuthenticodeSignature -LiteralPath $env:FPV_SIGNATURE_FILE
        $v = (Get-Item -LiteralPath $env:FPV_SIGNATURE_FILE).VersionInfo.FileVersion
        if ($s.Status -ne 'Valid') {throw $s.Status}
        Write-Output $v
        Write-Output $s.SignerCertificate.Subject
        """
        result = subprocess.run(["pwsh.exe", "-NoProfile", "-NonInteractive", "-Command", script],
                                capture_output=True, text=True, timeout=90,
                                env=dict(os.environ, FPV_SIGNATURE_FILE=str(path)))
        if result.returncode:
            fail("Authenticode check failed: " + result.stderr)
        return result.stdout.splitlines()


def im_validate(variant, inner, raw_manifest, logs, profile):
    if im_hash(inner) != profile["inner"]:
        fail("Inner distribution digest mismatch")
    if logs.get(f"manifest-{variant}.json") != raw_manifest:
        fail("Manifest copies disagree")
    if {n: im_hash(b) for n, b in logs.items()} != profile["logs"]:
        fail("Build log inventory differs from historical evidence")
    m = json.loads(raw_manifest, object_pairs_hook=_unique_json)
    omp = variant == "D"
    expected = {"Run": IM_RUN, "Attempt": "1", "Commit": IM_COMMIT, "Variant": variant,
                "Status": "Validated", "Toolset": "14.44.35207", "ArchiveBytes": len(inner),
                "ArchiveSHA256": im_hash(inner).upper()}
    if (any(m.get(k) != v for k, v in expected.items()) or m["OpenMP"] is not omp
            or m["JpegSimd"] is not True or m["Jpeg"]["VerifiedSimd"] is not True
            or m["ImageMagick"]["Version"] != "7.1.2-37" or m["Jpeg"]["Version"] != "3.1.3"
            or "2.16.03" not in m["Nasm"]["Version"]
            or "Delegates (built-in): jpeg" not in m["ImageMagickVersionOutput"]
            or ("OpenMP" in m["ImageMagickVersionOutput"]) != omp
            or m["Dependencies"]["magick.exe"] != ["KERNEL32", "USER32", "ADVAPI32"] + (["VCOMP140"] if omp else [])):
        fail("Build 8 identity or configuration mismatch")
    operations = logs["operations.log"].decode("utf-8-sig")
    stages = ("Verify static JPEG SIMD", "Functional validation original",
              "Functional validation relocated", "Performance and visual comparison",
              "Create distribution archive")
    if "FAILED " in operations or any("DONE " + s not in operations for s in stages):
        fail("Incomplete Build 8 validation log")
    names = {"windows-x86_64/" + p for p in CATALOG[IM_KEY]["files"]}
    dll = "windows-x86_64/bin/vcomp140.dll"
    if omp:
        names.add(dll)
    files = im_zip(inner, names)
    if {n: im_hash(b) for n, b in files.items()} != profile["payload"]:
        fail("Payload differs from P1")
    exe = files["windows-x86_64/bin/magick.exe"]
    if (m["ExecutableSHA256"] != im_hash(exe).upper() or m["ExecutableBytes"] != len(exe)
            or m["DistributionBytes"] != sum(map(len, files.values()))):
        fail("Build 8 executable or size mismatch")
    for binary in [exe] + ([files[dll]] if omp else []):
        offset = int.from_bytes(binary[60:64], "little")
        if binary[:2] != b"MZ" or binary[offset:offset+6] != b"PE\x00\x00\x64\x86":
            fail("Expected AMD64 PE")
    runtime = m["Runtime"]
    if omp:
        origin = (r"C:\Program Files\Microsoft Visual Studio\2022\Enterprise\VC\Redist"
                  r"\MSVC\14.44.35112\x64\Microsoft.VC143.OpenMP\vcomp140.dll")
        if (runtime["Source"] != origin or origin not in operations
                or runtime["Version"] != "14.44.35211.0"
                or runtime["Bytes"] != len(files[dll]) or len(files[dll]) != 193152
                or runtime["SHA256"] != im_hash(files[dll]).upper()
                or len(m["LoadedRuntimePaths"]) != 2 or "Microsoft Corporation" not in runtime["Signer"]):
            fail("OpenMP provenance mismatch")
    elif runtime is not None or m["LoadedRuntimePaths"]:
        fail("Unexpected B runtime")
    return m, files


def im_read(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 16 * 1024**2:
        fail(f"Invalid Build 8 file: {path}")
    return path.read_bytes()


def im_inspect(folder, variant, acquired):
    spec = CATALOG[IM_KEY]
    profile = build8_profile(variant)
    name = spec["artifact_name"].format(variant=variant)
    inner_name = name + ".zip"
    manifest_name = f"manifest-{variant}.json"
    expected = {name: {inner_name}, name+"-manifest": {manifest_name}, name+"-logs": set(profile["logs"])}
    unpacked = {}
    inventory = []
    for pin in profile["artifacts"]:
        key = pin["name"]
        if key not in expected or key in unpacked:
            fail("Ambiguous Build 8 identity")
        raw = im_read(folder / (key + ".zip"))
        if im_hash(raw) != pin["sha256"]:
            fail(f"GitHub artifact digest mismatch: {key}")
        unpacked[key] = im_zip(raw, expected[key])
        inventory.append(dict(name=key, id=int(pin["id"]), sha256=pin["sha256"],
                              expires_at=pin["expires_at"], bytes=len(raw)))
    if set(unpacked) != set(expected):
        fail("Missing Build 8 artifact")
    inner = unpacked[name][inner_name]
    logs = unpacked[name+"-logs"]
    m, files = im_validate(variant, inner, unpacked[name+"-manifest"][manifest_name], logs, profile)
    record = dict(schema_version=1, component_key=IM_KEY, component_id=spec["component_id"],
                  repository=REPOSITORY, branch=BRANCH, workflow_path=spec["workflow_path"],
                  workflow_run_id=IM_RUN, attempt=1, build_commit_sha=IM_COMMIT, variant=variant,
                  artifact_name=name, artifacts=inventory, acquired_at=acquired,
                  build_inputs=[dict(path=p, git_blob_sha=b) for p,b in zip(spec["inputs"], IM_INPUTS, strict=True)],
                  build_manifest=m, logs=profile["logs"], signature_checked_at_import=variant=="D",
                  payload=dict(format=spec["payload_format"], filename="original.zip", sha256=im_hash(inner),
                               inventory=[dict(path=n, size=len(b), sha256=im_hash(b)) for n,b in sorted(files.items())]))
    return record, inner, files


def verify_build8(entry, variant):
    if entry.is_symlink() or getattr(entry, "is_junction", lambda: False)():
        fail("Linked Build 8 cache directory")
    record = json.loads(im_read(entry/"manifest.json"), object_pairs_hook=_unique_json)
    acquired = record["acquired_at"]
    if dt.datetime.fromisoformat(acquired).tzinfo is None:
        fail("Missing acquisition time zone")
    rebuilt, inner, _ = im_inspect(entry, variant, acquired)
    names = {"manifest.json", "original.zip"} | {p["name"]+".zip" for p in rebuilt["artifacts"]}
    if ({p.name for p in entry.iterdir()} != names or im_read(entry/"original.zip") != inner
            or canonical_json_bytes(record) != canonical_json_bytes(rebuilt)):
        fail("Build 8 cache verification failed")
    return rebuilt


def import_build8(cache, source, variant):
    profile = build8_profile(variant)
    parent = cache / IM_ROOT / variant
    if parent.resolve() != cache.resolve() / IM_ROOT / variant:
        fail("Redirected Build 8 cache directory")
    parent.mkdir(parents=True, exist_ok=True)
    target = parent / IM_LEAF
    if any(p.name.startswith(IM_RUN+"-") for p in parent.iterdir()):
        fail(f"Build 8 variant {variant} already present or conflicting")
    stage = create_import_staging_directory(parent, IM_RUN)
    try:
        for pin in profile["artifacts"]:
            filename = pin["name"]+".zip"
            (stage/filename).write_bytes(im_read(source/filename))
        stamp = dt.datetime.now(dt.timezone.utc).isoformat()
        record, inner, files = im_inspect(stage, variant, stamp)
        if variant == "D":
            runtime = record["build_manifest"]["Runtime"]
            if im_signature(files["windows-x86_64/bin/vcomp140.dll"]) != [runtime["Version"], runtime["Signer"]]:
                fail("Invalid OpenMP signature or version")
        (stage/"original.zip").write_bytes(inner)
        write_manifest(stage/"manifest.json", record)
        verify_build8(stage, variant)
        if os.path.lexists(target):
            fail("Build 8 publication conflict")
        os.rename(stage, target)
    finally:
        if stage.exists():
            shutil.rmtree(stage)
    verify_build8(target, variant)
    print("Published and verified", target)


def create_import_staging_directory(parent: Path, run_id: str) -> Path:
    # mkdir with the default mode inherits the cache parent's Windows ACL.
    # mkdtemp uses 0700, whose private ACL survives the subsequent rename.
    # Random names and atomic creation protect against collisions.
    for _ in range(100):
        candidate = parent / (".import-" + run_id + "-" + secrets.token_hex(16))
        try:
            candidate.mkdir()
            return candidate
        except FileExistsError:
            continue
    fail("Unable to create a unique import staging directory in {}.".format(parent))


def import_artifact(args, repo_root: Path, cache_root: Path) -> None:
    component = COMPONENTS[args.component]
    run_id = str(args.run_id)
    if not run_id.isdigit() or int(run_id) <= 0:
        fail("--run-id must be a positive numeric GitHub Actions run ID.")
    artifact_path = Path(args.artifact_zip).expanduser().resolve()
    if not artifact_path.is_file():
        fail("Downloaded artifact ZIP does not exist: {}".format(artifact_path))
    artifact_sha = sha256_file(artifact_path)

    # Verify origin, workflow, branch, successful conclusion, named artifact,
    # and build-input blob IDs before creating any cache entry.
    github = GitHubClient(get_github_token())
    provenance = github.verify_run(component, run_id, artifact_sha)
    commit = provenance["build_commit"]
    target = expected_entry_path(cache_root, component, run_id, commit)
    if target.exists():
        verify_entry(target, component, expected_metadata={
            "run_id": run_id,
            "build_commit": commit,
            "artifact_sha256": artifact_sha,
            "artifact_id": provenance["artifact_id"],
            "repository": provenance["repository"],
            "workflow_path": provenance["workflow_path"],
            "workflow_event": provenance["workflow_event"],
            "branch": provenance["branch"],
            "artifact_name": provenance["artifact_name"],
            "input_blobs": provenance["input_blobs"],
            "artifact_api_digest": provenance["artifact_api_digest"],
        })
        print("Already imported and verified: {}".format(target))
        return

    cache_root.mkdir(parents=True, exist_ok=True)
    temp_parent = cache_root / "components" / component["cache_path"]
    temp_parent.mkdir(parents=True, exist_ok=True)
    temp_entry = create_import_staging_directory(temp_parent, run_id)
    try:
        payload_dir = temp_entry / "payload"
        payload_dir.mkdir()
        if component["payload_format"] == "directory":
            artifact_inventory = windows_artifact_inventory(artifact_path)
            extract_windows_artifact(artifact_path, payload_dir, artifact_inventory)
            payload_inventory = windows_payload_inventory(payload_dir)
            # Hashes and names from the downloaded archive must be exactly what
            # was written into the cache. Modes are retained as source metadata.
            actual_by_name = {item["path"]: item for item in payload_inventory}
            for source_item in artifact_inventory:
                actual = actual_by_name.get(source_item["path"])
                if actual is None or actual["type"] != source_item["type"]:
                    fail("Extracted Windows payload inventory differs at {}.".format(source_item["path"]))
                if source_item["type"] == "file" and (
                    actual["size"] != source_item["size"] or actual["sha256"] != source_item["sha256"]
                ):
                    fail("Extracted Windows payload content differs at {}.".format(source_item["path"]))
            for item in payload_inventory:
                source_item = next(entry for entry in artifact_inventory if entry["path"] == item["path"])
                item["mode"] = source_item["mode"]
            payload_hash = tree_digest(payload_inventory)
            payload_record = {
                "format": "directory",
                "sha256": payload_hash,
                "inventory": payload_inventory,
            }
        else:
            payload_file = payload_dir / component["payload_name"]
            payload_sha, payload_size, payload_inventory = validate_outer_macos_artifact(
                artifact_path, component, payload_file
            )
            payload_record = {
                "format": "tar.gz",
                "filename": component["payload_name"],
                "size": payload_size,
                "sha256": payload_sha,
                "inventory": payload_inventory,
            }

        manifest = {
            "schema_version": SCHEMA_VERSION,
            "component_id": component["component_id"],
            "component_key": args.component,
            "repository": provenance["repository"],
            "workflow_path": provenance["workflow_path"],
            "workflow_event": provenance["workflow_event"],
            "branch": provenance["branch"],
            "workflow_run_id": provenance["run_id"],
            "build_commit_sha": provenance["build_commit"],
            "artifact_name": provenance["artifact_name"],
            "artifact_id": provenance["artifact_id"],
            "imported_at": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
            "original_artifact": {
                "filename": artifact_path.name,
                "size": artifact_path.stat().st_size,
                "sha256": artifact_sha,
                "github_digest": provenance["artifact_api_digest"],
                "github_digest_matches_download": provenance["artifact_api_digest_matches_download"],
            },
            "build_inputs": [
                {"path": path, "git_blob_sha": provenance["input_blobs"][path]}
                for path in component["inputs"]
            ],
            "payload": payload_record,
        }
        write_manifest(temp_entry / "manifest.json", manifest)
        verify_entry(temp_entry, component, allow_import_staging=True)
        target.parent.mkdir(parents=True, exist_ok=True)
        if os.path.lexists(target):
            fail("Cache entry appeared during import; refusing to overwrite: {}".format(target))
        # On Windows rename refuses an existing destination, including in a race.
        os.rename(temp_entry, target)
        temp_entry = None
        print("Imported and verified {} from run {} at commit {}.".format(
            component["component_id"], run_id, commit))
        print("Cache entry: {}".format(target))
    finally:
        if temp_entry is not None:
            try:
                shutil.rmtree(temp_entry)
            except FileNotFoundError:
                pass
            except OSError as error:
                print("WARNING: Could not remove import staging directory {}: {}".format(temp_entry, error),
                      file=sys.stderr)


def load_manifest(entry: Path) -> dict:
    manifest_path = entry / "manifest.json"
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        fail("Cache entry is missing manifest.json: {}".format(entry))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        fail("Invalid component manifest {}: {}".format(manifest_path, error))
    if not isinstance(manifest, dict):
        fail("Component manifest must contain a JSON object: {}".format(manifest_path))
    return manifest


def validate_manifest_metadata(entry: Path, component: dict, manifest: dict, *, allow_import_staging: bool = False) -> None:
    expected_id = component["component_id"]
    if manifest.get("schema_version") != SCHEMA_VERSION:
        fail("Unsupported or missing manifest schema version in {}.".format(entry))
    if manifest.get("component_id") != expected_id:
        fail("Manifest component ID does not match cache path {}.".format(entry))
    if manifest.get("component_key") not in COMPONENTS or COMPONENTS[manifest["component_key"]]["component_id"] != expected_id:
        fail("Manifest has an inconsistent component key in {}.".format(entry))
    for key, expected in (
        ("repository", REPOSITORY),
        ("workflow_path", component["workflow_path"]),
        ("branch", BRANCH),
        ("artifact_name", component["artifact_name"]),
    ):
        if manifest.get(key) != expected:
            fail("Manifest {} is inconsistent for {}: expected {!r}, found {!r}.".format(
                key, entry, expected, manifest.get(key)))
    if manifest.get("workflow_event") not in SUPPORTED_WORKFLOW_EVENTS:
        fail("Manifest has an unsupported or missing workflow event in {}.".format(entry))
    run_id = manifest.get("workflow_run_id")
    commit = manifest.get("build_commit_sha")
    if not isinstance(run_id, str) or not run_id.isdigit() or int(run_id) <= 0:
        fail("Manifest has an invalid workflow run ID: {}.".format(entry))
    if not isinstance(commit, str) or not SHA_RE.fullmatch(commit):
        fail("Manifest has an invalid build commit SHA: {}.".format(entry))
    expected_dir = run_id + "-" + commit
    if entry.name != expected_dir:
        staging_pattern = r"\.import-{}-[A-Za-z0-9_-]+".format(re.escape(run_id))
        if not allow_import_staging or not re.fullmatch(staging_pattern, entry.name):
            fail("Cache entry directory name does not agree with its manifest: {}.".format(entry))
    try:
        timestamp = dt.datetime.fromisoformat(manifest.get("imported_at", ""))
        if timestamp.tzinfo is None:
            raise ValueError("missing UTC offset")
    except (TypeError, ValueError) as error:
        fail("Manifest has an invalid import timestamp in {}: {}.".format(entry, error))
    original = manifest.get("original_artifact")
    if not isinstance(original, dict) or not SHA_RE.fullmatch(str(original.get("sha256", ""))):
        fail("Manifest has an invalid original artifact SHA-256: {}.".format(entry))
    if not isinstance(original.get("filename"), str) or not original["filename"]:
        fail("Manifest has no original artifact filename: {}.".format(entry))
    if not isinstance(original.get("size"), int) or original["size"] < 1:
        fail("Manifest has an invalid original artifact size: {}.".format(entry))
    artifact_id = manifest.get("artifact_id")
    if not isinstance(artifact_id, int) or artifact_id <= 0:
        fail("Manifest has an invalid GitHub artifact ID: {}.".format(entry))
    build_inputs = manifest.get("build_inputs")
    if not isinstance(build_inputs, list):
        fail("Manifest build_inputs must be a list: {}.".format(entry))
    expected_paths = list(component["inputs"])
    actual_paths = [item.get("path") for item in build_inputs if isinstance(item, dict)]
    if actual_paths != expected_paths:
        fail("Manifest build-input paths do not match the current definition for {}.".format(expected_id))
    for item in build_inputs:
        if not isinstance(item.get("git_blob_sha"), str) or not SHA_RE.fullmatch(item["git_blob_sha"]):
            fail("Manifest has an invalid Git blob SHA for input {}.".format(item.get("path")))


def compare_inventory(expected: list[dict], actual: list[dict], *, compare_modes: bool) -> None:
    expected_map = {item["path"]: item for item in expected}
    actual_map = {item["path"]: item for item in actual}
    if len(expected_map) != len(expected) or len(actual_map) != len(actual):
        fail("Manifest or payload contains duplicate inventory paths.")
    if expected_map.keys() != actual_map.keys():
        missing = sorted(expected_map.keys() - actual_map.keys())
        unexpected = sorted(actual_map.keys() - expected_map.keys())
        fail("Payload inventory mismatch (missing={}, unexpected={}).".format(missing[:8], unexpected[:8]))
    for name in sorted(expected_map):
        left, right = expected_map[name], actual_map[name]
        for key in ("type", "size", "sha256", "target"):
            if left.get(key) != right.get(key):
                fail("Payload metadata mismatch for {} at {}.".format(key, name))
        if compare_modes and left.get("mode") != right.get("mode"):
            fail("Payload mode mismatch at {}.".format(name))


def verify_entry(entry: Path, component: dict | None = None, expected_metadata: dict | None = None,
                 *, allow_import_staging: bool = False) -> dict:
    if component is CATALOG[IM_KEY]:
        if entry.name != IM_LEAF:
            fail("Unexpected Build 8 entry name")
        return verify_build8(entry, entry.parent.name)
    try:
        entry_stat = entry.lstat()
    except OSError as error:
        fail("Cannot inspect cache entry {}: {}".format(entry, error))
    if (not stat.S_ISDIR(entry_stat.st_mode)
            or getattr(entry_stat, "st_file_attributes", 0) & getattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT", 0)):
        fail("Cache entry must be a regular directory: {}.".format(entry))
    entry = entry.resolve()
    manifest = load_manifest(entry)
    if component is None:
        key = manifest.get("component_key")
        component = COMPONENTS.get(key)
        if component is None:
            fail("Manifest has an unknown component key in {}.".format(entry))
    validate_manifest_metadata(entry, component, manifest, allow_import_staging=allow_import_staging)
    if expected_metadata:
        original = manifest["original_artifact"]
        expected_values = {
            "run_id": manifest["workflow_run_id"],
            "build_commit": manifest["build_commit_sha"],
            "artifact_sha256": original["sha256"],
            "artifact_id": manifest.get("artifact_id"),
            "repository": manifest.get("repository"),
            "workflow_path": manifest.get("workflow_path"),
            "workflow_event": manifest.get("workflow_event"),
            "branch": manifest.get("branch"),
            "artifact_name": manifest.get("artifact_name"),
            "artifact_api_digest": original.get("github_digest"),
            "input_blobs": {
                item["path"]: item["git_blob_sha"] for item in manifest.get("build_inputs", [])
            },
        }
        for key, value in expected_metadata.items():
            if expected_values.get(key) != value:
                fail("Existing cache entry has different {} metadata; refusing to overwrite it.".format(key))

    payload = manifest.get("payload")
    if not isinstance(payload, dict) or payload.get("format") != component["payload_format"]:
        fail("Manifest payload format is inconsistent in {}.".format(entry))
    payload_dir = entry / "payload"
    if not payload_dir.is_dir():
        fail("Cached payload directory is missing: {}.".format(payload_dir))
    if component["payload_format"] == "directory":
        actual_inventory = windows_payload_inventory(payload_dir)
        compare_inventory(payload.get("inventory", []), actual_inventory, compare_modes=False)
        digest = tree_digest(payload.get("inventory", []))
        if payload.get("sha256") != digest:
            fail("Cached Windows payload manifest digest is inconsistent: {}.".format(entry))
        if set(path.name for path in payload_dir.iterdir()) != {"FocusMaskProcessor.exe", "_internal"}:
            fail("Cached Windows processor has unexpected or missing top-level entries: {}.".format(payload_dir))
    else:
        filename = payload.get("filename")
        if filename != component["payload_name"]:
            fail("Manifest has an unexpected macOS archive filename in {}.".format(entry))
        archive_path = payload_dir / filename
        if not archive_path.is_file():
            fail("Cached macOS tar archive is missing: {}.".format(archive_path))
        archive_digest = sha256_file(archive_path)
        if archive_digest != payload.get("sha256"):
            fail("Cached macOS tar archive SHA-256 mismatch: {}.".format(archive_path))
        if archive_path.stat().st_size != payload.get("size"):
            fail("Cached macOS tar archive size mismatch: {}.".format(archive_path))
        actual_inventory = inspect_macos_tar(archive_path, component)
        compare_inventory(payload.get("inventory", []), actual_inventory, compare_modes=True)
        if set(path.name for path in payload_dir.iterdir()) != {filename}:
            fail("Cached macOS payload has unexpected files: {}.".format(payload_dir))
    return manifest


def find_entries(cache_root: Path, component_key: str | None = None) -> tuple[list[tuple[Path, dict]], list[tuple[Path, str]]]:
    components = [] if component_key == IM_KEY else (
        [COMPONENTS[component_key]] if component_key else COMPONENTS.values())
    entries, errors = [], []
    for component in components:
        component_root = cache_root / "components" / component["cache_path"]
        try:
            entries.extend((path, component) for path in sorted(component_root.iterdir()))
        except FileNotFoundError:
            continue
        except OSError as error:
            errors.append((component_root, str(error)))
    if component_key in (None, IM_KEY):
        root = cache_root / IM_ROOT
        try:
            if root.resolve() != cache_root.resolve() / IM_ROOT:
                fail("Redirected Build 8 root")
            for folder in sorted(root.iterdir()):
                if folder.name not in ("B", "D") or folder.resolve() != folder.absolute():
                    errors.append((folder, "Unexpected Build 8 variant directory"))
                    continue
                for path in sorted(folder.iterdir()):
                    entries.append((path, CATALOG[IM_KEY]))
        except FileNotFoundError:
            pass
        except (OSError, PackageError) as error:
            errors.append((root, str(error)))
    return entries, errors


ENTRY_ERRORS = (PackageError, OSError, tarfile.TarError, zipfile.BadZipFile,
                ValueError, TypeError, KeyError, IndexError, AttributeError)


def report_cache_summary(command: str, succeeded: int, errors: list[tuple[Path, str]]) -> None:
    for path, error in errors:
        print("FAILED {}: {}".format(path, error), file=sys.stderr)
    print("{} summary: {} successful, {} failed.".format(command, succeeded, len(errors)))
    if errors:
        fail("{}: {} cache entry or directory inspection(s) failed.".format(command, len(errors)))


def command_list(args, repo_root: Path, cache_root: Path) -> None:
    entries, errors = find_entries(cache_root, args.component)
    if not entries and not errors:
        print("No cached component entries found in {}.".format(cache_root))
    print("Cache: {}".format(cache_root))
    succeeded = 0
    for path, component in entries:
        try:
            manifest = verify_entry(path, component)
            print("{} | run {} | commit {} | artifact {} | {}".format(
                manifest["component_id"], manifest["workflow_run_id"],
                manifest["build_commit_sha"], manifest["artifact_name"], path))
            succeeded += 1
        except ENTRY_ERRORS as error:
            errors.append((path, str(error)))
    report_cache_summary("list", succeeded, errors)


def command_verify(args, repo_root: Path, cache_root: Path) -> None:
    entries, errors = find_entries(cache_root, args.component)
    if not entries and not errors:
        if args.component:
            fail("No cached entry for component {!r} in {}.".format(args.component, cache_root))
        print("No cache entries to verify in {}.".format(cache_root))
    succeeded = 0
    for path, component in entries:
        try:
            manifest = verify_entry(path, component)
            if manifest.get("component_key") == IM_KEY:
                print("Variant", manifest["variant"], path)
            print("VERIFIED {} run {} commit {}.".format(
                manifest["component_id"], manifest["workflow_run_id"], manifest["build_commit_sha"]))
            succeeded += 1
        except ENTRY_ERRORS as error:
            errors.append((path, str(error)))
    report_cache_summary("verify", succeeded, errors)


def git_blob_at_revision(repo_root: Path, revision: str, path: str) -> str:
    try:
        result = subprocess.run(
            ["git", "rev-parse", "{}:{}".format(revision, path)], cwd=repo_root,
            check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
    except subprocess.CalledProcessError:
        fail("Build input is missing from local Git revision {}: {}".format(revision, path))
    blob = result.stdout.strip().lower()
    if not SHA_RE.fullmatch(blob):
        fail("Git returned an invalid blob ID for {} at {}.".format(path, revision))
    return blob


def resolve_git_commit(repo_root: Path, revision: str) -> str:
    try:
        result = subprocess.run(
            ["git", "rev-parse", "--verify", "--end-of-options", revision + "^{commit}"],
            cwd=repo_root, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
    except subprocess.CalledProcessError as error:
        fail("Unable to resolve package source revision {!r}: {}".format(revision, error.stderr.strip()))
    commit = result.stdout.strip().lower()
    if not SHA_RE.fullmatch(commit):
        fail("Package source revision {!r} did not resolve to a commit SHA.".format(revision))
    return commit


def component_compatibility_mismatches(repo_root: Path, revision: str, manifest: dict, *, approvals=None) -> list[str]:
    mismatches = []
    for item in manifest["build_inputs"]:
        current_blob = git_blob_at_revision(repo_root, revision, item["path"])
        if current_blob != item["git_blob_sha"].lower():
            # Offline inventory can report the reviewed source delta. Legacy packages stay strict.
            if approvals is not None and approved_m65a_input(
                    manifest.get("component_key"), manifest["component_id"], manifest.get("artifact_id"),
                    item["path"], item["git_blob_sha"], current_blob):
                approvals.append(item["path"])
            else:
                mismatches.append(item["path"])
    return mismatches


def command_compatibility(args, repo_root: Path, cache_root: Path) -> None:
    entries, errors = find_entries(cache_root, args.component)
    if not entries and not errors:
        fail("No cached component entries are available for compatibility checking.")
    local_commit = resolve_git_commit(repo_root, "HEAD")
    succeeded = 0
    for path, component in entries:
        try:
            manifest = verify_entry(path, component)
            approvals = []
            mismatches = component_compatibility_mismatches(repo_root, local_commit, manifest, approvals=approvals)
            label = "{} run {} (built {})".format(
                manifest["component_id"], manifest["workflow_run_id"], manifest["build_commit_sha"])
            if mismatches:
                errors.append((path, "Changed build inputs: " + ", ".join(mismatches)))
                print("INCOMPATIBLE {} with local HEAD {}: changed build inputs: {}".format(
                    label, local_commit, ", ".join(mismatches)))
            elif approvals:
                print(f"COMPATIBLE {label} with local HEAD {local_commit}; M6.5a approved: {', '.join(approvals)}")
                succeeded += 1
            else:
                print("COMPATIBLE {} with local HEAD {}; all {} build-input blobs match.".format(
                    label, local_commit, len(manifest["build_inputs"])))
                succeeded += 1
        except ENTRY_ERRORS as error:
            errors.append((path, str(error)))
    report_cache_summary("compatibility", succeeded, errors)


def git_tree_records(repo_root: Path, commit: str) -> dict[str, dict]:
    try:
        result = subprocess.run(
            ["git", "ls-tree", "-r", "-z", "--full-tree", commit, "--", "focuspoints.lrplugin"],
            cwd=repo_root, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
    except subprocess.CalledProcessError as error:
        fail("Unable to enumerate files at package source {}: {}".format(commit, error.stderr.decode(errors="replace")))
    records = {}
    prefix = b"focuspoints.lrplugin/"
    for raw in result.stdout.split(b"\0"):
        if not raw:
            continue
        try:
            metadata, raw_path = raw.split(b"\t", 1)
            mode, kind, oid = metadata.decode("ascii").split(" ", 2)
            path = raw_path.decode("utf-8")
        except (ValueError, UnicodeDecodeError) as error:
            fail("Cannot parse Git tree entry at {}: {}".format(commit, error))
        if not raw_path.startswith(prefix):
            continue
        relative = path[len("focuspoints.lrplugin/"):]
        records[relative] = {"mode": mode, "type": kind, "oid": oid, "path": path}
    return records


def source_file_is_in_release(relative: str) -> bool:
    if "/" not in relative and relative.lower().endswith(".lua"):
        return True
    if relative in ("FocusMaskResize.py", "ExifTool.config", "bin/exiftool.exe"):
        return True
    if relative.startswith(("assets/", "focus_points/", "bin/exiftool_files/", "bin/exiftool/")):
        return True
    if relative.startswith("bin/ImageMagick/"):
        suffix = relative[len("bin/ImageMagick/"):]
        if suffix == "macos-arm64" or suffix.startswith("macos-arm64/"):
            fail("A generated macOS ImageMagick distribution is present in the selected Git revision: {}"
                 .format(relative))
        return True
    return False


class PackagePlan:
    """Validated destination inventory and source references for one release ZIP."""

    def __init__(self):
        self.entries: dict[str, dict] = {}
        self.case_paths: dict[str, str] = {}

    def add(self, name: str, kind: str, mode: int, *, source=None, size=None,
            sha256=None, target=None, explicit=False) -> None:
        if kind not in ("directory", "file", "symlink"):
            fail("Unsupported package entry type {!r} at {}.".format(kind, name))
        normalized = validate_windows_zip_member_name(name + "/" if kind == "directory" else name)
        case_key = normalized.casefold()
        previous_case = self.case_paths.get(case_key)
        if previous_case is not None and previous_case != normalized:
            fail("Case-insensitive destination path conflict: {} and {}.".format(previous_case, normalized))
        self.case_paths[case_key] = normalized
        existing = self.entries.get(normalized)
        if existing is not None:
            if kind == "directory" and existing["type"] == "directory":
                if explicit:
                    if existing.get("explicit") and existing["mode"] != mode:
                        fail("Conflicting directory modes for package path {}.".format(normalized))
                    existing["mode"] = mode
                    existing["explicit"] = True
                    existing["source"] = source or existing.get("source")
                return
            fail("Duplicate or conflicting package destination: {}.".format(normalized))
        parent = posixpath.dirname(normalized)
        if parent:
            self.add(parent, "directory", 0o755)
        self.entries[normalized] = {
            "path": normalized, "type": kind, "mode": mode & 0o777,
            "size": size, "sha256": sha256, "target": target,
            "source": source, "explicit": explicit,
        }


def select_cached_component(cache_root: Path, component_key: str, run_id: str) -> tuple[Path, dict]:
    if not re.fullmatch(r"[0-9]+", run_id) or int(run_id) <= 0:
        fail("{} must be a positive numeric run ID.".format(component_key))
    component = COMPONENTS[component_key]
    root = cache_root / "components" / component["cache_path"]
    try:
        matches = sorted(path for path in root.iterdir() if path.name.startswith(run_id + "-"))
    except FileNotFoundError:
        matches = []
    except OSError as error:
        fail("Cannot enumerate {}: {}".format(root, error))
    if not matches:
        fail("{} run {} is not present in the component cache.".format(component_key, run_id))
    if len(matches) != 1:
        fail("{} run {} is ambiguous in the component cache ({} entries)."
             .format(component_key, run_id, len(matches)))
    path = matches[0]
    manifest = verify_entry(path, component)
    if manifest["workflow_run_id"] != run_id:
        fail("Selected cache manifest does not match requested run {}: {}.".format(run_id, path))
    return path, manifest


def prepare_package_plan(repo_root: Path, source_commit: str, components: dict[str, tuple[Path, dict]]) -> PackagePlan:
    plan = PackagePlan()
    plugin_prefix = "focuspoints.lrplugin"
    plan.add(plugin_prefix, "directory", 0o755, explicit=True)
    records = git_tree_records(repo_root, source_commit)
    required_git = {
        "Info.lua", "FocusMaskResize.py", "ExifTool.config", "bin/exiftool.exe",
    }
    for required in sorted(required_git):
        if required not in records:
            fail("Required release source is missing at {}: focuspoints.lrplugin/{}"
                 .format(source_commit, required))

    source_files = []
    for relative, record in records.items():
        if not source_file_is_in_release(relative):
            continue
        if record["type"] != "blob":
            fail("Release source is not a regular Git blob: {}.".format(record["path"]))
        git_mode = record["mode"]
        if git_mode == "120000":
            try:
                target_bytes = subprocess.run(
                    ["git", "cat-file", "blob", record["oid"]], cwd=repo_root,
                    check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                ).stdout
                target = target_bytes.decode("utf-8")
            except (subprocess.CalledProcessError, UnicodeDecodeError) as error:
                fail("Cannot read UTF-8 symlink target for {}: {}".format(record["path"], error))
            plan.add(plugin_prefix + "/" + relative, "symlink", 0o777,
                     source={"kind": "literal", "data": target_bytes}, target=target)
        elif git_mode in ("100644", "100755"):
            mode = 0o755 if git_mode == "100755" else 0o644
            plan.add(plugin_prefix + "/" + relative, "file", mode,
                     source={"kind": "git", "oid": record["oid"], "repo": repo_root})
            source_files.append(relative)
        else:
            fail("Unsupported Git mode {} for release source {}.".format(git_mode, record["path"]))

    top_lua = [name for name in source_files if "/" not in name and name.lower().endswith(".lua")]
    if not top_lua or "Info.lua" not in top_lua:
        fail("The selected source revision has no production top-level Lua files or Info.lua.")
    for directory in ("assets", "focus_points", "bin/exiftool_files", "bin/exiftool"):
        if not any(path.startswith(directory + "/") for path in source_files):
            fail("Required release resource tree is missing or empty at {}: {}"
                 .format(source_commit, directory))
    if "bin/ImageMagick/magick.exe" not in source_files:
        fail("Windows ImageMagick executable is missing at package source {}.".format(source_commit))

    windows_entry, windows_manifest = components["windows-focusmask"]
    windows_payload = windows_entry / "payload"
    for item in windows_manifest["payload"]["inventory"]:
        destination = plugin_prefix + "/bin/FocusMaskProcessor/windows-x86_64/" + item["path"]
        if item["type"] == "directory":
            plan.add(destination, "directory", item.get("mode") or 0o755,
                     source={"kind": "cache-directory"}, explicit=True)
        elif item["type"] == "file":
            mode = item.get("mode") or (0o755 if item["path"].lower().endswith(".exe") else 0o644)
            plan.add(destination, "file", mode, size=item["size"], sha256=item["sha256"],
                     source={"kind": "file", "path": windows_payload.joinpath(*PurePosixPath(item["path"]).parts)})
        else:
            fail("Windows processor cache contains unsupported entry type {} at {}."
                 .format(item["type"], item["path"]))

    mac_components = (
        ("macos-focusmask", "focuspoints.lrplugin/bin/FocusMaskProcessor/"),
        ("macos-imagemagick", "focuspoints.lrplugin/bin/ImageMagick/"),
    )
    for component_key, destination_prefix in mac_components:
        entry, manifest = components[component_key]
        payload = manifest["payload"]
        if any(item["type"] == "hardlink" for item in payload["inventory"]):
            fail("{} tar contains hard links, which ZIP cannot represent as hard links safely."
                 .format(component_key))
        tar_path = entry / "payload" / payload["filename"]
        for item in payload["inventory"]:
            destination = destination_prefix + item["path"]
            source = {"kind": "tar", "archive": tar_path, "member": item["path"],
                      "component": component_key}
            if item["type"] == "directory":
                plan.add(destination, "directory", item["mode"], source=source, explicit=True)
            elif item["type"] == "file":
                plan.add(destination, "file", item["mode"], size=item["size"], sha256=item["sha256"],
                         source=source)
            elif item["type"] == "symlink":
                plan.add(destination, "symlink", item["mode"], target=item["target"], source=source)
            else:
                fail("{} tar has unsupported member type {} at {}."
                     .format(component_key, item["type"], item["path"]))

    paths = set(plan.entries)
    if not all(name.startswith(plugin_prefix + "/") or name == plugin_prefix for name in paths):
        fail("Package source selection produced a path outside focuspoints.lrplugin/.")
    validate_release_plan(plan)
    return plan


def validate_release_plan(plan: PackagePlan) -> None:
    entries = plan.entries
    root = "focuspoints.lrplugin"

    def require(path: str, kind: str | None = None) -> dict:
        item = entries.get(path)
        if item is None or (kind is not None and item["type"] != kind):
            fail("Release package is missing required {}: {}.".format(kind or "path", path))
        return item

    require(root, "directory")
    top_files = {name.rsplit("/", 1)[-1] for name, item in entries.items()
                 if name.startswith(root + "/") and "/" not in name[len(root) + 1:] and item["type"] != "directory"}
    expected_top_files = {name.rsplit("/", 1)[-1] for name in entries
                          if name.startswith(root + "/") and "/" not in name[len(root) + 1:]
                          and name.lower().endswith(".lua")}
    expected_top_files.update(("FocusMaskResize.py", "ExifTool.config"))
    if top_files != expected_top_files:
        fail("Unexpected or missing production top-level files: {}."
             .format(sorted(top_files.symmetric_difference(expected_top_files))))
    top_dirs = {name[len(root) + 1:] for name, item in entries.items()
                if name.startswith(root + "/") and "/" not in name[len(root) + 1:]
                and item["type"] == "directory"}
    if top_dirs != {"assets", "focus_points", "bin"}:
        fail("Unexpected or missing plugin top-level directories: {}."
             .format(sorted(top_dirs.symmetric_difference({"assets", "focus_points", "bin"}))))

    bin_root = root + "/bin"
    bin_children = {name[len(bin_root) + 1:] for name, item in entries.items()
                    if name.startswith(bin_root + "/") and "/" not in name[len(bin_root) + 1:]}
    if bin_children != {"exiftool.exe", "exiftool_files", "exiftool", "ImageMagick", "FocusMaskProcessor"}:
        fail("Unexpected or missing bin resources: {}."
             .format(sorted(bin_children.symmetric_difference(
                 {"exiftool.exe", "exiftool_files", "exiftool", "ImageMagick", "FocusMaskProcessor"}))))

    required = {
        root + "/Info.lua": "file",
        root + "/FocusMaskResize.py": "file",
        root + "/ExifTool.config": "file",
        root + "/bin/exiftool.exe": "file",
        root + "/bin/exiftool_files": "directory",
        root + "/bin/exiftool/exiftool": "file",
        root + "/bin/exiftool/lib": "directory",
        root + "/bin/ImageMagick/magick.exe": "file",
        root + "/bin/FocusMaskProcessor/windows-x86_64/FocusMaskProcessor.exe": "file",
        root + "/bin/FocusMaskProcessor/windows-x86_64/_internal": "directory",
        root + "/bin/FocusMaskProcessor/macos-arm64/FocusMaskProcessor": "file",
        root + "/bin/FocusMaskProcessor/macos-arm64/_internal": "directory",
        root + "/bin/ImageMagick/macos-arm64/bin/magick": "file",
        root + "/bin/ImageMagick/macos-arm64/etc/ImageMagick-7/policy.xml": "file",
        root + "/bin/ImageMagick/macos-arm64/share/ImageMagick-7/configure.xml": "file",
    }
    for path, kind in required.items():
        require(path, kind)
    for path in (root + "/assets", root + "/focus_points"):
        require(path, "directory")
        if not any(name.startswith(path + "/") and item["type"] != "directory"
                   for name, item in entries.items()):
            fail("Required release resource tree is empty: {}.".format(path))
    for path in (
        root + "/bin/FocusMaskProcessor/windows-x86_64/_internal",
        root + "/bin/FocusMaskProcessor/macos-arm64/_internal",
        root + "/bin/exiftool_files",
        root + "/bin/exiftool/lib",
    ):
        if not any(name.startswith(path + "/") and item["type"] == "file"
                   for name, item in entries.items()):
            fail("Required release resource directory is empty: {}.".format(path))

    for component_key in ("macos-focusmask", "macos-imagemagick"):
        component = COMPONENTS[component_key]
        prefix = (root + "/bin/FocusMaskProcessor/" if component_key == "macos-focusmask"
                  else root + "/bin/ImageMagick/")
        for required_path in component["required"]:
            destination = prefix + required_path
            expected_kind = "directory" if required_path in (
                "macos-arm64/_internal", "macos-arm64/etc/ImageMagick-7",
                "macos-arm64/share/ImageMagick-7",
            ) else "file"
            require(destination, expected_kind)
    if not require(root + "/bin/FocusMaskProcessor/macos-arm64/FocusMaskProcessor")["mode"] & 0o111:
        fail("macOS Focus Mask executable bit is missing in the release plan.")
    if not require(root + "/bin/ImageMagick/macos-arm64/bin/magick")["mode"] & 0o111:
        fail("macOS ImageMagick executable bit is missing in the release plan.")
    if not require(root + "/bin/exiftool/exiftool")["mode"] & 0o111:
        fail("macOS ExifTool launcher executable bit is missing in the release plan.")

    processor_dirs = {name[len(root + "/bin/FocusMaskProcessor/"):] for name, item in entries.items()
                      if name.startswith(root + "/bin/FocusMaskProcessor/")
                      and "/" not in name[len(root + "/bin/FocusMaskProcessor/"):]
                      and item["type"] == "directory"}
    if processor_dirs != {"windows-x86_64", "macos-arm64"}:
        fail("Unexpected or missing processor architecture directories: {}.".format(sorted(processor_dirs)))

    forbidden = ("docs", ".idea", ".editorconfig", ".emmyrc.json", "build", ".gitignore",
                 "_debug.txt", "ahk", ".git", "__pycache__", "tests", "test")
    for name in entries:
        relative = name[len(root) + 1:] if name.startswith(root + "/") else ""
        first = relative.split("/", 1)[0]
        if first in forbidden:
            fail("Excluded development content is present in release plan: {}.".format(name))


def capture_package_timestamp() -> dt.datetime:
    return dt.datetime.now().astimezone()


def zip_timestamp_from_local(package_time: dt.datetime) -> tuple[int, int, int, int, int, int]:
    if not 1980 <= package_time.year <= 2107:
        fail("Package date is outside the ZIP timestamp range: {}.".format(package_time.isoformat()))
    # ZIP's DOS timestamp stores seconds in two-second increments.
    return (package_time.year, package_time.month, package_time.day, package_time.hour,
            package_time.minute, package_time.second // 2 * 2)


def package_zip_info(archive: zipfile.ZipFile, path: str, kind: str, mode: int, zip_timestamp: tuple) -> zipfile.ZipInfo:
    # Keep component inventories and link resolution relative to the plugin.
    root = Path(archive.filename).stem
    name = root + ("/" + path if path else "") + ("/" if kind == "directory" else "")
    info = zipfile.ZipInfo(name, date_time=zip_timestamp)
    info.create_system = 3
    info.compress_type = zipfile.ZIP_STORED if kind == "directory" else zipfile.ZIP_DEFLATED
    file_type = {"directory": stat.S_IFDIR, "file": stat.S_IFREG, "symlink": stat.S_IFLNK}[kind]
    info.external_attr = ((file_type | (mode & 0o777)) << 16)
    if kind == "directory":
        info.external_attr |= 0x10
    return info


def zip_write_symlink(archive: zipfile.ZipFile, entry: dict, target_bytes: bytes, zip_timestamp: tuple) -> None:
    expected = entry["target"].encode("utf-8", "surrogateescape")
    if target_bytes != expected:
        fail("Symbolic link target changed while packaging {}.".format(entry["path"]))
    archive.writestr(package_zip_info(archive, entry["path"], "symlink", entry["mode"], zip_timestamp), target_bytes)
    entry["zip_size"] = len(target_bytes)


def zip_write_stream(archive: zipfile.ZipFile, entry: dict, source, zip_timestamp: tuple, expected_sha: str | None = None,
                     expected_size: int | None = None) -> tuple[str, int]:
    digest = hashlib.sha256()
    size = 0
    info = package_zip_info(archive, entry["path"], "file", entry["mode"], zip_timestamp)
    with archive.open(info, "w", force_zip64=True) as destination:
        while True:
            block = source.read(1024 * 1024)
            if not block:
                break
            destination.write(block)
            digest.update(block)
            size += len(block)
    sha = digest.hexdigest()
    if expected_size is not None and size != expected_size:
        fail("File size changed while packaging {} (expected {}, found {})."
             .format(entry["path"], expected_size, size))
    if expected_sha is not None and sha != expected_sha:
        fail("File SHA-256 changed while packaging {}.".format(entry["path"]))
    entry["size"] = size
    entry["sha256"] = sha
    return sha, size


def zip_write_git_blob(archive: zipfile.ZipFile, entry: dict, zip_timestamp: tuple) -> None:
    source = entry["source"]
    try:
        process = subprocess.Popen(
            ["git", "cat-file", "blob", source["oid"]], cwd=source["repo"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
    except OSError as error:
        fail("Unable to read Git blob for {}: {}".format(entry["path"], error))
    try:
        with process.stdout:
            zip_write_stream(archive, entry, process.stdout, zip_timestamp)
        stderr = process.stderr.read().decode("utf-8", errors="replace") if process.stderr else ""
        if process.stderr:
            process.stderr.close()
        code = process.wait()
        if code:
            fail("git cat-file failed for {}: {}".format(entry["path"], stderr.strip()))
    except Exception:
        process.kill()
        process.wait()
        raise


def create_package_zip(zip_path: Path, plan: PackagePlan, components: dict[str, tuple[Path, dict]],
                       zip_timestamp: tuple) -> None:
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, allowZip64=True) as archive:
        archive.writestr(package_zip_info(archive, "", "directory", 0o755, zip_timestamp), b"")
        for entry in sorted((item for item in plan.entries.values() if item["type"] == "directory"),
                            key=lambda item: item["path"]):
            archive.writestr(package_zip_info(archive, entry["path"], "directory", entry["mode"], zip_timestamp), b"")

        for entry in sorted((item for item in plan.entries.values()
                             if item["type"] != "directory" and item["source"]["kind"] != "tar"),
                            key=lambda item: item["path"]):
            source = entry["source"]
            if entry["type"] == "symlink":
                if source["kind"] == "literal":
                    target_bytes = source["data"]
                else:
                    fail("Unsupported non-tar symlink source for {}.".format(entry["path"]))
                zip_write_symlink(archive, entry, target_bytes, zip_timestamp)
            elif source["kind"] == "git":
                zip_write_git_blob(archive, entry, zip_timestamp)
            elif source["kind"] == "file":
                with source["path"].open("rb") as stream:
                    zip_write_stream(archive, entry, stream, zip_timestamp, entry["sha256"], entry["size"])
            else:
                fail("Unsupported file source for {}.".format(entry["path"]))

        component_prefixes = {
            "macos-focusmask": "focuspoints.lrplugin/bin/FocusMaskProcessor/",
            "macos-imagemagick": "focuspoints.lrplugin/bin/ImageMagick/",
        }
        # Layout 2 has already staged all TAR files and literal symlink targets.
        for component_key, destination_prefix in component_prefixes.items():
            if not components:
                break
            entry_path, manifest = components[component_key]
            tar_path = entry_path / "payload" / manifest["payload"]["filename"]
            expected = {item["path"]: item for item in manifest["payload"]["inventory"]}
            seen = set()
            try:
                tar = tarfile.open(tar_path, "r:gz")
            except (OSError, tarfile.TarError) as error:
                fail("Unable to read cached {} tar archive: {}".format(component_key, error))
            with tar:
                for member in tar.getmembers():
                    name = validate_rel_path(member.name, allow_directory_suffix=True)
                    item = expected.get(name)
                    if item is None or name in seen:
                        fail("Unexpected or duplicate tar member while packaging {}: {}.".format(component_key, name))
                    seen.add(name)
                    destination = destination_prefix + name
                    zip_entry = plan.entries[destination]
                    mode = member.mode & 0o777
                    if mode != zip_entry["mode"]:
                        fail("Tar mode changed while packaging {}.".format(destination))
                    if member.isdir():
                        if zip_entry["type"] != "directory":
                            fail("Tar member type changed while packaging {}.".format(destination))
                    elif member.issym():
                        if zip_entry["type"] != "symlink" or member.linkname != zip_entry["target"]:
                            fail("Tar symlink changed while packaging {}.".format(destination))
                        zip_write_symlink(archive, zip_entry, member.linkname.encode("utf-8", "surrogateescape"), zip_timestamp)
                    elif member.isfile():
                        if zip_entry["type"] != "file":
                            fail("Tar member type changed while packaging {}.".format(destination))
                        stream = tar.extractfile(member)
                        if stream is None:
                            fail("Unable to read tar member while packaging {}.".format(destination))
                        with stream:
                            zip_write_stream(archive, zip_entry, stream, zip_timestamp, item["sha256"], item["size"])
                    else:
                        fail("Unsupported tar member type while packaging {}: {}.".format(destination, name))
            if seen != set(expected):
                fail("Cached {} tar inventory changed while packaging.".format(component_key))


def resolve_package_zip_link(path: str, entries: dict[str, dict], active_links=None) -> tuple[str, str]:
    active_links = set() if active_links is None else set(active_links)
    pending = path.split("/")
    resolved = []
    while pending:
        part = pending.pop(0)
        if part in ("", "."):
            continue
        if part == "..":
            if not resolved:
                fail("ZIP symbolic link escapes the package root: {}.".format(path))
            resolved.pop()
            continue
        candidate = "/".join(resolved + [part])
        item = entries.get(candidate)
        if item is None:
            fail("ZIP symbolic link target does not exist: {}.".format(candidate))
        if item["type"] == "symlink":
            if candidate in active_links:
                fail("Circular ZIP symbolic link at {}.".format(candidate))
            target = item["target"]
            if not target or target.startswith("/") or "\\" in target:
                fail("Unsafe ZIP symbolic link target at {}.".format(candidate))
            target_path = posixpath.normpath(posixpath.join(posixpath.dirname(candidate), target))
            allowed_root = "focuspoints.lrplugin"
            if candidate.startswith("focuspoints.lrplugin/bin/FocusMaskProcessor/macos-arm64/"):
                allowed_root = "focuspoints.lrplugin/bin/FocusMaskProcessor/macos-arm64"
            elif candidate.startswith("focuspoints.lrplugin/bin/ImageMagick/macos-arm64/"):
                allowed_root = "focuspoints.lrplugin/bin/ImageMagick/macos-arm64"
            if target_path != allowed_root and not target_path.startswith(allowed_root + "/"):
                fail("ZIP symbolic link escapes its distribution at {}.".format(candidate))
            active_links.add(candidate)
            pending = target_path.split("/") + pending
            resolved = []
            continue
        if pending and item["type"] != "directory":
            fail("ZIP symbolic link path traverses a non-directory member: {}.".format(candidate))
        resolved.append(part)
    final = "/".join(resolved)
    item = entries.get(final)
    if item is None:
        fail("ZIP symbolic link target does not exist: {}.".format(final))
    return final, item["type"]


def validate_release_zip(zip_path: Path, plan: PackagePlan,
                         components: dict[str, tuple[Path, dict]]) -> dict:
    try:
        archive = zipfile.ZipFile(zip_path, "r")
    except (OSError, zipfile.BadZipFile) as error:
        fail("Unable to reopen generated release ZIP: {}".format(error))
    actual = {}
    with archive:
        bad_member = archive.testzip()
        if bad_member is not None:
            fail("Release ZIP CRC validation failed at {}.".format(bad_member))
        root = zip_path.stem
        names = set()
        case_keys = set()
        for info in archive.infolist():
            name = validate_windows_zip_member_name(info.filename)
            if name in names:
                fail("Duplicate release ZIP entry: {}.".format(name))
            names.add(name)
            if name.casefold() in case_keys:
                fail("Case-insensitive release ZIP path conflict at {}.".format(name))
            case_keys.add(name.casefold())
            if info.create_system != 3:
                fail("ZIP entry lacks Unix attributes: {}.".format(name))
            raw_mode = (info.external_attr >> 16) & 0xFFFF
            file_type = stat.S_IFMT(raw_mode)
            if info.is_dir() or file_type == stat.S_IFDIR:
                kind = "directory"
                mode = raw_mode & 0o777
                sha, size, target = None, 0, None
            elif file_type == stat.S_IFLNK:
                kind = "symlink"
                mode = raw_mode & 0o777
                target_bytes = archive.read(info.filename)
                try:
                    target = target_bytes.decode("utf-8", "surrogateescape")
                except UnicodeDecodeError as error:
                    fail("ZIP symlink target is not valid UTF-8 at {}: {}".format(name, error))
                sha, size = None, 0
            elif file_type in (0, stat.S_IFREG):
                kind = "file"
                mode = raw_mode & 0o777
                target = None
                digest = hashlib.sha256()
                size = 0
                with archive.open(info, "r") as stream:
                    for block in iter(lambda: stream.read(1024 * 1024), b""):
                        digest.update(block)
                        size += len(block)
                sha = digest.hexdigest()
            else:
                fail("Unsupported Unix entry type in release ZIP: {}.".format(name))
            if name == root:
                if not info.is_dir() or raw_mode != (stat.S_IFDIR | 0o755) or info.file_size:
                    fail("Invalid release ZIP parent directory.")
                continue
            if not name.startswith(root + "/"):
                fail("Unexpected release ZIP root: {}.".format(name))
            name = name[len(root) + 1:]
            expected = plan.entries.get(name)
            if expected is None:
                fail("Unexpected release ZIP entry: {}.".format(name))
            if (kind, mode) != (expected["type"], expected["mode"]):
                fail("Release ZIP type or mode mismatch at {}.".format(name))
            if kind == "file" and (size != expected["size"] or sha != expected["sha256"]):
                fail("Release ZIP content mismatch at {}.".format(name))
            if kind == "symlink" and target != expected["target"]:
                fail("Release ZIP symlink target mismatch at {}.".format(name))
            actual[name] = {"path": name, "type": kind, "mode": mode,
                            "size": size, "sha256": sha, "target": target}
        if actual.keys() != plan.entries.keys():
            missing = sorted(plan.entries.keys() - actual.keys())
            fail("Release ZIP is missing planned entries: {}.".format(missing[:12]))
        if root not in names or actual.get("focuspoints.lrplugin", {}).get("type") != "directory" or any(
                n != "focuspoints.lrplugin" and not n.startswith("focuspoints.lrplugin/") for n in actual):
            fail("Release ZIP must contain the ZIP stem directory with only focuspoints.lrplugin/ inside.")

    symlink_count = 0
    for name, item in actual.items():
        if item["type"] != "symlink":
            continue
        symlink_count += 1
        target_path = posixpath.normpath(posixpath.join(posixpath.dirname(name), item["target"]))
        if target_path != "focuspoints.lrplugin" and not target_path.startswith("focuspoints.lrplugin/"):
            fail("Release ZIP symlink escapes the plugin root at {}.".format(name))
        _, target_type = resolve_package_zip_link(name, actual)
        if target_type not in ("file", "directory"):
            fail("Release ZIP symlink does not resolve to a file or directory: {}.".format(name))

    mac_tar_comparisons = 0
    for component_key, prefix in (
        ("macos-focusmask", "focuspoints.lrplugin/bin/FocusMaskProcessor/"),
        ("macos-imagemagick", "focuspoints.lrplugin/bin/ImageMagick/"),
    ):
        if not components:
            break
        _, manifest = components[component_key]
        for item in manifest["payload"]["inventory"]:
            packaged = actual[prefix + item["path"]]
            if (packaged["type"] != item["type"] or packaged["mode"] != item["mode"]
                    or (item["type"] == "file" and
                        (packaged["size"] != item["size"] or packaged["sha256"] != item["sha256"]))
                    or (item["type"] == "symlink" and packaged["target"] != item["target"])):
                fail("Packaged macOS member differs from cached tar inventory: {}.".format(prefix + item["path"]))
            mac_tar_comparisons += 1
    return {"zip_crc": "passed", "inventory_and_hashes": "passed",
            "required_resources": "passed", "macos_permissions_and_links": "passed",
            "macos_tar_members_compared": mac_tar_comparisons,
            "entry_count": len(names),
            "file_count": sum(item["type"] == "file" for item in actual.values()),
            "directory_count": 1 + sum(item["type"] == "directory" for item in actual.values()),
            "symlink_count": symlink_count,
            "native_macos_runtime_validation": "not performed"}


def publish_without_overwrite(source: Path, destination: Path) -> None:
    try:
        os.link(source, destination)
    except FileExistsError:
        fail("Refusing to overwrite existing release output: {}.".format(destination))
    except OSError as error:
        # Some Windows environments and sandboxed filesystems disallow hard links.
        # Fall back to an exclusive create; the source has already passed all
        # validation, and an incomplete destination is removed on any failure.
        try:
            with source.open("rb") as input_stream, destination.open("xb") as output_stream:
                shutil.copyfileobj(input_stream, output_stream, length=1024 * 1024)
                output_stream.flush()
                os.fsync(output_stream.fileno())
        except FileExistsError:
            fail("Refusing to overwrite existing release output: {}.".format(destination))
        except OSError as copy_error:
            try:
                destination.unlink()
            except FileNotFoundError:
                pass
            fail("Unable to publish output without overwrite at {}: {} (copy fallback: {})"
                 .format(destination, error, copy_error))
        if sha256_file(destination) != sha256_file(source):
            destination.unlink()
            fail("Published output verification failed at {}.".format(destination))
    try:
        source.unlink()
    except OSError:
        try:
            destination.unlink()
        except FileNotFoundError:
            pass
        raise


# Layout 2 only. The original schema 2 manifests lack an attempt field.
# These reviewed admission receipts bind the unchanged manifest bytes to the
# successful GitHub attempt (P5.1 run and upload records). No discovery by date.
ADMISSION = {
    "macos-exiftool": (None, "3fc64ccbc3c2c049dd900d356f035474c2fe230c3edc8bdbb677b8473d7300f3"),
    "windows-exiftool": (None, "9939a3b656e2bf78301ab76d03814612a665af5119c8c57c4c55148fd2f2e838"),
    "macos-focusmask": (2, "495ce46715eca52e88ba082114c7590bc6932b4b0a2efb777ac43b9767045b69"),
    "windows-focusmask": (1, "6f031bb29ecbe775c99b6f1b6fad17b614db6b27bc00752fa0182eca4369c3df"),
    "macos-imagemagick": (1, "4f04ecc48f239420a03ee30bb5f318487637a2274b7b29bca3881db364c0ac3d"),
    "windows-imagemagick": (1, "e8cef2b56bd009c61a778cc864106f9122551d24379b6681773c7b745154965e"),
}


def check_digest(path, expected):
    if not path.is_file() or sha256_file(path) != expected:
        fail(f"Missing file or SHA-256 mismatch: {path}")


def project_exiftool(key, version, blob):
    """One reader for import and locked packaging, including excluded members."""
    windows = key == "windows-exiftool"
    root, _, _ = exiftool_names(version, windows)
    seen, projected = {}, {}

    def register(paths, name, directory):
        prefix = ""
        for part in name.split("/"):
            if (re.search(r'[<>:"|?*\x00-\x1f]|[. ]$', part)
                    or re.fullmatch(r"(?i)(?:con|prn|aux|nul|com[1-9Ãƒâ€šÃ‚Â¹Ãƒâ€šÃ‚Â²Ãƒâ€šÃ‚Â³]|lpt[1-9Ãƒâ€šÃ‚Â¹Ãƒâ€šÃ‚Â²Ãƒâ€šÃ‚Â³]|conin\$|conout\$)",
                                    part.split(".")[0].rstrip())):
                fail(f"Unsafe ExifTool path: {name}")
            prefix = (prefix + "/" + part).lstrip("/")
            folded = prefix.casefold()
            kind = directory or prefix != name
            old = paths.get(folded)
            if old and (old[:2] != (prefix, kind) or (prefix == name and old[2])):
                fail(f"Conflicting ExifTool path: {name}")
            paths[folded] = (prefix, kind, prefix == name or bool(old and old[2]))

    data, original, inventory = {}, [], []
    with (zipfile.ZipFile(io.BytesIO(blob)) if windows else
          tarfile.open(fileobj=io.BytesIO(blob), mode="r:gz")) as archive:
        for member in (archive.infolist() if windows else archive):
            if windows:
                directory = member.is_dir()
                mode = member.external_attr >> 16
                if (member.orig_filename != member.filename or member.flag_bits & 1
                        or not (stat.S_ISDIR(mode) if directory else stat.S_ISREG(mode))):
                    fail("Invalid upstream ZIP member")
                raw = member.filename
            else:
                directory, mode, raw = member.isdir(), member.mode, member.name
                if not (directory or member.isfile()):
                    fail("Invalid upstream TAR member")
            name = validate_rel_path(raw, allow_directory_suffix=directory)
            register(seen, name, directory)
            if (name == root and not directory) or (name != root and not name.startswith(root + "/")):
                fail("Unexpected ExifTool root")
            content = b"" if directory else (archive.read(member) if windows
                                              else archive.extractfile(member).read())
            item = dict(path=name, mode=stat.S_IMODE(mode), size=len(content),
                        type="directory" if directory else "file",
                        sha256=None if directory else im_hash(content))
            original.append(item)
            rel = name[len(root) + 1:]
            if not rel or not (windows or rel in ("lib", "exiftool", "README") or rel.startswith("lib/")):
                continue
            if windows and rel == "exiftool.exe":
                fail("Expected upstream (-k) launcher")
            if windows and rel == "exiftool(-k).exe":
                rel = "exiftool.exe"
            register(projected, rel, directory)
            if not windows and item["mode"] != (0o755 if directory or rel == "exiftool" else 0o644):
                fail(f"Unexpected Perl permissions: {rel}")
            inventory.append(dict(item, path=rel, target=None))
            if not directory:
                data[rel] = content
    spec = CATALOG[key]
    dirs = {i["path"] for i in inventory if i["type"] == "directory"}
    if not set(spec["files"]) <= data.keys() or not set(spec["directories"]) <= dirs:
        fail(f"Incomplete ExifTool component: {key}")
    base = "exiftool_files/" if windows else ""
    for path, variable in ((base + "lib/Image/ExifTool.pm", rb"\$VERSION"),
                           (base + "exiftool.pl" if windows else "exiftool", rb"my\s+\$version")):
        found = re.findall(rb"^" + variable + rb"""\s*=\s*['"]([^'"]+)['"]\s*;""",
                           data.get(path, b""), re.M)
        if found != [version.encode()]:
            fail(f"ExifTool version mismatch: {path}")
    if windows:
        if not {"exiftool_files/readme_windows.txt", "exiftool_files/windows_exiftool.txt"} <= data.keys():
            fail("Missing Windows ExifTool documentation")
        libraries = set(re.findall(rb"perl[0-9]+\.dll", data[base + "perl.exe"].lower()))
        if len(libraries) != 1:
            fail("Missing or ambiguous Perl runtime dependency")
        for path in ("exiftool.exe", base + "perl.exe", base + libraries.pop().decode()):
            exe = data.get(path, b"")
            offset = int.from_bytes(exe[60:64], "little")
            if exe[:2] != b"MZ" or exe[offset:offset+6] != b"PE\x00\x00\x64\x86":
                fail(f"Expected x64 PE launcher: {path}")
    return original, sorted(inventory, key=lambda x: x["path"]), data


def exiftool_archive(directory, key, version):
    _, filename, checks = exiftool_names(version, key == "windows-exiftool")
    blob = (directory / filename).read_bytes()
    lines = (directory / checks).read_text(encoding="utf-8").splitlines()
    prefix = f"SHA2-256({filename})="
    if [line for line in lines if line.startswith(prefix)] != [prefix + " " + im_hash(blob)]:
        fail(f"Missing, duplicate or wrong published checksum for {filename}")
    return blob


def exiftool_payload(entry, key, record):
    pin = record["pin"]
    source = pin["source"]
    version = source["version"]
    _, filename, checks = exiftool_names(version, key == "windows-exiftool")
    if {x.name for x in entry.iterdir()} != {filename, "Verified.csv", "manifest.json", checks}:
        fail(f"Unexpected upstream entry contents: {entry}")
    check_digest(entry / "Verified.csv", record["reference_sha256"])
    check_digest(entry / checks, record["checksum_sha256"])
    blob = exiftool_archive(entry, key, version)
    if im_hash(blob) != source["archive_sha256"] or source["archive_sha256"] != pin["payload_sha256"]:
        fail(f"Invalid upstream archive: {filename}")
    original, inventory, data = project_exiftool(key, version, blob)

    compare_inventory(record["original"], original, compare_modes=True)
    compare_inventory(record["inventory"], inventory, compare_modes=True)
    if tree_digest(inventory) != pin["distribution_sha256"]:
        fail("ExifTool distribution digest mismatch")
    return pin, inventory, data


def signed_macos_component(cache, key, original, requested):
    """Select an admitted derivative only after authenticating the original Actions entry."""
    family = CATALOG[key]["family"]
    digest = requested["distribution_sha256"]
    _digest(digest)
    entry = cache / "components" / family / "macos-arm64-signed" / digest
    if entry.resolve() != entry or not entry.is_dir():
        fail(f"Missing or redirected signed {family} entry")
    filename = family + "-macos-arm64-signed.tar.gz"
    expected = {"manifest.json", "payload", "payload/" + filename}
    if key == "macos-focusmask":
        expected.add("evidence.zip")
    if {i["path"] for i in windows_payload_inventory(entry)} != expected:
        fail(f"Unexpected signed {family} cache contents")
    raw = (entry / "manifest.json").read_bytes()
    receipts = {
        "macos-imagemagick": "c8c1dcfc433360db36f1cfd4f0227f984349b93f74018f511fbdc0ad72410636",
        "macos-focusmask": "97d4c37c9e5092edeab8c85b30a75a605b318b97ac968988e1674238744439a6",
    }
    if im_hash(raw) != receipts[key]:
        fail(f"Signed {family} admission receipt mismatch")
    record = json.loads(raw, object_pairs_hook=_unique_json)
    if key == "macos-focusmask":
        check_digest(entry / "evidence.zip", record["evidence"]["sha256"])
    payload = record["payload"]
    if (record["origin"] != original or payload["sha256"] != digest or payload["filename"] != filename
            or record["origin_manifest_sha256"] != ADMISSION[key][1]):
        fail(f"Signed {family} origin or archive conflict")
    archive = entry / "payload" / filename
    check_digest(archive, digest)
    items = inspect_macos_tar(archive, COMPONENTS[key])
    compare_inventory(payload["inventory"], items, compare_modes=True)
    prefix = original["platform"] + "/"
    relative = [dict(i, path=i["path"].removeprefix(prefix)) for i in items
                if i["path"] != original["platform"]]
    pin = dict(original, distribution_sha256=digest, configuration="developer-id",
               transformations=["select:developer-id-tar"])
    return pin, relative, archive



def locked_payload(cache, key, requested):
    """Authenticate one entry. Return independently verified pin, members and file bytes."""
    spec = CATALOG[key]
    src = requested["source"]
    root = cache / "components" / spec["family"] / spec["platform"]
    if spec["source_kind"] == "upstream":
        exiftool_names(src["version"], spec["host"] == "windows")
        entry = root / src["version"]
    else:
        if key == IM_KEY:
            if requested["configuration"] != "D-system":
                fail("Only D-system is qualified for locked packaging")
            root = root / "D"
        entry = root / (src["run_id"] + "-" + src["commit"])
    if entry.resolve() != entry or not entry.is_dir():
        fail(f"Missing or redirected component entry: {entry}")
    attempt, manifest_hash = ADMISSION[key]
    # M6.5c admission receipt. Keep the previous receipt for historical locks.
    if key == "windows-focusmask" and src["run_id"] == "50662076097":
        attempt, manifest_hash = 1, "954feab8a93b84b66f67ca799652cfe1f99fb693826b62305899e19962ca7961"
    if spec["source_kind"] == "upstream":
        manifest_hash = src.get("manifest_sha256", manifest_hash)
    check_digest(entry / "manifest.json", manifest_hash)
    if spec["source_kind"] == "upstream":
        windows_payload_inventory(entry)  # Reject linked files and directories.
        record = json.loads((entry / "manifest.json").read_bytes(), object_pairs_hook=_unique_json)
        pin, items, data = exiftool_payload(entry, key, record)
        if "manifest_sha256" in src:
            pin["source"]["manifest_sha256"] = manifest_hash
        return pin, items, data

    record = verify_build8(entry, "D") if key == IM_KEY else verify_entry(entry)
    payload = record["payload"]
    items = payload["inventory"]
    if key == IM_KEY:
        outer = record["artifacts"][0]
        artifact_id = outer["id"]
        if record["attempt"] != attempt or record["variant"] != "D":
            fail("Invalid Build 8 provenance")
    else:
        outer = record["original_artifact"]
        artifact_id = record["artifact_id"]
    if (record["repository"] != REPOSITORY or record["branch"] != BRANCH
            or record["workflow_path"] != spec["workflow_path"]):
        fail("Unexpected Actions provenance")
    source = dict(run_id=record["workflow_run_id"], attempt=attempt, artifact_id=artifact_id,
                  artifact_name=record["artifact_name"], commit=record["build_commit_sha"],
                  archive_sha256=outer["sha256"], variant=record.get("variant"))
    pin = {field: spec[field] for field in ("component_id", "family", "platform", "source_kind")}
    config = "D-system" if key == IM_KEY else "original"
    pin.update(source=source, payload_sha256=payload["sha256"], configuration=config,
               transformations=list(spec["configurations"][config]),
               compatibility={i["path"]: i["git_blob_sha"] for i in record["build_inputs"]})
    data = {}
    if key == IM_KEY:
        files = im_zip((entry / "original.zip").read_bytes(), {i["path"] for i in items})
        prefix = spec["platform"] + "/"
        if prefix + "bin/vcomp140.dll" not in files or len(files) != 17:
            fail("Missing original D runtime")
        for path, content in files.items():
            if not path.startswith(prefix):
                fail("Unexpected D payload prefix")
            if path != prefix + "bin/vcomp140.dll":
                data[path[len(prefix):]] = content
        items = [dict(path=n, type="file", size=len(b), sha256=im_hash(b), target=None)
                 for n, b in data.items()]
        pin["distribution_sha256"] = tree_digest(items)
    else:
        wrapper = entry / outer["filename"]
        check_digest(wrapper, outer["sha256"])
        if wrapper.stat().st_size != outer["size"]:
            fail("Wrong original artifact length")
        if key == "windows-focusmask":
            compare_inventory(items, windows_artifact_inventory(wrapper), compare_modes=True)
            data = {i["path"]: entry / "payload" / i["path"] for i in items if i["type"] == "file"}
        else:
            # Hash the sole inner TAR directly. verify_entry checked the retained
            # TAR against its inventory, including Unix modes and link targets.
            with zipfile.ZipFile(wrapper) as z:
                if z.namelist() != [payload["filename"]]:
                    fail("Unexpected original macOS wrapper contents")
                with z.open(payload["filename"]) as stream:
                    if sha256_stream(stream) != (payload["sha256"], payload["size"]):
                        fail("Original macOS payload mismatch")
            prefix = spec["platform"] + "/"
            if any(not i["path"].startswith(prefix) and i["path"] != spec["platform"] for i in items):
                fail("Unexpected macOS payload prefix")
            items = [dict(i, path=i["path"][len(prefix):]) for i in items
                     if i["path"] != spec["platform"]]
            data = entry / "payload" / payload["filename"]
        pin["distribution_sha256"] = payload["sha256"]
        if key in ("macos-focusmask", "macos-imagemagick") and requested["configuration"] == "developer-id":
            return signed_macos_component(cache, key, pin, requested)
    return pin, items, data


def stage_common(repo, commit, stage, plan):
    """Batch read only common, tracked blobs. No Git bin path enters layout 2."""
    records = git_tree_records(repo, commit)
    selected = {}
    for rel, item in records.items():
        if rel.split("/")[0].casefold() == "bin" or not source_file_is_in_release(rel):
            continue
        if item["type"] != "blob" or item["mode"] not in ("100644", "100755"):
            fail(f"Unexpected common source type: {rel}")
        if rel in ("Require.lua", "Profiler.lua") or rel.casefold().startswith("test_"):
            fail(f"Development-only file: {rel}")
        selected[rel] = item
    if not {"Info.lua", "PlatformUtils.lua", "FocusMaskResize.py", "ExifTool.config"} <= selected.keys():
        fail("Incomplete common plugin sources")
    for tree in ("assets/", "focus_points/"):
        if not any(n.startswith(tree) for n in selected):
            fail(f"Missing common source tree {tree}")
    request = "".join(i["oid"] + "\n" for i in selected.values()).encode()
    blobs = io.BytesIO(subprocess.check_output(["git", "cat-file", "--batch"], cwd=repo, input=request))
    for rel, item in selected.items():
        oid, kind, size = blobs.readline().split()
        content = blobs.read(int(size))
        if (oid.decode() != item["oid"] or kind != b"blob" or len(content) != int(size)
                or blobs.read(1) != b"\n"):
            fail(f"Invalid Git response for {rel}")
        stage_member(stage, plan, item["path"], dict(type="file", mode=int(item["mode"], 8) & 0o777,
                                                    size=len(content), sha256=im_hash(content)), content)


def stage_member(stage, plan, name, item, data=None):
    kind = item["type"]
    mode = item.get("mode") or (0o755 if kind == "directory" or name.endswith(".exe") else 0o644)
    if kind == "symlink":
        # No host symlink creation or dereferencing. Keep the exact link in the plan.
        target = item["target"]
        plan.add(name, kind, mode, target=target,
                 source={"kind": "literal", "data": target.encode("utf-8", "surrogateescape")})
        return
    path = stage / name
    plan.add(name, kind, mode, size=item["size"], sha256=item["sha256"], explicit=True,
             source={"kind": "file", "path": path})
    if kind == "directory":
        path.mkdir(parents=True, exist_ok=True)
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("xb") as output:
        if isinstance(data, bytes):
            output.write(data)
        elif isinstance(data, Path):
            with data.open("rb") as stream:
                shutil.copyfileobj(stream, output)
        else:
            shutil.copyfileobj(data, output)
    check_digest(path, item["sha256"])


def stage_locked_component(stage, plan, key, items, data):
    spec = CATALOG[key]
    root = "focuspoints.lrplugin/" + spec["destination"] + "/"
    by_name = {i["path"]: i for i in items}
    if len(by_name) != len(items):
        fail(f"Duplicate entries for {key}")
    if isinstance(data, Path):
        with tarfile.open(data, "r:gz") as tar:
            for member in tar:
                if member.name == spec["platform"] and member.isdir():
                    plan.add(root[:-1], "directory", member.mode, explicit=True)
                    continue
                rel = member.name.removeprefix(spec["platform"] + "/")
                item = by_name.pop(rel, None)
                if item is None or member.mode & 0o777 != item["mode"]:
                    fail("Unexpected staged TAR member")
                stream = tar.extractfile(member) if member.isfile() else None
                stage_member(stage, plan, root + rel, item, stream)
        if by_name:
            fail("Incomplete staged TAR")
    else:
        for rel, item in by_name.items():
            stage_member(stage, plan, root + rel, item, data.get(rel))
    for kind, names in (("file", spec["files"]), ("directory", spec["directories"])):
        for name in names:
            if plan.entries.get(root + name, {}).get("type") != kind:
                fail(f"Missing {key} {kind}: {name}")


def prepare_locked(repo, commit, cache, platform, stage):
    lock = read_lock(repo, commit)
    check_lock_inputs(repo, commit, lock, platform)
    plan = PackagePlan()
    stage_common(repo, commit, stage, plan)
    selector = "focuspoints.lrplugin/PlatformUtils.lua"
    if (stage / selector).read_bytes().splitlines().count(b"local activeLayout = 2") != 1:
        fail("Selected Git runtime is not configured for layout 2")

    def lookup(key, requested):
        actual, items, data = locked_payload(cache, key, requested)
        if actual == requested:
            stage_locked_component(stage, plan, key, items, data)
        return [actual]

    locked_plan(lock, platform, lookup)
    selected = {k: lock["components"][k] for k in target_keys(platform)}
    return plan, selected




def command_package(args, repo_root: Path, cache_root: Path) -> None:
    platform = getattr(args, "platform", "combined")
    # Only explicit historical run IDs select the legacy packaging path.
    run_ids = (args.windows_run_id, args.macos_run_id, args.imagemagick_run_id)
    locked = getattr(args, "locked", False) or not any(value is not None for value in run_ids)
    if locked:
        if not args.source_revision or any(value is not None for value in run_ids):
            fail("Locked packaging requires an explicit source revision and no run IDs")
    elif platform != "combined":
        fail("Single-platform release packaging is disabled until layout 2 is qualified")
    elif not all(run_ids):
        fail("Historical layout 1 requires all three run IDs")
    package_time = capture_package_timestamp()
    source_commit = resolve_git_commit(repo_root, args.source_revision or "HEAD")
    if locked:
        suffix = {"windows": "-Windows", "macos": "-macOS", "combined": ""}[platform]
        output = Path(args.output or f"Focus-Points-V4-PRE-M0.4{suffix}.zip").expanduser().resolve()
        if output.is_relative_to(cache_root.resolve()):
            fail("Locked output must be outside the component cache")
        output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=".fp-", dir=output.parent) as temp:
            plan, selected = prepare_locked(repo_root, source_commit, cache_root, platform, Path(temp))
            metadata = {}
            for key, pin in selected.items():
                source = pin["source"]
                metadata[key] = dict(pin, artifact_sha256=source["archive_sha256"])
                if pin["source_kind"] == "actions":
                    metadata[key].update(workflow_run_id=source["run_id"], build_commit_sha=source["commit"],
                                         workflow_event="workflow_dispatch", artifact_name=source["artifact_name"])
            extra = dict(layout=2, platform=platform, components=metadata,
                         lock_sha256=im_hash(subprocess.check_output(
                             ["git", "cat-file", "blob", source_commit + ":" + LOCK_PATH], cwd=repo_root)),
                         selector_sha256=plan.entries["focuspoints.lrplugin/PlatformUtils.lua"]["sha256"])
            return emit_package(output, source_commit, package_time, plan, {}, extra)

    # Pre-P2 revisions may have no selector. Never pair layout 2 code with layout 1 files.
    selector = "focuspoints.lrplugin/PlatformUtils.lua"
    if selector.split("/")[-1] in git_tree_records(repo_root, source_commit):
        code = subprocess.check_output(["git", "cat-file", "blob", source_commit + ":" + selector],
                                       cwd=repo_root)
        if b"local activeLayout = 2" in code.splitlines():
            fail("Historical run IDs cannot package layout 2 source")
    selected = {
        "windows-focusmask": args.windows_run_id,
        "macos-focusmask": args.macos_run_id,
        "macos-imagemagick": args.imagemagick_run_id,
    }
    components = {}
    incompatible = []
    for key in target_keys(platform, layout=1):
        run_id = selected[key]
        entry, manifest = select_cached_component(cache_root, key, str(run_id))
        try:
            mismatches = component_compatibility_mismatches(repo_root, source_commit, manifest)
        except PackageError as error:
            incompatible.append("{} run {}: {}".format(manifest["component_id"], run_id, error))
            print("UNVERIFIABLE {} run {} against source {}: {}"
                  .format(manifest["component_id"], run_id, source_commit, error), file=sys.stderr)
            components[key] = (entry, manifest)
            continue
        if mismatches:
            incompatible.append("{} run {}: changed inputs {}".format(
                manifest["component_id"], run_id, ", ".join(mismatches)))
            print("INCOMPATIBLE {} run {} built {}; changed inputs: {}"
                  .format(manifest["component_id"], run_id, manifest["build_commit_sha"],
                          ", ".join(mismatches)))
        else:
            print("COMPATIBLE {} run {} built {}; inputs match source {}."
                  .format(manifest["component_id"], run_id, manifest["build_commit_sha"], source_commit))
        components[key] = (entry, manifest)
    if incompatible:
        fail("Selected component compatibility check failed against {}: {}"
             .format(source_commit, " | ".join(incompatible)))

    plan = prepare_package_plan(repo_root, source_commit, components)
    output = Path(args.output or "Focus-Points-V4-Mask-PRE1.zip").expanduser().resolve()
    emit_package(output, source_commit, package_time, plan, components)


def emit_package(output, source_commit, package_time, plan, components, extra=None):
    zip_timestamp = zip_timestamp_from_local(package_time)
    if output.suffix.lower() != ".zip":
        fail("Release output must have a .zip extension: {}.".format(output))
    output.parent.mkdir(parents=True, exist_ok=True)
    manifest_path = Path(str(output) + ".manifest.json")
    if output.exists() or manifest_path.exists():
        fail("Release ZIP or adjacent manifest already exists; refusing to overwrite: {} / {}."
             .format(output, manifest_path))

    temp_dir = Path(tempfile.mkdtemp(prefix=".focuspoints-v4-package-", dir=output.parent))
    temp_zip = temp_dir / output.name
    temp_manifest = temp_dir / manifest_path.name
    published_manifest = False
    try:
        create_package_zip(temp_zip, plan, components, zip_timestamp)
        validation = validate_release_zip(temp_zip, plan, components)
        zip_digest = sha256_file(temp_zip)
        release_manifest = {
            "schema_version": 1,
            "package_name": output.name,
            "repository": REPOSITORY,
            "source_commit_sha": source_commit,
            "packaged_at": package_time.astimezone(dt.timezone.utc).isoformat(timespec="seconds"),
            "components": {
                key: {
                    "component_id": manifest["component_id"],
                    "workflow_run_id": manifest["workflow_run_id"],
                    "build_commit_sha": manifest["build_commit_sha"],
                    "workflow_event": manifest["workflow_event"],
                    "artifact_name": manifest["artifact_name"],
                    "artifact_sha256": manifest["original_artifact"]["sha256"],
                    "payload_sha256": manifest["payload"]["sha256"],
                }
                for key, (_, manifest) in components.items()
            },
            "release_zip": {"filename": output.name, "size": temp_zip.stat().st_size,
                            "sha256": zip_digest},
            "validation": validation,
        }
        if extra is not None:
            release_manifest.update(extra)
            validation["macos_tar_members_compared"] = sum(
                name.startswith(("focuspoints.lrplugin/bin/FocusMaskProcessor/macos-arm64",
                                 "focuspoints.lrplugin/bin/ImageMagick/macos-arm64"))
                for name in plan.entries)
        write_manifest(temp_manifest, release_manifest)
        if output.exists() or manifest_path.exists():
            fail("Release output appeared during packaging; refusing to overwrite.")
        publish_without_overwrite(temp_manifest, manifest_path)
        published_manifest = True
        publish_without_overwrite(temp_zip, output)
        published_manifest = False
        print("Package created and structurally validated: {}".format(output))
        print("Release manifest: {}".format(manifest_path))
        print("ZIP SHA-256: {}".format(zip_digest))
        print("Validation: {}; macOS native runtime validation: not performed."
              .format(validation))
    except BaseException:
        if published_manifest:
            try:
                manifest_path.unlink()
            except FileNotFoundError:
                pass
        raise
    finally:
        shutil.rmtree(temp_dir, ignore_errors=True)


def add_cache_arg(parser) -> None:
    parser.add_argument(
        "--cache-dir", default=None, metavar="PATH",
        help="Cache root (default: {}). Must be outside the repository and plugin.".format(DEFAULT_CACHE),
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Import, list, and verify locally cached Focus-Points V4 Mask build artifacts.",
        epilog="GitHub provenance is authenticated during import. List, verify, and compatibility checks operate offline.",
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    importer = subparsers.add_parser("import", help="Import and verify one downloaded Actions artifact ZIP.")
    add_cache_arg(importer)
    importer.add_argument("--component", choices=tuple(COMPONENTS), required=True,
                          help="Component represented by the Actions artifact.")
    importer.add_argument("--run-id", required=True, help="GitHub Actions workflow run ID that created it.")
    importer.add_argument("--artifact-zip", required=True, metavar="PATH",
                          help="Original downloaded Actions artifact ZIP, before extracting it.")

    build8 = subparsers.add_parser("import-build8", help="Verify and preserve original Windows ImageMagick artifacts.")
    add_cache_arg(build8)
    build8.add_argument("--variant", choices=("B", "D"), required=True)
    build8.add_argument("--source", type=Path, required=True)

    listing = subparsers.add_parser("list", help="List and integrity-check cached components offline.")
    add_cache_arg(listing)
    listing.add_argument("--component", choices=tuple(COMPONENTS) + (IM_KEY,), help="Show only this component.")

    verifier = subparsers.add_parser("verify", help="Recheck manifests, hashes, inventories, and tar safety offline.")
    add_cache_arg(verifier)
    verifier.add_argument("--component", choices=tuple(COMPONENTS) + (IM_KEY,), help="Verify only this component; fails if absent.")

    compatibility = subparsers.add_parser(
        "compatibility", help="Compare cached build-input Git blobs with the local repository HEAD, offline."
    )
    add_cache_arg(compatibility)
    compatibility.add_argument("--component", choices=tuple(COMPONENTS) + (IM_KEY,),
                                help="Check only this component; checks all entries for it.")

    packager = subparsers.add_parser(
        "package", help="Build and structurally validate a release ZIP entirely offline."
    )
    add_cache_arg(packager)
    packager.add_argument("--platform", choices=TARGETS, default="combined")
    packager.add_argument("--locked", action="store_true", help="Require the committed lock (default without historical run IDs).")
    packager.add_argument("--windows-run-id", metavar="RUN_ID",
                          help="Cached Windows Focus Mask Processor workflow run ID.")
    packager.add_argument("--macos-run-id", metavar="RUN_ID",
                          help="Cached macOS Focus Mask Processor workflow run ID.")
    packager.add_argument("--imagemagick-run-id", metavar="RUN_ID",
                          help="Cached macOS ImageMagick workflow run ID.")
    packager.add_argument("--source-revision", metavar="REVISION",
                          help="Committed Git revision used as package source (legacy default: HEAD).")
    packager.add_argument("--output", metavar="ZIP_PATH",
                          help="Output ZIP path (default depends on layout and target); must not already exist.")
    subparsers.add_parser("verify-baseline", help="Verify pinned historical Windows ImageMagick Git blobs.")
    check = subparsers.add_parser("check-lock", help="Validate a committed lock without importing components.")
    check.add_argument("--source-revision", default="HEAD")
    check.add_argument("--platform", choices=TARGETS, default="combined")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        repo_root = repo_root_for_script()
        if args.command == "verify-baseline":
            print("Verified historical ImageMagick files:", len(baseline_files(repo_root)))
            return 0
        if args.command == "check-lock":
            commit = resolve_git_commit(repo_root, args.source_revision)
            lock = read_lock(repo_root, commit)
            check_lock_inputs(repo_root, commit, lock, args.platform)
            for key in target_keys(args.platform):
                print(key, lock["components"][key]["configuration"])
            return 0
        cache_root = cache_root_from_args(args.cache_dir, repo_root)
        if args.command == "import-build8":
            import_build8(cache_root, args.source, args.variant)
        elif args.command == "import":
            import_artifact(args, repo_root, cache_root)
        elif args.command == "list":
            command_list(args, repo_root, cache_root)
        elif args.command == "verify":
            command_verify(args, repo_root, cache_root)
        elif args.command == "compatibility":
            command_compatibility(args, repo_root, cache_root)
        elif args.command == "package":
            command_package(args, repo_root, cache_root)
        else:
            parser.error("Unknown command")
        return 0
    except PackageError as error:
        print("ERROR: {}".format(error), file=sys.stderr)
        return 1
    except (OSError, subprocess.SubprocessError, zipfile.BadZipFile, tarfile.TarError) as error:
        print("ERROR: {}".format(error), file=sys.stderr)
        return 1
    except (TypeError, KeyError, ValueError) as error:
        print("ERROR: Invalid cache or archive data: {}".format(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
