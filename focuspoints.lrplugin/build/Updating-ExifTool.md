# Updating ExifTool

Run these commands on the Windows development host from the repository root in Take Command / TCC. Use Python 3.12. Only **promote** changes production selection. For a Lua-only release skip this procedure and use [Release Packaging](Release-Packaging.md).

## 1. Prepare once

Download the original files from [the official ExifTool project](https://sourceforge.net/projects/exiftool/files/) into one directory. Keep the ZIP and TAR compressed. Use the x64 ZIP, the portable Perl distribution and the published checksum file for the same version.

- exiftool-VERSION_64.zip
- Image-ExifTool-VERSION.tar.gz
- checksums-VERSION.txt

Replace 13.66 below with the candidate version. Change the download path as needed. The existing 13.66 entries are already in production and will refuse reimport.

~~~bat
cd /d D:\GitHub\Focus-Points
set ET=13.66
set SRC=C:\Users\Karsten\Downloads
python -B tools\update_exiftool.py prepare %ET% --source "%SRC%"
~~~

Stop on any error. The tool checks both SHA-256 values, wrapper names, embedded launcher and module versions, Windows x64 headers, Perl runtime, archive paths and types, collisions, required files and Perl modes. It strips enclosing directories, renames the Windows launcher, retains its companion tree and selects the Perl launcher, lib and README. Review any new upstream license requirements. The local checksum file must come from the trusted publisher. It is not independently signed by this tool.

Prepared originals, checksum documents, inventories and manifests are stored in D:\GitHub\Focus-Points-ReleaseCache\components\ExifTool under windows-x86_64\VERSION and macos-perl\VERSION. A separate receipt in C:\workspace\FPV-ExifTool\prepared-VERSION.json binds both manifest hashes. Back up these receipts with the cache. Existing entries are never overwritten. Preparing a version does not select it. You can stop here indefinitely.

## 2. Activate for development

Close Lightroom. Confirm the regular plugin path is L:\Plugins\focuspoints.v4_mask.lrdevplugin. Use the same ET value throughout. After reopening a terminal, set it again.

~~~bat
python -B tools\update_exiftool.py activate %ET%
~~~

Both cache entries are verified against the receipt and reconstructed before touching the plugin. The tool replaces the entire bin\ExifTool directory by same-volume renames. No legacy overlay or merge occurs. Backups and activation history are beside the plugin under .focuspoints.v4_mask.lrdevplugin-ExifTool. Preserve that directory. The old pair is restored on a failed switch or verification. The production lock and plugin-owned ExifTool.config stay unchanged.

**Functional acceptance** â€” In the regular development plugin verify the logged version and correct metadata and AF markers for a known ASCII photo and a combined Japanese filename and directory. Check Metadata Viewer, repeat extraction and look for encoding warnings, failed commands and leftover argument files. Compare results with the previous version. The packer retains executable permissions from the TAR. Native Mac operation still needs a Mac test with a packaged plugin before distribution.

## 3. Reject or postpone

If the candidate was only prepared, do nothing. If activated, close Lightroom and run

~~~bat
python -B tools\update_exiftool.py rollback
~~~

Rollback restores the immediate previous pair, even without the cache or download directory. It verifies the current tree and backup first. It never changes production selection. Do not edit the installed tree by hand. Restart Lightroom and check the previous version. To reconsider a candidate later, run activate with the same version, without repeating prepare.

## 4. Promote only after acceptance

Return to the repository root. Start with a clean working tree and confirm the candidate is still active. The flag is your explicit acceptance, not an automated Lightroom test.

~~~bat
git status --short
python -B tools\update_exiftool.py promote %ET% --accepted
git diff -- tools/v4-mask.lock.json
git diff --check
~~~

Only windows-exiftool and macos-exiftool may differ. New upstream pins include source.manifest_sha256, replacing the need to edit Python admission constants. Existing 13.66 pins still use their original fixed receipts. Review and commit the lock before packaging. The packer reads the selected commit. To withdraw a promotion, restore the previous lock revision through Git after review. Development rollback alone never reverses promotion.

~~~bat
python -B tools\package_v4_mask.py check-lock --source-revision HEAD --platform combined
cmd.exe /d /c tools\Package-Windows.bat M0.5
cmd.exe /d /c tools\Package-macOS.bat M0.5
~~~

M0.5 is an example **plugin release label**. Choose an unused label. See [Release Packaging](Release-Packaging.md) for output locations.

## Recovery limits

Use one operation at a time. Windows has no single atomic exchange of these two populated directories. Keep Lightroom closed throughout activation and rollback. A power loss, forced termination or an OS lock that prevents restoration can require manual recovery. If interrupted, preserve the activation history, cache and C:\workspace\FPV-ExifTool\updating guard. Inspect both paths and the last backup before removing a stale guard. Do not combine parts of two versions or delete a conflicting cache entry. A changed upstream format, missing receipt or failed validation requires review.
