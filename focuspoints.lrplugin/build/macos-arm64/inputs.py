import hashlib, json, re, sys
from pathlib import Path

here = Path(__file__).resolve().parent
wheel = here / "opencv_python_headless-4.13.0.92-cp37-abi3-macosx_13_0_arm64.whl"
if hashlib.file_digest(wheel.open("rb"), "sha256").hexdigest() != "b39ffbbf5d4e30333a629fb4d0f310ce5901b7e7f7a375c04a2572af1f77f8cf":
    sys.exit("Unapproved OpenCV wheel")
pin = json.loads((here / "openssl.lock.json").read_text())
v = pin["version"] or ""
if not re.fullmatch(r"3\.5\.[1-9][0-9]+", v) or int(v.split(".")[2]) < 10 or pin["minimum"] != "3.5.10":
    sys.exit("Missing approved OpenSSL 3.5 LTS pin >= 3.5.10")
url = f"https://github.com/openssl/openssl/releases/download/openssl-{v}/openssl-{v}.tar.gz"
if pin["source"] != url or not re.fullmatch("[0-9a-f]{64}", pin["sha256"] or ""):
    sys.exit("Invalid upstream URL or digest")
print(v, url, pin["sha256"], wheel.name)
