# Extracted processor compared with the archived FB001b-C/C23 M2 fixture.
import hashlib, json, os, subprocess, sys
from pathlib import Path
import cv2
import numpy as np
apps = [Path(sys.argv[1]).parent]
tmp = Path(sys.argv[2])
dirs = [tmp/'m2-check']
methods = ['Laplacian','Tenengrad','Combined','Multi-scale Tenengrad']
env = {k:v for k,v in os.environ.items() if not k.startswith(('DYLD','OPENCV','PYTHON'))}
env['PATH']='/usr/bin:/bin'
def run(i,*args):
    p=subprocess.run([apps[i]/'FocusMaskProcessor',*map(str,args)],env=env,cwd=dirs[i],
                     text=True,stdout=subprocess.PIPE,check=True)
    return dict(l.split('=',1) for l in p.stdout.splitlines() if '=' in l)

def digest(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()

small=Path(__file__).resolve().parents[3]/'docs/images/Canon 9.jpg'
assert digest(small)=='0beac5a526fcb5c18b6edf701494ba70f1ed19698194a336719a496ec0e9281f'
large=tmp/'detail.png'
# Deterministic 12 MP fixture with edges, natural detail and texture at multiple scales.
im=cv2.imread(str(small))
canvas=np.concatenate([im,cv2.flip(im,1)],axis=1)
assert cv2.imwrite(str(large),np.concatenate([canvas,cv2.flip(canvas,0)],axis=0))
print('inputs',small,digest(small),large,digest(large))
for i,d in enumerate(dirs):
    d.mkdir()
    run(i,'test-markers',d)
    desc=list(d.glob('markers-*.json'))
    assert len(desc)==4
    for p in desc:
        j=json.loads(p.read_text())
        for key in ['outputImagePath','overlayImagePath']: j[key]=str(d/(p.stem+key+'.png'))
        q=d/('cli-'+p.name)
        q.write_text(json.dumps(j))
        run(i,'render-markers',q)
    run(i,'resize',small,'small.png',1087,676)
    run(i,'resize','small.png','tiny.png',543,338)
    for m in methods:
        for size,image in [('small','small.png'),('large',large)]:
            k=size+'-'+m
            run(i,'analyze',image,k+'.npy','Max',m,.5,.5)
            run(i,'render',k+'.npy',k+'.png','Max',m,5,1)
            run(i,'composite',image,k+'.png','Max',.4,*[k+str(j)+'.png' for j in range(6)])
            run(i,'composite',image,k+'.png','Max',.4,'Green',k+'single.png')
actual={p.name:digest(p) for p in d.iterdir() if p.suffix in ('.png','.npy')}
expected=json.loads(Path(__file__).with_name('m2-hashes.json').read_text())
assert actual==expected, [k for k in actual.keys() | expected.keys() if actual.get(k)!=expected.get(k)]
print('Verified', len(actual), 'M2 outputs')
