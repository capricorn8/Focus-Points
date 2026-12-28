"""Build isolated stock/current and FFmpeg-free/current controls alongside released M2."""
import hashlib, os, shutil, subprocess as sp, sys, tempfile, zipfile, json, stat
from pathlib import Path

root = Path.cwd()
out = root/'evidence'
tmp = Path(tempfile.mkdtemp())
wheel, = (root/'previous').glob('*.whl')
assert hashlib.sha256(wheel.read_bytes()).hexdigest() == 'b39ffbbf5d4e30333a629fb4d0f310ce5901b7e7f7a375c04a2572af1f77f8cf'
archive = root/'Focus-Points-V4-PRE-M1-macOS.zip'
assert hashlib.sha256(archive.read_bytes()).hexdigest() == '013fa7837662a85d4aaa51c61c6e414cf214a47d8788585386d9cc9f985ffde6'
h = hashlib.sha256()
with zipfile.ZipFile(archive) as z:
    for i in z.infolist():
        if '/bin/FocusMaskProcessor/' in i.filename and not i.is_dir():
            h.update(i.filename.split('/bin/')[1].encode()+b'\0'+hashlib.sha256(z.read(i)).digest())
assert h.hexdigest() == 'f058d13b187d9af1a0135d5be45bf2dfc22c86814ecf47eb8da201b428277fd2'
print('M2 payload match',h.hexdigest())
sp.run(['unzip','-q',archive,'*/bin/FocusMaskProcessor/macos-arm64/*','-d',tmp],check=True)
m2, = tmp.glob('*/*.lrplugin/bin/FocusMaskProcessor/macos-arm64')
src = root/'focuspoints.lrplugin'

def build(name):
    dst = tmp/name
    shutil.copytree(src/'build/macos-arm64', dst/'build/macos-arm64')
    shutil.copytree(src/'assets', dst/'assets')
    shutil.copy2(src/'FocusMaskResize.py',dst)
    script = dst/'build/macos-arm64/build.sh'
    if name == 'candidate':
        text = script.read_text()
        # Substitute the single pinned requirement in a temporary copy only.
        lock = script.with_name('requirements.lock')
        pin = 'opencv-python-headless==4.13.0.92'
        assert lock.read_text().count(pin)==1
        local = script.with_name('experimental.txt')
        local.write_text(lock.read_text().replace(pin,wheel.as_uri()))
        assert text.count('requirements.lock')==1
        script.write_text(text.replace('requirements.lock','experimental.txt'))
    sp.run(['bash',script,sys.executable],check=True,cwd=dst,
           env=dict(os.environ,PYINSTALLER_CONFIG_DIR=str(dst/'cache')))
    tar = dst/'bin/FocusMaskProcessor/FocusMaskProcessor-macos-arm64.tar.gz'
    if name=='candidate':
        shutil.copy2(tar,out)
    sp.run(['tar','-xzf',tar,'-C',dst],check=True)
    return dst/'macos-arm64'

candidate = build('candidate')
stock = build('stock')
summary = {}
def inventory(label,base):
    files, links, native = [], [], {}
    for p in sorted(base.rglob('*')):
        if p.is_symlink():
            assert p.resolve(strict=True).is_relative_to(base.resolve()),p
            links.append(p)
        elif p.is_file():
            files.append(p)
            if p.read_bytes()[:4].hex() in ('cffaedfe','cafebabe','cafebabf','bebafeca','bfbafeca','feedfacf'):
                native[str(p.relative_to(base))] = p
    if label=='candidate':
        assert not any('ffmpeg' in str(p).lower() for p in files+links)
        with (out/'native.txt').open('w') as log:
            for p in native.values():
                sp.run(['lipo',p,'-verify_arch','arm64'],check=True)
                info=sp.check_output(['otool','-L',p],text=True)
                log.write(info)
                for line in info.splitlines()[1:]:
                    dep=line.strip().split(' (compatibility')[0]
                    if dep.startswith(('/System/Library/','/usr/lib/')): continue
                    assert not any(x in dep for x in ('libavcodec','libavutil','libswscale','libavformat','libavdevice','libavfilter','libswresample')),dep
                    if dep.startswith('@rpath/'):
                        target=base/'_internal'/dep[7:]
                    elif dep.startswith('@loader_path/'):
                        target=p.parent/dep[13:]
                    elif dep.startswith('@executable_path/'):
                        target=base/dep[17:]
                    else:
                        raise ValueError((p,dep))
                    assert target.resolve(strict=True).is_relative_to(base.resolve()),target
    with zipfile.ZipFile(tmp/(label+'.zip'),'w',zipfile.ZIP_DEFLATED) as z:
        for f in files: z.write(f,f.relative_to(base))
        for f in links: z.writestr(str(f.relative_to(base)),os.readlink(f))
        compressed=sum(i.compress_size for i in z.infolist())
    summary[label]=dict(regular=len(files),links=len(links),native=len(native),
                        bytes=sum(p.stat().st_size for p in files),compressed=compressed,
                        binaries=sorted(native))
    print(label,{k:v for k,v in summary[label].items() if k!='binaries'})
    (out/'inventory.json').write_text(json.dumps(summary,indent=2))
    return set(native)

before=inventory('M2',m2)
inventory('stock',stock)
after=inventory('candidate',candidate)
print('removed',sorted(before-after),'added',sorted(after-before))
sp.run([sys.executable,root/'phase-c/validate.py',m2,stock,candidate,tmp,out],check=True)
