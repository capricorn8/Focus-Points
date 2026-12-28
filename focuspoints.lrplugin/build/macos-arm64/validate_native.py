"""Run outside the plugin against the extracted processor and the locked source."""
from pathlib import Path
import subprocess as sp
import sys
import zipfile

exe, photo, work = map(Path, sys.argv[1:])
root = exe.parent
files = [x for x in root.rglob("*") if x.is_file() and not x.is_symlink()]
libs = [x for x in root.rglob("*") if x.name.startswith(("libcrypto", "libssl"))]
assert set(libs) == {root / "_internal" / f"lib{x}.3.dylib" for x in ("crypto", "ssl")}, libs
def resolved(dep, binary):
    for token, directory in (("@loader_path/", binary.parent), ("@executable_path/", exe.parent)):
        if dep == token[:-1]:
            return directory.resolve()
        if dep.startswith(token):
            return (directory / dep[len(token):]).resolve()
    return Path(dep)

def rpaths(binary):
    lines = sp.check_output(["otool", "-l", binary], text=True).splitlines()
    return [resolved(lines[i+2].strip().split("path ",1)[1].split(" (offset")[0], binary)
            for i,line in enumerate(lines) if line.strip() == "cmd LC_RPATH"]

expected_ssl = {
    "_ssl": {"libssl.3.dylib", "libcrypto.3.dylib"},
    "_hashlib": {"libcrypto.3.dylib"},
    "libssl": {"libcrypto.3.dylib"},
}
observed = {}
count = 0
with zipfile.ZipFile(work / "measure.zip", "w", zipfile.ZIP_DEFLATED) as z:
    for x in files:
        z.write(x, x.relative_to(root))
        assert not x.name.lower().startswith(("libavcodec", "libavformat", "libavutil", "libswscale", "libswresample", "ffmpeg"))
        if "Mach-O" in sp.check_output(["file", "-b", x], text=True):
            count += 1
            assert sp.check_output(["lipo", "-archs", x], text=True).strip() == "arm64"
            refs = sp.check_output(["otool", "-L", x], text=True)
            print(refs)
            search = rpaths(x) + rpaths(exe)
            consumer = x.name.split(".")[0]
            if consumer in expected_ssl:
                assert consumer not in observed, x
                observed[consumer] = set()
            own_ids = [line.strip() for line in sp.check_output(["otool", "-D", x], text=True).splitlines()[1:]] if x.suffix == ".dylib" else []
            for line in refs.splitlines()[1:]:
                dep = line.strip().split(" (")[0]
                if dep in own_ids:
                    continue
                name = Path(dep).name
                if name.startswith(("libcrypto.", "libssl.")) and consumer in expected_ssl:
                    assert name in expected_ssl[consumer], (x, dep)
                    assert dep == "@rpath/" + name, (x, dep)
                    assert rpaths(x)[0] == (root / "_internal").resolve(), (x, rpaths(x))
                    observed[consumer].add(name)
                if dep.startswith(("/usr/lib/", "/System/Library/")):
                    continue
                choices = [(d / dep[7:]).resolve() for d in search] if dep.startswith("@rpath/") else [resolved(dep,x)]
                assert any(c.is_relative_to(root.resolve()) and c.is_file() for c in choices), (x,dep,choices)
    assert observed == expected_ssl, observed
    print("files, native, compressed, unpacked", len(files), count,
          sum(i.compress_size for i in z.infolist()), sum(i.file_size for i in z.infolist()))

source = Path(__file__).resolve().parents[2] / "FocusMaskResize.py"
colors = "Green Red Yellow Cyan Magenta White".split()
outputs = []
for i, command in enumerate(([sys.executable, source], [exe])):
    folder = work / f"equivalence-{i}"
    folder.mkdir()
    def run(*args):
        sp.run([*command, *args], cwd=folder, check=True)
    run("resize", photo, "photo.png", "320", "240")
    for method in ("Laplacian", "Tenengrad", "Combined", "Multi-scale Tenengrad"):
        run("analyze", "photo.png", method+".npy", "Max", method, ".5", ".5")
        run("render", method+".npy", method+".png", "Max", method, "5", "1")
        args = ["composite", "photo.png", method+".png", "Max", ".4"]
        run(*args, *[method+c+".png" for c in colors])
        for c in colors:
            run(*args, c, "single.png")
            assert (folder/"single.png").read_bytes() == (folder/(method+c+".png")).read_bytes()
            (folder/"single.png").unlink()
    outputs.append({x.name:x.read_bytes() for x in folder.iterdir()})
assert outputs[0] == outputs[1]
