"""Fail closed on codec, module, CPU or backend changes."""
import re
import sys
from pathlib import Path
from importlib.metadata import version
import cv2
import numpy as np

out = Path(sys.argv[1])
ref = (out / 'reference.txt').read_text()
new = cv2.getBuildInformation()
(out / 'candidate.txt').write_text(new)
print(new)
assert version('opencv-python-headless') == '4.13.0.92'
assert np.__version__ == '2.4.4'

def field(text, key):
    match = re.search(r'^\s*' + re.escape(key) + r':\s*(.+)$', text, re.M)
    assert match, key
    return ' '.join(match.group(1).split())

# OFF can omit the line entirely. The shell checks the cache and native links.
if re.search(r'^\s*FFMPEG:', new, re.M):
    assert field(new, 'FFMPEG') == 'NO'
assert not cv2.videoio_registry.hasBackend(cv2.CAP_FFMPEG)
# CMake reports a link path for manually supplied AVIF. The bundled bytes
# are checked against the pinned wheel before installation.
assert field(new, 'AVIF') == field(ref, 'AVIF') or field(new, 'AVIF').endswith('/link.dylib')
for key in ['To be built', 'Baseline', 'Dispatched code generation', 'Lapack',
            'ZLib','JPEG','WEBP','PNG','TIFF','JPEG 2000','OpenEXR',
            'Parallel framework','OpenCL']:
    assert field(ref,key) == field(new,key), (key,field(ref,key),field(new,key))
x = np.arange(96*96*3, dtype=np.uint8).reshape(96,96,3)
for ext in ['.png','.jpg','.webp','.avif','.tiff','.jp2']:
    ok, buf = cv2.imencode(ext,x)
    assert ok and cv2.imdecode(buf,cv2.IMREAD_UNCHANGED).shape == x.shape, ext
    print('round trip',ext)
print('C1 wheel checks passed')
