"""Offline maintainer commands for the paired Windows and macOS ExifTool distributions."""
import argparse
import csv
import datetime
import json
import os
from pathlib import Path
import shutil
import sys
import tarfile
import uuid
import zipfile

import package_v4_mask as p

KEYS = ("windows-exiftool", "macos-exiftool")
PLUGIN = Path("L:/Plugins/focuspoints.v4_mask.lrdevplugin")
STATE = Path("C:/workspace/FPV-ExifTool")
LOCK = Path(__file__).with_name("v4-mask.lock.json")


def require(ok, message):
    if not ok:
        p.fail(message)


def read(path):
    return json.loads(path.read_bytes(), object_pairs_hook=p._unique_json)


def atomic(path, content):
    tmp = path.with_name("." + uuid.uuid4().hex)
    try:
        with tmp.open("xb") as f:
            f.write(content)
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def entry(cache, key, version):
    return cache / "components" / "ExifTool" / p.CATALOG[key]["platform"] / version


def receipt(state, version):
    return state / ("prepared-" + version + ".json")


def load_pair(cache, pins, version):
    # The receipt is external to the cache. Never trust a digest from the entry itself.
    require(set(pins) == set(KEYS), "Incomplete receipt")
    payloads = {}
    for key in KEYS:
        pin = pins[key]
        require(pin["source"]["version"] == version and pin["configuration"] == version,
                "Unexpected candidate version")
        p._digest(pin["source"]["manifest_sha256"])
        actual, inventory, data = p.locked_payload(cache, key, pin)
        require(actual == pin, "Candidate differs from receipt")
        payloads[key] = (inventory, data)
    return payloads


def prepare(version, source, cache, state):
    proof = receipt(state, version)
    require(not os.path.lexists(proof), "Already prepared. Activate the existing candidate.")
    stages, published, pins = {}, [], {}
    check_hashes = set()
    try:
        for key in KEYS:
            spec = p.CATALOG[key]
            dest = entry(cache, key, version)
            require(not os.path.lexists(dest) and dest.parent.resolve() == dest.parent,
                    f"Existing or redirected cache destination: {dest}")
            dest.parent.mkdir(parents=True, exist_ok=True)
            for parent in (dest.parent, dest.parent.parent):
                require(parent.name in os.listdir(parent.parent), "Cache directory case conflict")
            stage = p.create_import_staging_directory(dest.parent, version)
            stages[dest] = stage
            _, filename, checks = p.exiftool_names(version, key == KEYS[0])
            acquisition = []
            for name in (filename, checks):
                src = source / name
                require(name in os.listdir(source) and src.is_file() and src.resolve() == src,
                        f"Expected original file: {src}")
                shutil.copyfile(src, stage / name)
                acquisition.append(dict(filename=name, source=str(src),
                    official_url=f"https://sourceforge.net/projects/exiftool/files/{name}/download",
                    imported_utc=datetime.datetime.now(datetime.timezone.utc).isoformat(),
                    bytes=src.stat().st_size, digests={"sha256": p.sha256_file(stage / name)}))
            blob = p.exiftool_archive(stage, key, version)
            original, inventory, data = p.project_exiftool(key, version, blob)
            digest = p.im_hash(blob)
            pin = {k: spec[k] for k in ("family", "component_id", "platform", "source_kind")}
            pin.update(configuration=version, compatibility=version,
                       transformations=list(spec["configurations"]["upstream"]),
                       source=dict(version=version, filename=filename, archive_sha256=digest),
                       payload_sha256=digest, distribution_sha256=p.tree_digest(inventory))
            with (stage / "Verified.csv").open("x", encoding="utf-8", newline="") as stream:
                writer = csv.DictWriter(stream, fieldnames=["path", "type", "mode", "size", "sha256", "target"])
                writer.writeheader()
                writer.writerows(inventory)
            record = dict(schema=1, key=key, pin=pin, destination=spec["destination"],
                          acquisition=acquisition, original=original, inventory=inventory,
                          files=len(data), bytes=sum(map(len, data.values())),
                          checksum_sha256=p.sha256_file(stage / checks),
                          reference_sha256=p.sha256_file(stage / "Verified.csv"))
            check_hashes.add(record["checksum_sha256"])
            p.write_manifest(stage / "manifest.json", record)
            p.exiftool_payload(stage, key, read(stage / "manifest.json"))
            pin["source"]["manifest_sha256"] = p.sha256_file(stage / "manifest.json")
            pins[key] = pin
            print(key, len(data), "files, archive SHA-256", digest)
        require(len(check_hashes) == 1, "Different checksum documents")
        for dest, stage in stages.items():
            require(not os.path.lexists(dest), "Cache conflict")
            stage.rename(dest)  # Windows refuses replacement.
            published.append(dest)
        load_pair(cache, pins, version)
        atomic(proof, p.canonical_json_bytes(pins))
    except BaseException:
        for dest in reversed(published):
            dest.rename(stages[dest])
        raise
    finally:
        for stage in stages.values():
            if stage.exists():
                shutil.rmtree(stage)


def snapshot(root):
    require(root.is_dir() and root.resolve() == root, f"Missing or redirected directory: {root}")
    return p.tree_digest(p.windows_payload_inventory(root))


def live_root(plugin):
    require(plugin.suffix == ".lrdevplugin" and (plugin / "PlatformUtils.lua").is_file(),
            "Expected the regular development plugin")
    folder = plugin / "bin"
    require("ExifTool" in os.listdir(folder) and
            {n for n in os.listdir(folder) if n.casefold() == "exiftool"} == {"ExifTool"},
            "Resolve the ExifTool case collision first")
    require(not any(n.casefold() in ("exiftool.exe", "exiftool_files") for n in os.listdir(folder)),
            "Historical components present")
    live = folder / "ExifTool"
    require(live.resolve() == live and set(os.listdir(live)) == {p.CATALOG[k]["platform"] for k in KEYS},
            "Unexpected or incomplete development tree")
    return live


def materialize(root, payloads):
    root.mkdir()
    for key, (items, data) in payloads.items():
        base = root / p.CATALOG[key]["platform"]
        base.mkdir()
        for item in items:
            dest = base / item["path"]
            if item["type"] == "directory":
                dest.mkdir(parents=True, exist_ok=True)
            else:
                dest.parent.mkdir(parents=True, exist_ok=True)
                with dest.open("xb") as f:
                    f.write(data[item["path"]])
        p.compare_inventory(items, p.windows_payload_inventory(base), compare_modes=False)
    return snapshot(root)


def swap(live, incoming, backup, digest, finish):
    # Both platforms travel in one directory. Keep every rename on the same volume.
    live.rename(backup)
    try:
        incoming.rename(live)
        try:
            require(snapshot(live) == digest, "Deployment verification failed")
            finish()
        except BaseException:
            live.rename(incoming)
            raise
    except BaseException:
        backup.rename(live)
        raise


def activate(plugin, version, pins, payloads):
    live = live_root(plugin)
    history = plugin.parent / ("." + plugin.name + "-ExifTool")
    require(history.resolve() == history, "Redirected backup location")
    history.mkdir(exist_ok=True)
    pointer = history / "current.json"
    previous = read(pointer) if pointer.exists() else None
    before = snapshot(live)
    if previous:
        require(previous["version"] != version, "Already activated")
        require(previous["active"] == before, "Development tree changed since activation")
    token = uuid.uuid4().hex
    slot = history / token
    slot.mkdir()
    incoming = slot / "candidate"
    try:
        digest = materialize(incoming, payloads)
        record = dict(version=version, slot=token, before=before, active=digest, pins=pins)
        p.write_manifest(slot / "previous.json", previous)
        swap(live, incoming, slot / "backup", digest,
             lambda: atomic(pointer, p.canonical_json_bytes(record)))
    finally:
        if incoming.exists():
            shutil.rmtree(incoming)
    print("Backup:", slot / "backup")


def active(plugin):
    live = live_root(plugin)
    history = plugin.parent / ("." + plugin.name + "-ExifTool")
    pointer = history / "current.json"
    require(pointer.exists() and pointer.resolve() == pointer, "No activation record")
    record = read(pointer)
    require(record and record["active"] == snapshot(live), "No matching active deployment")
    return live, pointer, record


def rollback(plugin):
    live, pointer, record = active(plugin)
    token = record["slot"]
    require(uuid.UUID(token).hex == token, "Invalid backup ID")
    slot = pointer.parent / token
    backup = slot / "backup"
    require(snapshot(backup) == record["before"], "Backup has changed")
    previous = read(slot / "previous.json")
    swap(live, backup, slot / "retired", record["before"],
         lambda: atomic(pointer, p.canonical_json_bytes(previous)))
    print("Previous pair restored. Retired copy:", slot / "retired")


def promote(plugin, version, pins, payloads, lock):
    live, _, record = active(plugin)
    require(record["version"] == version and record["pins"] == pins, "Accept the active candidate only")
    for key, (items, _) in payloads.items():
        p.compare_inventory(items, p.windows_payload_inventory(live / p.CATALOG[key]["platform"]),
                            compare_modes=False)
    original = lock.read_bytes()
    obj = p.validate_lock(json.loads(original, object_pairs_hook=p._unique_json))
    require(original == (json.dumps(obj, indent=2, sort_keys=True) + "\n").encode(),
            "Unexpected lock formatting. Refusing unrelated changes.")
    obj["components"].update(pins)
    proposed = (json.dumps(p.validate_lock(obj), indent=2, sort_keys=True) + "\n").encode()
    require(lock.read_bytes() == original, "Production lock changed during promotion")
    if proposed != original:
        atomic(lock, proposed)
    print("Review both pins with git diff -- tools/v4-mask.lock.json")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    for name in ("prepare", "activate", "rollback", "promote"):
        cmd = sub.add_parser(name)
        if name != "rollback":
            cmd.add_argument("version")
        if name == "prepare":
            cmd.add_argument("--source", type=Path, required=True)
        if name == "promote":
            cmd.add_argument("--accepted", required=True, action="store_true")
    args = parser.parse_args()
    STATE.mkdir(parents=True, exist_ok=True)
    guard = STATE / "updating"
    try:
        guard.mkdir()
    except FileExistsError:
        p.fail(f"Another update is running or was interrupted. Inspect {guard}")
    try:
        run(args)
    finally:
        guard.rmdir()


def run(args):
    if args.action == "rollback":
        rollback(PLUGIN.resolve())
        return
    version = args.version
    p.exiftool_names(version, True)
    cache = p.DEFAULT_CACHE.resolve()
    if args.action == "prepare":
        require(cache.is_dir(), f"Missing cache: {cache}")
        prepare(version, args.source.resolve(), cache, STATE)
    else:
        pins = read(receipt(STATE, version))
        payloads = load_pair(cache, pins, version)
        if args.action == "activate":
            activate(PLUGIN.resolve(), version, pins, payloads)
        else:
            promote(PLUGIN.resolve(), version, pins, payloads, LOCK)
    print(args.action, version, "PASS")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError, KeyError, p.PackageError, zipfile.BadZipFile,
            tarfile.TarError, EOFError) as error:
        sys.exit(f"ERROR: {error}")
