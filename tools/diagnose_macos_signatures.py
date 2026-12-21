"""Read-only signature probes. Only the optional F experiment signs a scratch copy."""
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tarfile
import traceback

import package_v4_mask as pkg

REPO = Path(__file__).resolve().parents[1]
PLUGIN = REPO / "focuspoints.lrplugin"
PROCESSOR = PLUGIN / "bin/FocusMaskProcessor"
WORK = Path(os.environ["RUNNER_TEMP"]) / "framework-probe"
LOG = WORK / "logs"
# Original PRE1 Actions transport ZIPs. Never trust a download by filename alone.
PRE1 = {
    "macos-focusmask": (16806764291, "7ff548b2a311777ae2de1f596c14b4489bbe7b81102a35bf9c892f37b3dc72ae"),
    "windows-focusmask": (16804066993, "dbe6509ace82ab36e7f1777f8068a7874029be8b10df7bf8fa4ba41b62b219e3"),
    "macos-imagemagick": (16741377075, "dee381d4db79b732596a0569d457950e1d6394b6d5ada2d2e0bc914f3fa34349"),
}


def record(stage, **fields):
    LOG.mkdir(parents=True, exist_ok=True)
    with (LOG / f"{stage}.jsonl").open("a", encoding="utf-8") as out:
        print(json.dumps(fields, ensure_ascii=False), file=out)


def probe(stage, label, *args, timeout=60):
    # Preserve stdout, stderr and the actual status even for expected rejections.
    args = list(map(str, args))
    try:
        result = subprocess.run(args, capture_output=True, timeout=timeout)
        rc, stdout, stderr = result.returncode, result.stdout, result.stderr
    except subprocess.TimeoutExpired as exc:
        rc, stdout, stderr = "timeout", exc.stdout or b"", exc.stderr or b""
    except OSError as exc:
        rc, stdout, stderr = "launch error", b"", str(exc).encode()
    record(stage, label=label, command=args, exit=rc,
           stdout=stdout.decode(errors="backslashreplace"), stderr=stderr.decode(errors="backslashreplace"))
    if label.startswith("primary"):
        print(stage, label, args[-1], rc, flush=True)
    return rc == 0


def signature(stage, label, path, assess=False):
    probe(stage, label + ".details", "/usr/bin/codesign", "-d", "--verbose=5", path)
    probe(stage, label + ".strict", "/usr/bin/codesign", "--verify", "--deep", "--strict", "--verbose=4", path)
    if assess:
        probe(stage, label + ".attributes", "/usr/bin/xattr", "-l", path)
        probe(stage, label + ".gatekeeper", "/usr/sbin/spctl", "--assess", "--type", "execute", "--verbose=4", path)


def inspect(stage, root):
    root = Path(root)
    fw = root if stage == "A" else root / "_internal/Python.framework"
    version = fw / "Versions/3.12"
    binary = version / "Python"
    record(stage, root=str(root), framework=str(fw))
    if stage != "A":
        signature(stage, "primary.processor", root / "FocusMaskProcessor", True)
    signature(stage, "primary.framework", fw, True)
    signature(stage, "primary.version", version)
    signature(stage, "primary.binary", binary, True)
    probe(stage, "primary.dependencies", "/usr/bin/otool", "-L", binary)
    probe(stage, "primary.plist", "/usr/bin/plutil", "-p", version / "Resources/Info.plist")
    # codesign can recognize a bundle even when handed its executable.
    # A byte-identical detached file makes the standalone comparison explicit.
    if binary.is_file():
        detached = WORK / stage / "detached" / "Python"
        detached.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(binary, detached)
        shutil.copymode(binary, detached)
        signature(stage, "primary.detached", detached)
    for detail in (version / "Resources/Info.plist", version / "_CodeSignature/CodeResources"):
        if detail.is_file():
            shutil.copyfile(detail, LOG / f"{stage}-{detail.name}")
    entries = []
    native = []
    if not root.is_dir():
        raise FileNotFoundError(root)
    for path in [root, *sorted(root.rglob("*"))]:
        mode = path.lstat().st_mode
        item = dict(path=str(path.relative_to(root)), mode=oct(stat.S_IMODE(mode)))
        if stat.S_ISLNK(mode):
            item.update(type="link", target=os.readlink(path), resolves=path.exists())
        elif stat.S_ISREG(mode):
            item.update(type="file", size=path.stat().st_size, sha256=pkg.sha256_file(path))
            if path.name == "CodeResources":
                probe(stage, "seal", "/usr/bin/plutil", "-p", path)
            with path.open("rb") as stream:
                magic = stream.read(4).hex()
            if magic in ("cffaedfe", "cefaedfe", "feedface", "feedfacf", "cafebabe", "cafebabf",
                         "bebafeca", "bfbafeca") or path.suffix in (".so", ".dylib"):
                native.append(path)
        else:
            item.update(type="directory" if stat.S_ISDIR(mode) else "other")
        entries.append(item)
    (LOG / f"{stage}-inventory.json").write_text(json.dumps(entries, indent=2))
    for path in native:
        if path not in (binary, root / "FocusMaskProcessor"):
            signature(stage, "native", path)
    record(stage, native_count=len(native), entries=len(entries), complete=True)


def instrument():
    # Keep the production script untouched. Insert observations in a temporary
    # copy and override only its location-dependent script directory.
    folder = PLUGIN / "build/macos-arm64"
    src = (folder / "build.sh").read_text()
    script = '"$DIAG_PY" "$DIAG_TOOL"'
    hooks = [
        ('SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"', 'SCRIPT_DIR="$DIAG_SOURCE"'),
        ('TEST_ASSETS=(', r'''original="$("$VENV_PYTHON" -c 'from PyInstaller.depend.bindepend import get_python_library_path; from pathlib import Path; print(Path(get_python_library_path()).resolve().parents[2])')"
[[ "$original" == */Python.framework ]]
''' + script + ' inspect A "$original"\nTEST_ASSETS=('),
        ('STAGED_EXECUTABLE=', script + ' inspect B "$STAGED_APP"\nSTAGED_EXECUTABLE='),
        ('PROCESSOR="$OUTPUT_ROOT/FocusMaskProcessor"', script + ' inspect C "$OUTPUT_ROOT"\nPROCESSOR="$OUTPUT_ROOT/FocusMaskProcessor"'),
        ('ARCHIVE_EXECUTABLE=', script + ' inspect D "$ARCHIVE_TEST_ROOT/macos-arm64"\nARCHIVE_EXECUTABLE='),
    ]
    for anchor, replacement in hooks:
        if src.count(anchor) != 1:
            raise ValueError(f"Build script changed at {anchor}")
        src = src.replace(anchor, replacement)
    WORK.mkdir(parents=True, exist_ok=True)
    (WORK / "observed.sh").write_text(src, newline="\n")


def download():
    # Only the download step receives GH_TOKEN.
    for name, (identifier, expected) in PRE1.items():
        dest = WORK / f"{name}.zip"
        with dest.open("xb") as out:
            result = subprocess.run(["gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/artifacts/{identifier}/zip"],
                                    stdout=out, stderr=subprocess.PIPE, timeout=300)
        record("download", artifact=identifier, name=name, exit=result.returncode,
               stderr=result.stderr.decode(errors="replace"), sha256=pkg.sha256_file(dest))
        if result.returncode or pkg.sha256_file(dest) != expected:
            print(f"PRE1 {name} unavailable or hash mismatch. See download.jsonl.")


def original(name):
    archive = WORK / f"{name}.zip"
    if not archive.is_file() or pkg.sha256_file(archive) != PRE1[name][1]:
        return None
    entry = WORK / "inputs" / name
    payload = entry / "payload"
    payload.mkdir(parents=True)
    if name == "windows-focusmask":
        inventory = pkg.windows_artifact_inventory(archive)
        pkg.extract_windows_artifact(archive, payload, inventory)
        filename = None
    else:
        component = pkg.COMPONENTS[name]
        filename = component["payload_name"]
        _, _, inventory = pkg.validate_outer_macos_artifact(archive, component, payload / filename)
    return entry, {"payload": {"filename": filename, "inventory": inventory}}


def collect_tar(source, folder):
    name = "macos-focusmask"
    dest = folder / "payload" / pkg.COMPONENTS[name]["payload_name"]
    dest.parent.mkdir(parents=True)
    shutil.copyfile(source, dest)
    inventory = pkg.inspect_macos_tar(dest, pkg.COMPONENTS[name])
    return folder, {"payload": {"filename": dest.name, "inventory": inventory}}


def package(stage, folder, components):
    out = folder / "diagnostic.zip"
    processor = components["macos-focusmask"][1]["payload"]["inventory"]
    if all(components.values()):
        plan = pkg.prepare_package_plan(REPO, "HEAD", components)
        scope = "complete plugin"
    else:
        # Expired companion artifacts must not block the Python round trip.
        # Use the same ZIP writer, explicitly reporting the reduced scope.
        scope = "processor only"
        plan = pkg.PackagePlan()
        empty = folder / "payload/empty.tar.gz"
        with tarfile.open(empty, "w:gz"):
            pass
        components = dict(components)
        components["macos-imagemagick"] = (folder, {"payload": {"filename": empty.name, "inventory": []}})
        for item in processor:
            plan.add("focuspoints.lrplugin/bin/FocusMaskProcessor/" + item["path"], item["type"], item["mode"],
                     source={"kind": "tar"}, target=item.get("target"), size=item.get("size"),
                     sha256=item.get("sha256"), explicit=True)
    record(stage, zip_scope=scope)
    pkg.create_package_zip(out, plan, components, pkg.zip_timestamp_from_local(pkg.capture_package_timestamp()))
    record(stage, zip_validation=pkg.validate_release_zip(out, plan, components), sha256=pkg.sha256_file(out))
    return out


def extract(stage, folder, components):
    archive = package(stage, folder, components)
    dest = folder / "native extraction"
    if not probe(stage, "ditto", "/usr/bin/ditto", "-x", "-k", archive, dest, timeout=300):
        raise RuntimeError("ditto extraction failed")
    bins = dest / archive.stem / "focuspoints.lrplugin/bin"
    root = bins / "FocusMaskProcessor/macos-arm64"
    inspect(stage, root)
    magick = bins / "ImageMagick/macos-arm64/bin/magick"
    if magick.is_file():
        signature(stage, "primary.imagemagick", magick, True)
    probe(stage, "markers", root / "FocusMaskProcessor", "test-markers", folder / "marker test", timeout=180)
    return root


def finish():
    win = original("windows-focusmask")
    im = original("macos-imagemagick")
    pre = original("macos-focusmask")
    folders = {}
    for stage in ("E", "PRE1", "F"):
        folder = WORK / stage
        folder.mkdir(exist_ok=True)
        try:
            if stage == "PRE1":
                if pre is None:
                    record(stage, skipped="original artifact unavailable")
                    continue
                fm = pre
            elif stage == "E":
                fm = collect_tar(PROCESSOR / pkg.COMPONENTS["macos-focusmask"]["payload_name"], folder)
            else:
                # A controlled intervention on a disposable directory only.
                scratch = folder / "macos-arm64"
                if not probe(stage, "copy", "/usr/bin/ditto", folders["E"], scratch, timeout=300):
                    raise RuntimeError("scratch copy failed")
                version = scratch / "_internal/Python.framework/Versions/3.12"
                if version.resolve() != scratch.resolve() / "_internal/Python.framework/Versions/3.12":
                    raise ValueError("unexpected framework destination")
                if not probe(stage, "adhoc", "/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", version):
                    raise RuntimeError("scratch ad-hoc signing failed")
                inspect("F-signed", scratch)
                tar = folder / "scratch.tar.gz"
                if not probe(stage, "tar", "/usr/bin/env", "COPYFILE_DISABLE=1", "/usr/bin/tar", "-czf", tar,
                             "-C", folder, "macos-arm64", timeout=300):
                    raise RuntimeError("scratch tar failed")
                fm = collect_tar(tar, folder)
            folders[stage] = extract(stage, folder, {"windows-focusmask": win, "macos-imagemagick": im,
                                                     "macos-focusmask": fm})
        except Exception:
            record(stage, error=traceback.format_exc())
            traceback.print_exc()
    if "E" not in folders or "F" not in folders or (pre and "PRE1" not in folders):
        raise RuntimeError("Incomplete diagnostic stages. See logs.")



def summarize():
    LOG.mkdir(parents=True, exist_ok=True)
    summary = {}
    inventories = {}
    for path in sorted(LOG.glob("*.jsonl")):
        rows = [json.loads(line) for line in path.read_text().splitlines() if line]
        summary[path.stem] = {
            "checks": {r["label"]: r["exit"] for r in rows if "label" in r and not r["label"].startswith("native.")},
            "native_strict_failures": [r["command"][-1] for r in rows if r.get("label") == "native.strict" and r["exit"] != 0],
            "native_strict_count": sum(r.get("label") == "native.strict" for r in rows),
            "complete": any(r.get("complete") for r in rows),
            "zip_scope": next((r["zip_scope"] for r in rows if "zip_scope" in r), None),
        }
        inventory = LOG / f"{path.stem}-inventory.json"
        if inventory.is_file():
            inventories[path.stem] = {r["path"]: r for r in json.loads(inventory.read_text())}
    for left, right in (("B", "C"), ("C", "D"), ("D", "E"), ("E", "F-signed"), ("F-signed", "F")):
        if left in inventories and right in inventories:
            a, b = inventories[left], inventories[right]
            summary[f"{left} to {right}"] = sorted(k for k in a.keys() | b.keys() if a.get(k) != b.get(k))
    (LOG / "summary.json").write_text(json.dumps(summary, indent=2))

if __name__ == "__main__":
    if sys.platform != "darwin" or not os.environ.get("GITHUB_ACTIONS"):
        raise SystemExit("Use the isolated macOS Actions workflow.")
    action = sys.argv[1]
    if action == "inspect":
        inspect(sys.argv[2], sys.argv[3])
    else:
        {"instrument": instrument, "download": download, "finish": finish, "summarize": summarize}[action]()
