# Release Packaging Guide

## 1. Prepare the release

For Lua-only changes, update the plugin version and notes, review the intended source diff and commit on the release branch. No component rebuild or push is needed. Use a clean checkout. Never synchronize the development bin tree into Git.

For an upstream update see [Updating ExifTool](Updating-ExifTool.md). ExifTool updates require two verified upstream projections and a reviewed lock change. Leave the lock unchanged for routine source releases.

## 2. Determine which components need rebuilding

The offline packer uses the six pins in tools/v4-mask.lock.json. Only the selected platform's components are read. The four native distributions originate from independent builds. The locked archives in the Official Release Cache remain usable after Actions retention expires.

### Rebuild requirements

| Change | Required rebuild |
|---|---|
| Lua code | None |
| Documentation | None |
| Plugin version information | None |
| `FocusMaskResize.py` | Both Focus Mask processors |
| Windows Focus Mask build script or dependencies | Windows Focus Mask Processor |
| macOS Focus Mask build script or dependencies | macOS Focus Mask Processor |
| Focus Mask build workflow | Corresponding Focus Mask Processor |
| Marker assets bundled with the Focus Mask Processor | Both Focus Mask processors |
| macOS ImageMagick build script or workflow | macOS ImageMagick |
| Windows ImageMagick build script or workflow | Windows ImageMagick |

The local packer automatically verifies component compatibility by comparing the Git content of build-relevant files. Identical commit SHAs are not required.

## 3. Build components if necessary

For each component that requires rebuilding:

1. Open the repository's `Actions` tab.
2. Select the corresponding build workflow.
3. Click `Run workflow`.
4. Select the release branch (`v4_mask`).
5. Start the workflow and wait for successful completion.

Record the workflow run ID of each successful build.

The run ID is the numeric identifier at the end of the workflow run's URL, not the workflow run number displayed in the GitHub interface.

**Important:** Use `Run workflow` to build the latest revision. `Re-run all jobs` repeats the build using the original commit.

Preserve original archives and provenance before expiration. New builds need separate verification, cache admission and lock review. A run ID alone cannot update a locked release. For the experimental Windows ImageMagick baseline see [Component Infrastructure](../../tools/Component-Infrastructure.md).

### macOS Focus Mask Processor signatures

PyInstaller signs the individual native files, but the assembled Python framework
also needs a resource seal for its `Resources/Info.plist`. After copying the
finished onedir tree and before the CLI tests, `macos-arm64/build.sh` checks the
framework layout and links, then runs `codesign --force --sign - --timestamp=none`
on `_internal/Python.framework/Versions/<major.minor>` using the build Python
version. Complete any framework edits before this step.

The build requires a nonempty `_CodeSignature/CodeResources` in that version and
runs `codesign --verify --deep --strict --verbose=4` on the launcher, framework,
version directory, Python binary in place and every other bundled Mach-O file.
It repeats these checks after TAR extraction before running the relocated marker
test. Never re-sign the extracted copy or verify a detached copy of Python.
The experimental signature workflow can also test the final plugin ZIP.

Ad-hoc signing verifies integrity without establishing an identified developer
or providing notarization. Gatekeeper can still reject a quarantined download.
Evaluate that separately on the acceptance-test Mac.

## 4. Generate the release package

On the Windows development host use Git, Python 3.12 and the populated D:\GitHub\Focus-Points-ReleaseCache. From the repository root in Take Command / TCC use the Windows batch interpreter explicitly. In cmd.exe the cmd.exe /d /c prefix is optional. Run either command or both without changing HEAD.

~~~bat
cmd.exe /d /c tools\Package-Windows.bat M0.5
cmd.exe /d /c tools\Package-macOS.bat M0.5
~~~

M0.5 is an example label. Supply the part after Focus-Points-V4-PRE- without extension or platform. It names the files only. Check the actual plugin version before committing. Each launcher requires a clean working tree, resolves the full HEAD and runs the existing locked packer. It stages outside the cache in TEMP, then stores the verified ZIP and adjacent .zip.manifest.json in D:\GitHub\Focus-Points-ReleaseCache\releases using the packer's exclusive publication helper.

- Focus-Points-V4-PRE-M0.5-Windows.zip
- Focus-Points-V4-PRE-M0.5-macOS.zip

Check the final paths and exit status. An existing ZIP or manifest blocks that target. Inspect any existing pair before retrying. Never overwrite an earlier release. For a combined package use the standard CLI with a fresh external output path and archive both files together after validation.

~~~bat
python -B tools\package_v4_mask.py package --locked --source-revision HEAD --platform combined --output C:\workspace\Focus-Points-V4-PRE-M0.5.zip
~~~

## 5. Validate the release package

Extract the entire ZIP into a short path. Windows, macOS and combined packages each contain one folder named after the ZIP without its extension. In Lightroom Plug-in Manager, select the `focuspoints.lrplugin` folder inside it. Keep the parent folder to store different versions side by side.

Check the manifest source_commit_sha against git rev-parse HEAD, target, ZIP hash and plugin version. Test the original package in Lightroom Classic on the intended platform. Windows packaging cannot confirm native Mac execution or Gatekeeper acceptance. Never extract and repackage a Mac ZIP on Windows.

## 6. Publish the release

1. Create a GitHub Release targeting the packaged source revision.
2. Assign the appropriate version tag.
3. Add the release title and release notes.
4. Attach the original release ZIP file generated by the local packer.
5. Mark the release as a pre-release if applicable.
6. Publish the release.

## Important reminders

- Component builds are independent of each other.
- Lua-only changes do not require rebuilding binary components.
- Component compatibility is verified automatically during packaging.
- The release tag must identify the source revision used for packaging.
- Workflow definitions must also exist on the repository's default branch to be available for manual dispatch.
- Always select the intended release branch when dispatching a workflow.
- Never publish an untested release package.