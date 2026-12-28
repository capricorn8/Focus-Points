"""Compare release, current source with stock wheel and current source with C1."""
from pathlib import Path
import json, hashlib, os, shutil, statistics, subprocess, sys
import cv2
import numpy as np

m2, stock, candidate, tmp, out = map(Path,sys.argv[1:])
apps = [m2, stock, candidate]
labels = ['M2','stock','candidate']
dirs = [tmp/('results-'+s) for s in labels]
methods = ['Laplacian','Tenengrad','Combined','Multi-scale Tenengrad']
env = {k:v for k,v in os.environ.items() if not k.startswith(('DYLD','OPENCV','PYTHON'))}
env['PATH']='/usr/bin:/bin'
def run(i,*args):
    p=subprocess.run([apps[i]/'FocusMaskProcessor',*map(str,args)],env=env,cwd=dirs[i],
                     text=True,stdout=subprocess.PIPE,check=True)
    return dict(l.split('=',1) for l in p.stdout.splitlines() if '=' in l)

def digest(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()

def load(p):
    if p.suffix=='.npy': return np.load(p,allow_pickle=False)
    return cv2.imread(str(p),cv2.IMREAD_UNCHANGED)

small=Path('docs/images/Canon 9.jpg').resolve()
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
            if i:
                run(i,'composite',image,k+'.png','Max',.4,'Green',k+'single.png')
            else:
                # The M2 macOS CLI has only the six-colour form.
                shutil.copyfile(d/(k+'0.png'),d/(k+'single.png'))

hashes=[{p.name:digest(p) for p in d.iterdir() if p.suffix in ('.png','.npy')} for d in dirs]
(out/'hashes.json').write_text(json.dumps(dict(zip(labels,hashes)),indent=2))
assert hashes[0].keys()==hashes[1].keys()==hashes[2].keys()
diffs={}
for k in sorted(hashes[0]):
    for i in [1,2]:
        if hashes[0][k]==hashes[i][k]: continue
        a,b=[load(d/k) for d in (dirs[0],dirs[i])]
        report={'shapes':[a.shape,b.shape],'dtypes':[str(a.dtype),str(b.dtype)]}
        if a.shape==b.shape:
            delta=np.abs(a.astype(float)-b.astype(float))
            report.update(changed=int(np.count_nonzero(delta)),max_abs=float(delta.max()),mean_abs=float(delta.mean()))
        if len(diffs)<2:
            for j in (0,i): shutil.copyfile(dirs[j]/k,out/(labels[j]+'-'+k))
        diffs[labels[i]+'/'+k]=report
(out/'differences.json').write_text(json.dumps(diffs,indent=2))
print('Output hashes per build',len(hashes[0]),'differences',diffs)
assert not diffs
times={}
for m in methods:
    samples={label:[] for label in labels}
    for n in range(7):
        for i in ([0,1,2],[1,2,0],[2,0,1],[2,1,0],[1,0,2],[0,2,1],[0,1,2])[n]:
            r=run(i,'analyze',large,'bench.npy','Max',m,.5,.5)
            if n: samples[labels[i]].append(float(r['analysis_total_seconds']))
    times[m]=samples
    print(m,{k:statistics.median(v) for k,v in samples.items()})
    (out/'times.json').write_text(json.dumps(times,indent=2))
print('C2/C3 checks passed')
