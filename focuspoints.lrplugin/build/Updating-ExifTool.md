# Updating ExifTool

For Lua-only releases use [Release Packaging](Release-Packaging.md) directly.

**Manual maintenance required.** Only 13.66 is admitted today. Neither packer import command imports ExifTool. The P4 scripts below are one-time Windows tools outside Git, pinned to old inputs. A new version requires reviewed Python edits. Preserve these scripts with the cache backups. A checkout alone cannot perform this update. Do not reuse the P4 activation scripts, which predate production layout 2.

## 1. Acquire both distributions of the same release

Use one Windows PowerShell session with Python 3.12 and Git. Stop at any nonzero program exit. Check the exact release filenames at https://sourceforge.net/projects/exiftool/files/ first. Use portable Perl for Mac. If upstream names, layout, dependencies or checksum format change, review before continuing.

~~~powershell
$ErrorActionPreference='Stop'
$v=Read-Host 'Exact ExifTool version'
if ($v -notmatch '^\d+\.\d+$') { throw 'Check version' }
$r='D:\GitHub\Focus-Points'
$c='D:\GitHub\Focus-Points-ReleaseCache'
$dev='L:\Plugins\focuspoints.v4_mask.lrdevplugin'
$w="C:\workspace\ExifTool-$v"
if (Test-Path $w) { throw 'Use a fresh workspace' }
$o="$w\P41-checks\originals"
$a="$w\P432-checks"
$b="$w\P433-checks"
New-Item -ItemType Directory -Path $o,$a,$b,"$w\P43-checks" | Out-Null
Copy-Item C:\workspace\P432-checks\adapter.py $a
Copy-Item C:\workspace\P433-checks\publish.py $b
$checks="checksums-$v.txt"
$names=@($checks,"exiftool-$($v)_64.zip","Image-ExifTool-$v.tar.gz")
$records=foreach ($n in $names) {
  $url="https://sourceforge.net/projects/exiftool/files/$n/download"
  $actual=curl.exe -fsSL -o "$o\$n" -w '%{url_effective}' $url
  if ($LASTEXITCODE) { throw $n }
  $sha=(Get-FileHash "$o\$n" -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($n -ne $checks -and (Get-Content "$o\$checks") -cnotcontains "SHA2-256($n)= $sha") { throw "Checksum mismatch $n" }
  [pscustomobject]@{filename=$n;url=$url;host_url_without_query=($actual -split '\?')[0];preserved_utc=[datetime]::UtcNow.ToString('o');bytes=(Get-Item "$o\$n").Length;digests=@{sha256=$sha}}
}
$records | ConvertTo-Json -Depth 5 | Set-Content "$w\P41-checks\Acquisition.json" -Encoding ASCII
$records | ForEach-Object { "$($_.filename) $($_.digests.sha256)" }
~~~

If a mirror returns HTML, download the three original files through the official browser links. Repeat the loop replacing the curl and exit check with a prompt for the actual download URL. Require both SHA-256 matches. The checksum document from the same channel provides no independent signature.

## 2. Prepare and review

Use a maintenance branch. Edit only the workspace copies of P4 scripts.

1. In adapter.py update PINS filenames, wrapper roots, archive SHA-256 values and CHECK for the checksum document. Update version literals in authenticate and unpack. Leave totals and REF pending.
2. In tools/package_v4_mask.py add the version to both ExifTool configuration maps with the existing transformations. In validate_lock bind both filenames and compatibility to the admitted configuration. In exiftool_payload adapt both checksum filename references and archive roots to the selected version. Review required files including the Windows Perl DLL. Keep the synthetic fixture valid and retain the prior packer revision for reconstruction.
3. Produce the candidate reference with the existing authenticated member reader. Review the result independently against upstream notices, archive listings and the prior reference before accepting it. This CSV is derived from the archives and cannot independently authenticate them.

~~~powershell
Set-Location $a
@"
import adapter as a, csv
with a.REFERENCE.open('x',encoding='utf-8',newline='') as f:
    out=csv.writer(f)
    out.writerow('platform member target mode bytes sha256 repository development'.split())
    for platform,(_,_,root,*_) in a.PINS.items():
        win=platform=='Windows'
        count=total=0
        for name,mode,data in a.members(a.authenticate(a.SOURCE,platform),win):
            if data is None: continue
            if not name.startswith(root+'/'): raise ValueError(name)
            rel=name[len(root)+1:]
            if not win and rel not in ('README','exiftool') and not rel.startswith('lib/'): continue
            target='exiftool.exe' if win and rel=='exiftool(-k).exe' else rel
            out.writerow([platform,name,target,format(mode,'04o'),len(data),a.digest(data),'',''])
            count+=1
            total+=len(data)
        print(platform,count,total)
print('REF',a.digest(a.REFERENCE.read_bytes()))
"@ | python -B -
Compare-Object (Import-Csv C:\workspace\P43-checks\Verified.csv) (Import-Csv "$w\P43-checks\Verified.csv") -Property platform,target,mode
~~~

Windows keeps the full companion tree and README, stripping the wrapper and renaming only exiftool(-k).exe. Perl keeps README, exiftool (0755) and adjacent lib (files 0644). Investigate every unexpected difference. Enter the reviewed totals in PINS and the CSV digest in REF. Keep ExifTool.config outside both components.

~~~powershell
python -B adapter.py run-A --source $o
python -B adapter.py run-B --source $o
Get-FileHash .\adapter.py, .\run-A\perl-modes.tar, .\run-B\perl-modes.tar
git -C $r rev-parse HEAD
$new="$a\run-A\bin\ExifTool"
$exe="$new\windows-x86_64\exiftool.exe"
& $exe -ver
$photo=Read-Host 'Full ASCII test image path'
$opts=@('-config',"$dev\ExifTool.config",'-G1','-s','-Make','-Model','-ImageWidth','-ImageHeight','-AFPointsInFocus',$photo)
$oldTags=& "$dev\bin\ExifTool\windows-x86_64\exiftool.exe" @opts
if ($LASTEXITCODE -or !$oldTags) { throw 'Baseline failed' }
$newTags=& $exe @opts
if ($LASTEXITCODE -or !$newTags) { throw 'Candidate failed' }
Compare-Object $oldTags $newTags
~~~

Both stages must pass and the mode witnesses must match. Require the exact reported version and investigate photographic differences.

## 3. Publish and pin

In the copied publish.py update version literals, preflight HEAD to the clean reviewed maintenance commit containing descriptor changes, adapter and mode witness hashes and printed count. Keep the sibling paths. The old snapshot excludes all ExifTool versions. Narrow the exclusion to the two new version directories and descendants so older versions remain covered. Preserve every validation. Check both destinations before rehearsal.

~~~powershell
Set-Location $b
$dirs=@("$c\components\ExifTool\windows-x86_64\$v","$c\components\ExifTool\macos-perl\$v")
foreach ($d in $dirs) { if (Test-Path $d) { throw "Already exists $d" } }
python -B publish.py rehearse
~~~

Inspect isolated-cache, Comparison.csv and both reconstructions. Each entry must contain the original archive, checksum document, Verified.csv and manifest.json. Only after review run each separately.

~~~powershell
python -B publish.py publish
python -B publish.py verify
foreach ($d in $dirs) {
  Get-FileHash "$d\manifest.json"
  (Get-Content "$d\manifest.json" -Raw | ConvertFrom-Json).pin | ConvertTo-Json -Depth 10
}
~~~

Publication is per entry. On partial failure retain evidence and stop before selection. Never overwrite another version.

- In tools/package_v4_mask.py update only the two upstream ADMISSION tuples to (None, actual lowercase manifest SHA-256). Preserve Actions receipts. Each key admits one manifest at a time. Use the corresponding historical packer for old locks.
- In tools/v4-mask.lock.json replace only components.windows-exiftool and components.macos-exiftool with the full matching pin objects displayed above. Check configuration, version, compatibility, original archive hash equal to payload_sha256, projected distribution_sha256 and transformations. No run IDs. Review the diff and commit before checking the committed lock. If the launcher DLL or descriptor requirements changed, recheck both configurations and the synthetic negative tests before admitting the new version.

~~~powershell
Set-Location $r
python -B tools/package_v4_mask.py check-lock --source-revision HEAD --platform combined
@"
import sys
from pathlib import Path
sys.path.insert(0,'tools')
import package_v4_mask as p
lock=p.read_lock(Path.cwd(),'HEAD')
for key in ('windows-exiftool','macos-exiftool'):
    pin=lock['components'][key]
    actual,items,data=p.locked_payload(p.DEFAULT_CACHE.resolve(),key,pin)
    if actual!=pin: raise ValueError(key)
    print(key,len(data),actual['distribution_sha256'])
"@ | python -B -
~~~

check-lock alone only checks source compatibility. Require both offline payload checks too.

## 4. Activate locally and accept

Close Lightroom. Stage the reviewed run-A tree beside the active directory. Never merge historical bin/exiftool with bin/ExifTool. The packer restores Mac modes from the original TAR.

~~~powershell
$bin="$dev\bin"
$next="$bin\ExifTool-next-$v"
$save="$bin\ExifTool-before-$v"
if ((Test-Path $next) -or (Test-Path $save) -or ((Get-Item "$bin\ExifTool").Name -cne 'ExifTool')) { throw 'Check existing tree' }
Copy-Item -LiteralPath $new -Destination $next -Recurse
function Get-ExifTreeHashes($dir) {
  Get-ChildItem -LiteralPath $dir -File -Recurse -Force | ForEach-Object { $_.FullName.Substring($dir.Length)+' '+(Get-FileHash -LiteralPath $_.FullName).Hash }
}
if (Compare-Object (Get-ExifTreeHashes $new) (Get-ExifTreeHashes $next) -CaseSensitive) { throw 'Copy mismatch' }
Move-Item -LiteralPath "$bin\ExifTool" -Destination $save
try { Move-Item -LiteralPath $next -Destination "$bin\ExifTool" }
catch { Move-Item -LiteralPath $save -Destination "$bin\ExifTool"; throw }
~~~

Verify the logged version, ordinary and combined Unicode paths, focus markers, Metadata Viewer, repeated calls, argument-file cleanup and absence of encoding warnings. After acceptance move the backup outside the plugin. On failure close Lightroom, move the new tree aside and restore the old directory name. Revert the corresponding maintenance changes before releasing. Leave cache evidence intact.

Use the [local packaging commands](Release-Packaging.md#4-generate-the-release-package) with the plugin release label. On macOS check the packaged executable bit, version, configuration and a known photo natively before distribution.
