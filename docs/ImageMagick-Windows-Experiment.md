# Experimental Windows ImageMagick matrix

This manual workflow builds test distributions only. It does not update the plugin, replace the production executable or run release packaging.

## Selecting builds

In **Build ImageMagick (Windows x86-64 experimental)**, select **All** for a controlled comparison. The other choices are **A**, **B**, **C**, **D** and **B+C+D**. Jobs use independent Windows 2022 runners with fail-fast disabled. Compare the recorded runner and compiler versions before attributing differences to build options.

The same PowerShell 7 script accepts these switches from the repository root.

| Variant | OpenMP | JPEG SIMD | Switches |
| --- | --- | --- | --- |
| A | Off | Off | None (default) |
| B | Off | On | `-EnableJpegSimd` |
| C | On | Off | `-EnableOpenMP` |
| D | On | On | `-EnableOpenMP -EnableJpegSimd` |

```powershell
& ./focuspoints.lrplugin/build/imagemagick-windows-x86_64/build.ps1 -EnableOpenMP -EnableJpegSimd
```

Local builds require x64 Windows, 64-bit PowerShell 7, VS 2022 C++ tools and Windows SDK, CMake, 7-Zip, and the existing baseline distribution. C and D also require the x64 VC143 OpenMP redistributable in the VS installation. Use a fresh output directory for each run. Defaults are under `%LOCALAPPDATA%\FocusPoints\ImageMagickExperiment\<variant>`, in `dist\windows-x86_64` and `logs`. For repeats use separate `-OutputDirectory` and `-DiagnosticsDirectory` paths. The ZIP is created beside the output directory.

Keep the successful build #7 as an immutable historical reference. Its magick.exe SHA-256 is `99df3f743c275ec5f765e63adafe3986db611855cd71c681f74c62da0deefd52`. Rebuilding A uses the original optimization settings. Store the new results separately, even if the executable hashes match.

## Validation and artifacts

All variants use the same pinned sources, static ImageMagick and JPEG libraries, static release CRT, x64 Q16 configuration, coder registry, delegate policy, marker checks, quality-85 scripts, relocation tests and comparison against the installed plugin baseline in the checkout.

- B and D download and hash-check NASM 2.16.03 in the temporary build tree. NASM is a build tool only. CMake must enable SIMD. The installed JPEG configuration header and static library SSE2 symbols must agree with the requested variant. No global AVX2 compiler flag is added.
- C and D use normal MSVC OpenMP. The script selects the newest numbered VS 2022 x64 VC143 OpenMP release redistributable, verifies its Microsoft signature, and checks that the staged file matches the original hash. Dependency checks cover both binaries. A child process waiting for JPEG input lets the script inspect the loaded module path before and after relocation. A system fallback fails validation. A and B reject the DLL and its import.
- Each successful job uploads `ImageMagick-windows-x86_64-<variant>` containing the corresponding ZIP. Extract into a separate directory per variant. The inner top-level directory is always `windows-x86_64`.
- Separate `-logs` and `-manifest` artifacts are requested even on failure. The JSON manifest records build settings, source hashes, tool versions, observed dependencies, loaded DLL paths, byte counts and hashes as they become available. Failed builds can have partial data. The manifest stays outside the timed distribution. Download artifacts within 14 days.

Use the standalone local benchmark for performance decisions. Compare B against A and D against C for SIMD, C against A and D against B for OpenMP, and D against A for both. The workflow benchmark uses the checkout's existing production executable as its baseline.

## Outstanding prerequisite for public release

Local experimental testing can proceed. Before distributing C or D publicly, confirm the distributor's applicable Visual Studio license and redistribution rights, including the terms for shipping the unmodified x64 release vcomp140.dll with the program. The hosted runner's installation alone does not establish those rights. Never distribute debug or system-directory copies. Record provenance and establish how application-local DLL updates will be delivered. Windows does not service that private copy automatically.

See Microsoft's [Visual Studio 2022 redistribution list](https://learn.microsoft.com/en-us/visualstudio/releases/2022/redistribution), [VC++ redistribution terms](https://learn.microsoft.com/en-us/cpp/windows/redistributing-visual-cpp-files?view=msvc-170) and [local deployment guidance](https://learn.microsoft.com/en-us/cpp/windows/deployment-in-visual-cpp?view=msvc-170).
