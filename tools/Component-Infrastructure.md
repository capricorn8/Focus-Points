# V4 Mask component infrastructure

Layout 2 is active. Run `python -B tools/package_v4_mask.py package --source-revision REV --platform combined --output PATH.zip` with a committed revision and the qualified offline cache. The default is combined. Use windows or macos for a single platform. --locked is optional and forbids explicit run IDs. Missing or invalid locks fail closed.

The Git bin tree is a historical reference. Never install this checkout directly. Package from common Git sources and the selected locked components in a fresh tree. Windows development keeps both ExifTool projections and D-system locally, with the existing Python processor fallback when no bundled processor is installed. No development selector overrides are needed.

For historical combined sources only, supply --windows-run-id, --macos-run-id and --imagemagick-run-id together with the historical revision. Do not run the legacy Actions packaging workflow against layout 2 until separately migrated.

## Descriptor contract

CATALOG extends the three schema 2 COMPONENTS without adding import targets. Each descriptor identifies family, host, platform, component_id, source_kind, payload_format, destination, required files and directories relative to destination, integrity and compatibility policies and an exact configuration-to-transformations map. The registered policies are closed. Required paths are minimums, never filters for discarding other inventoried files.

| Family | Windows | macOS |
|---|---|---|
| FocusMaskProcessor | windows-x86_64 directory | macos-arm64 tar.gz |
| ImageMagick | windows-x86_64 nested ZIP | macos-arm64 tar.gz |
| ExifTool | windows-x86_64 ZIP | macos-perl tar.gz |

Paths follow bin/<family>/<platform>. Existing TARs already contain the platform segment. Strip that prefix only for descriptor-relative comparisons. Preserve the original tar paths, modes, links, framework seals and verified payload bytes when writing the ZIP.

## Lock schema 1

The committed tools/v4-mask.lock.json belongs to the selected Git revision. No self-referential commit field is necessary. A synthetic example is fixtures/synthetic-layout2.json. Its placeholder identities are for tests only. Never copy it into production. No lock is required for historical releases.

- Root contains integer schema 1, integer layout 2 and components keyed by exactly the six descriptor keys. Duplicate, unknown and missing keys fail.
- Each pin repeats family, platform, component_id and source_kind. payload_sha256 identifies the verified cache payload (directory tree digest or retained archive digest). distribution_sha256 identifies its release representation under the same policy. Unchanged payloads retain the same digest. Hashes are lowercase 64-digit hex. configuration and ordered transformations must match the descriptor exactly.
- Actions source contains run_id (decimal string), attempt and artifact_id (positive integers), artifact_name, commit, variant (null for original components), archive_sha256 of the outer artifact. Repository and branch follow the packager constants. compatibility maps the exact input paths to Git blob IDs. Never infer attempt 1 from an old manifest lacking it. Obtain verified evidence before pinning.
- Upstream source contains version 13.66, filename and archive_sha256. compatibility is the exact version. Windows rename-launcher preserves its full companion tree. Mac perl-subtree retains the script, lib and notices. No Actions provenance fields belong here.
- D-system means Build 8 D, OpenMP plus JPEG SIMD, with precisely omit:bin/vcomp140.dll in the release view. D-bundled retains it. B has JPEG SIMD without OpenMP. Plan C is D-system, distinct from experimental build variant C. The packager verifies D and omits only the specified DLL.
- check-lock --source-revision REV --platform windows|macos|combined validates the committed lock and selected input blobs offline. This does not authenticate archives. locked_plan accepts a callback yielding already verified pins for one selected key. Require exactly one full match. Do not mix explicit IDs with locks. Only selected keys reach the cache. The package command authenticates and stages the selected payloads before ZIP validation and publication.

## Historical production benchmark

verify-baseline reads all 16 historical blobs using imagemagick-baseline.json and validates names, modes, object IDs, lengths and SHA-256. The Git clone must contain commit 44f40b61ec9eaae1fb301c02ce3a849f7dd3c74c. A shallow checkout must explicitly obtain this revision before use. Before removing the old tree, have CI write baseline_files(repo_root) to a fresh temporary directory using each returned name and raw bytes. Pass its magick.exe via -BaselineExecutable to build.ps1. Compare-Baseline will use this path for formats, delegates, rendering and timings. Keep all companions together. P2 leaves the current script default and experimental workflow unchanged.

Run python -B tools/test_package_v4_mask.py and the Lua 5.1 script tools/test_component_paths.lua from the repository root. The latter uses SDK mocks.
