"""Shared Windows batch entry point. The release packer owns all payload decisions."""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

import package_v4_mask as pack


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in ("windows", "macos"):
        sys.exit("Usage: Package-Windows.bat M0.5 or Package-macOS.bat M0.5")
    target, version = sys.argv[1:]
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,62}", version) or version.endswith("."):
        sys.exit("Use a version label such as M0.5 without spaces or path separators.")
    root = Path(__file__).resolve().parents[1]

    def git(*args):
        return subprocess.check_output(["git", "--no-optional-locks", *args], cwd=root).strip()

    rev = git("rev-parse", "--verify", "HEAD^{commit}").decode("ascii")
    if git("status", "--porcelain", "--untracked-files=normal") or git("rev-parse", "HEAD").decode() != rev:
        sys.exit("Working tree is dirty or HEAD changed. Review git status.")
    releases = pack.DEFAULT_CACHE / "releases"
    if not releases.is_dir():
        sys.exit(f"Missing release directory: {releases}")
    suffix = "Windows" if target == "windows" else "macOS"
    name = f"Focus-Points-V4-PRE-{version}-{suffix}.zip"
    out = releases / name
    manifest = releases / (name + ".manifest.json")
    if any(os.path.lexists(p) for p in (out, manifest)):
        sys.exit(f"Release ZIP or manifest already exists: {name}")
    with tempfile.TemporaryDirectory(prefix="FPV-") as tmp:
        staged = Path(tmp) / name
        rc = pack.main(["package", "--locked", "--source-revision", rev, "--platform", target,
                        "--output", str(staged)])
        if rc:
            return rc
        pack.publish_without_overwrite(Path(str(staged) + ".manifest.json"), manifest)
        try:
            pack.publish_without_overwrite(staged, out)
        except Exception:
            manifest.unlink()
            raise
    print(f"{rev}\n{out}\n{manifest}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, subprocess.CalledProcessError, pack.PackageError) as exc:
        sys.exit(str(exc))
