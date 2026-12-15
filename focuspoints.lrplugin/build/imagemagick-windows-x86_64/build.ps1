[CmdletBinding()]
param(
    [string]$OutputDirectory,
    [string]$DiagnosticsDirectory,
    [string]$BaselineExecutable = '',
    [ValidateRange(1, 20)][int]$BenchmarkRuns = 5,
    [switch]$KeepBuild,
    [switch]$EnableOpenMP,
    [switch]$EnableJpegSimd
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Variant = @('A','B','C','D')[(2 * [int]$EnableOpenMP.IsPresent + [int]$EnableJpegSimd.IsPresent)]
$Experiment = Join-Path $env:LOCALAPPDATA "FocusPoints\ImageMagickExperiment\$Variant"
if (!$OutputDirectory) { $OutputDirectory = Join-Path $Experiment 'dist\windows-x86_64' }
if (!$DiagnosticsDirectory) { $DiagnosticsDirectory = Join-Path $Experiment 'logs' }
$NasmVersion = '2.16.03'
$NasmSha = '3ee4782247bcb874378d02f7eab4e294a84d3d15f3f6ee2de2f47a46aa7226e6'
$ImVersion = '7.1.2-37'
$ImSha = 'cca061f7a353652c837f5d47c7aef95b33b41aa3583073a04e24620bba9cfe7f'
$JpegVersion = '3.1.3'
$JpegSha = '075920b826834ac4ddf97661cc73491047855859affd671d52079c6867c1c6c0'
$ConfigureVersion = '2026.12.06.1514'
$ConfigureSha = '3b2d0847abfb05b63aa584bade095e7d0983c595cadb602c9bd26dbac0d970d3'
$TemplatesSha = '18f9ec6cbf5f55785096efe96274b2a1348f7c3f0c85ffaded8fede37d51d6ea'
$PluginRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if (-not $BaselineExecutable) { $BaselineExecutable = Join-Path $PluginRoot 'bin\ImageMagick\magick.exe' }

# The workflow uses PowerShell 7, whose Process API supports argument lists
# and terminating a process together with its descendants.
if ($PSVersionTable.PSVersion.Major -lt 7) { throw 'PowerShell 7 or later is required.' }
$script:ProgressLog = $null
$script:NativeLog = $null
$script:CurrentOperation = 'initialization'

function Write-BuildProgress {
    param([string]$Message)
    $Line = '{0} {1}' -f [DateTimeOffset]::Now.ToString('o'), $Message
    [Console]::WriteLine($Line)
    if ($script:ProgressLog) { [IO.File]::AppendAllText($script:ProgressLog, $Line + [Environment]::NewLine) }
}

function Invoke-BuildStep {
    param([string]$Name, [scriptblock]$Action)
    $Previous = $script:CurrentOperation
    $script:CurrentOperation = $Name
    $Watch = [Diagnostics.Stopwatch]::StartNew()
    Write-BuildProgress "START $Name"
    try {
        & $Action
        $Watch.Stop()
        Write-BuildProgress ("DONE {0} elapsed={1:F2}s" -f $Name, $Watch.Elapsed.TotalSeconds)
    } catch {
        $Watch.Stop()
        Write-BuildProgress ("FAILED {0} elapsed={1:F2}s error={2}" -f $Name, $Watch.Elapsed.TotalSeconds, $_.Exception.Message)
        throw
    } finally { $script:CurrentOperation = $Previous }
}

function Invoke-LoggedProcess {
    param(
        [string]$Executable, [string[]]$Arguments = @(),
        [ValidateRange(1, 14400)][int]$TimeoutSeconds = 300,
        [string]$WorkingDirectory = '',
        [switch]$Capture, [switch]$Quiet,
        [int[]]$AllowedExitCodes = @(0)
    )
    $Command = ConvertTo-Json -Compress -InputObject (@($Executable) + @($Arguments))
    Write-BuildProgress "PROCESS START operation=$script:CurrentOperation timeout=${TimeoutSeconds}s command=$Command"
    $Watch = [Diagnostics.Stopwatch]::StartNew()
    $Process = [Diagnostics.Process]::new()
    $Writer = $null
    $Started = $false
    $OutText = [Text.StringBuilder]::new()
    $ErrText = [Text.StringBuilder]::new()
    try {
        $Info = [Diagnostics.ProcessStartInfo]::new()
        $Info.FileName = $Executable
        foreach ($Argument in $Arguments) { $Info.ArgumentList.Add($Argument) }
        if ($WorkingDirectory) { $Info.WorkingDirectory = $WorkingDirectory }
        $Info.UseShellExecute = $false
        $Info.CreateNoWindow = $true
        $Info.RedirectStandardInput = $true
        $Info.RedirectStandardOutput = $true
        $Info.RedirectStandardError = $true
        $Process.StartInfo = $Info
        if ($script:NativeLog) {
            $Writer = [IO.StreamWriter]::new($script:NativeLog, $true)
            $Writer.AutoFlush = $true
            $Writer.WriteLine("=== $script:CurrentOperation $Command ===")
        }
        $Started = $Process.Start()
        if (-not $Started) { throw 'Process could not be started.' }
        $Process.StandardInput.Close()
        $OutTask = $Process.StandardOutput.ReadLineAsync()
        $ErrTask = $Process.StandardError.ReadLineAsync()
        while ($null -ne $OutTask -or $null -ne $ErrTask -or -not $Process.HasExited) {
            if ($Watch.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                if (-not $Process.HasExited) { $Process.Kill($true) }
                [void]$Process.WaitForExit(10000)
                $Code = if ($Process.HasExited) { $Process.ExitCode } else { 'unknown' }
                throw "Timed out after $TimeoutSeconds seconds; exit=$Code; command=$Command"
            }
            if ($null -ne $OutTask -and $OutTask.IsCompleted) {
                $Line = $OutTask.GetAwaiter().GetResult()
                if ($null -eq $Line) { $OutTask = $null } else {
                    if ($Capture) { [void]$OutText.AppendLine($Line) }
                    if ($Writer) { $Writer.WriteLine("[stdout] $Line") }
                    if (-not $Quiet) { [Console]::WriteLine($Line) }
                    $OutTask = $Process.StandardOutput.ReadLineAsync()
                }
            }
            if ($null -ne $ErrTask -and $ErrTask.IsCompleted) {
                $Line = $ErrTask.GetAwaiter().GetResult()
                if ($null -eq $Line) { $ErrTask = $null } else {
                    if ($Capture) { [void]$ErrText.AppendLine($Line) }
                    if ($Writer) { $Writer.WriteLine("[stderr] $Line") }
                    if (-not $Quiet) { [Console]::Error.WriteLine($Line) }
                    $ErrTask = $Process.StandardError.ReadLineAsync()
                }
            }
            $Pending = @()
            if ($null -ne $OutTask) { $Pending += [Threading.Tasks.Task]$OutTask }
            if ($null -ne $ErrTask) { $Pending += [Threading.Tasks.Task]$ErrTask }
            if ($Pending.Count -gt 0) { [void][Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]$Pending, 200) }
            elseif (-not $Process.HasExited) { [void]$Process.WaitForExit(200) }
        }
        $Process.WaitForExit()
        $Code = $Process.ExitCode
        $Watch.Stop()
        if ($Code -notin $AllowedExitCodes) { throw "exit=$Code; command=$Command" }
        Write-BuildProgress ("PROCESS DONE operation={0} exit={1} elapsed={2:F2}s" -f $script:CurrentOperation, $Code, $Watch.Elapsed.TotalSeconds)
        if ($Capture) { return [pscustomobject]@{ ExitCode=$Code; Stdout=$OutText.ToString(); Stderr=$ErrText.ToString() } }
    } catch {
        $Watch.Stop()
        $FailureCode = if ($Started -and $Process.HasExited) { $Process.ExitCode } else { 'not available' }
        Write-BuildProgress ("PROCESS FAILED operation={0} exit={1} elapsed={2:F2}s command={3} error={4}" -f $script:CurrentOperation, $FailureCode, $Watch.Elapsed.TotalSeconds, $Command, $_.Exception.Message)
        throw
    } finally {
        if ($Started -and -not $Process.HasExited) {
            try { $Process.Kill($true); [void]$Process.WaitForExit(10000) }
            catch { Write-BuildProgress "WARNING could not terminate process tree: $($_.Exception.Message)" }
        }
        $Process.Dispose()
        if ($Writer) { $Writer.Dispose() }
    }
}

function Invoke-Checked {
    param([string]$Executable, [string[]]$Arguments, [int]$TimeoutSeconds = 300)
    Invoke-LoggedProcess -Executable $Executable -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
}

function Expand-SourceArchive {
    param([string]$Name, [string]$Archive, [string]$Format, [string]$SourceDirectory)

    # Keep binary TAR data out of the line-oriented process logger.
    $TarPath = Join-Path $Work ([IO.Path]::GetFileNameWithoutExtension($Archive))
    Invoke-BuildStep "Decompress $Name source ($Format)" {
        Invoke-Checked $SevenZip @('x',"-t$Format",'-y','-bd',"-o$Work",$Archive) 300
        if (-not (Test-Path -LiteralPath $TarPath -PathType Leaf)) { throw "Missing TAR: $TarPath" }
    }
    Invoke-BuildStep "Extract $Name source (tar)" {
        Invoke-Checked $SevenZip @('x','-ttar','-y','-bd',"-o$Work",$TarPath) 600
        if (-not (Test-Path -LiteralPath (Join-Path $Work $SourceDirectory) -PathType Container)) {
            throw "Missing source directory: $SourceDirectory"
        }
    }
}

function Get-PinnedDownload {
    param([string]$Uri, [string]$Path, [string]$Sha256)
    $Name = Split-Path $Path -Leaf
    Invoke-BuildStep "Download $Name" {
        $Request = @{ Uri=$Uri; OutFile=$Path; UseBasicParsing=$true; TimeoutSec=600 }
        if ((Get-Command Invoke-WebRequest).Parameters.ContainsKey('OperationTimeoutSeconds')) {
            $Request['OperationTimeoutSeconds'] = 600
        }
        Invoke-WebRequest @Request
    }
    Invoke-BuildStep "Verify SHA-256 $Name" {
        $Actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
        if ($Actual -ne $Sha256) { throw "SHA-256 mismatch for $Path. Expected $Sha256, got $Actual." }
        Write-BuildProgress "Verified SHA-256 $Actual"
    }
}

function Find-VisualStudioTool {
    param([string]$RelativePath)
    $ProgramFilesX86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    $VsWhere = Join-Path $ProgramFilesX86 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $VsWhere)) { throw 'Visual Studio Installer / vswhere was not found.' }
    $Result = Invoke-LoggedProcess -Executable $VsWhere -Arguments @('-latest','-products','*','-version','[17.0,18.0)','-requires','Microsoft.VisualStudio.Component.VC.Tools.x86.x64','-property','installationPath') -TimeoutSeconds 60 -Capture -Quiet
    $VsRoot = $Result.Stdout.Trim()
    if (-not $VsRoot) { throw 'Visual Studio 2022 with the x64 C++ toolset is required.' }
    $Tool = Join-Path $VsRoot $RelativePath
    if (-not (Test-Path -LiteralPath $Tool)) { throw "Required Visual Studio tool not found: $Tool" }
    return $Tool
}

function Write-Utf8 {
    param([string]$Path, [string]$Text)
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Quote-MagickToken {
    param([string]$Value)
    # Match the ImageMagick script token quoting used by MogrifyUtils.lua.
    $Single = [string][char]39
    $Escaped = $Single + [char]92 + $Single + $Single
    return $Single + $Value.Replace($Single, $Escaped) + $Single
}

function Invoke-MagickCapture {
    param([string]$Executable, [string[]]$Arguments)
    $Result = Invoke-LoggedProcess -Executable $Executable -Arguments $Arguments -TimeoutSeconds 300 -Capture -Quiet
    return ($Result.Stdout + $Result.Stderr).TrimEnd()
}

function Write-PluginScript {
    param([string]$Path, [string]$InputImage, [string]$OutputImage, [string]$Size, [int]$Markers)
    $Lines = New-Object 'System.Collections.Generic.List[string]'
    $Lines.Add('-read ' + (Quote-MagickToken $InputImage))
    $Lines.Add("-resize $Size")
    $Lines.Add('-fill none')
    $Lines.Add('-stroke red -fill red -draw "circle 100,100 103,100" -fill none')
    $Lines.Add('-strokewidth 2 -stroke yellow -draw "roundRectangle 160,80 320,220 1,1"')
    $Lines.Add('-strokewidth 3 -stroke blue -draw "polyline 450,80 420,85 415,125 445,120 450,80"')
    $Quote = [string][char]34
    for ($Index = 0; $Index -lt $Markers; $Index++) {
        $X = 12 + (($Index * 37) % 540)
        $Y = 12 + (($Index * 23) % 340)
        $Lines.Add("-strokewidth 2 -stroke lime -draw " + $Quote + "roundRectangle $X,$Y $($X+12),$($Y+8) 1,1" + $Quote)
    }
    $Lines.Add('-quality 85')
    $Lines.Add('-write ' + (Quote-MagickToken $OutputImage))
    Write-Utf8 $Path ($Lines -join [Environment]::NewLine)
}

function Test-MarkerColors {
    param([string]$Executable, [string]$Image)
    foreach ($Sample in @(
        @{X=100;Y=100;RGB=@(255,0,0)},
        @{X=160;Y=120;RGB=@(255,255,0)},
        @{X=420;Y=85;RGB=@(0,0,255)}
    )) {
        # identify -format decodes the JPEG and evaluates the pixel. Neither TXT nor
        # INFO is registered in the minimal build.
        $Point = "$($Sample.X),$($Sample.Y)"
        $Hex = Invoke-MagickCapture $Executable @('identify','-format',"%[hex:p{$Point}]",$Image)
        if ($Hex -notmatch '^[0-9a-fA-F]{6}$') {
            throw "Cannot read marker pixel at $Point in $Image (expected six RGB hex digits, got '$Hex')"
        }
        for ($Channel = 0; $Channel -lt 3; $Channel++) {
            $Value = [Convert]::ToInt32($Hex.Substring($Channel * 2, 2), 16)
            if ([math]::Abs($Value - $Sample.RGB[$Channel]) -gt 65) {
                throw "Unexpected marker color at $Point : $Hex"
            }
        }
        Write-Host "Marker color at $Point : $Hex"
    }
}

function Install-OpenMPRuntime {
    param([string]$Destination)
    # Use only the VS 2022 x64 release redistributable, never PATH or System32.
    $Redist = Find-VisualStudioTool 'VC\Redist\MSVC'
    $Candidates = @(Get-ChildItem -LiteralPath $Redist -Directory |
        Where-Object Name -Match '^14\.\d+\.\d+$' |
        Sort-Object { [version]$_.Name } -Descending |
        ForEach-Object { Join-Path $_.FullName 'x64\Microsoft.VC143.OpenMP\vcomp140.dll' } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
    if (!$Candidates.Count) { throw "No VS 2022 x64 OpenMP redistributable under $Redist" }
    $Source = $Candidates[0]
    $Signature = Get-AuthenticodeSignature -LiteralPath $Source
    if ($Signature.Status -ne 'Valid' -or $Signature.SignerCertificate.Subject -notmatch '(^|, )O=Microsoft Corporation(,|$)') {
        throw "Unverified Microsoft OpenMP redistributable: $Source ($($Signature.Status))"
    }
    $Hash = (Get-FileHash -LiteralPath $Source).Hash
    Copy-Item -LiteralPath $Source -Destination $Destination
    if ((Get-FileHash -LiteralPath $Destination).Hash -ne $Hash) { throw 'OpenMP copy mismatch.' }
    $Version = [Diagnostics.FileVersionInfo]::GetVersionInfo($Source).FileVersion
    Write-BuildProgress "OpenMP source=$Source version=$Version SHA256=$Hash"
    $Manifest.Runtime = @{ Bytes=(Get-Item -LiteralPath $Source).Length; Source=$Source; Version=$Version; SHA256=$Hash; Signer=$Signature.SignerCertificate.Subject }
}

function Test-LoadedOpenMP {
    param([string]$Executable, [string]$Expected)
    # Keep magick waiting for a JPEG on stdin until we have inspected its loader.
    # An installed system DLL could otherwise mask a broken portable distribution.
    $Process = [Diagnostics.Process]::new()
    $Info = $Process.StartInfo
    $Info.FileName = $Executable
    $Info.WorkingDirectory = [IO.Path]::GetDirectoryName($Executable)
    $Info.UseShellExecute = $false
    $Info.RedirectStandardInput = $true
    $Info.RedirectStandardOutput = $true
    $Info.RedirectStandardError = $true
    foreach ($Arg in 'jpeg:-','null:') { $Info.ArgumentList.Add($Arg) }
    $Started = $false
    try {
        $Started = $Process.Start()
        if (!$Started) { throw 'Cannot start OpenMP loader probe.' }
        $Watch = [Diagnostics.Stopwatch]::StartNew()
        do {
            if ($Process.HasExited) { throw "OpenMP probe exited early: $($Process.ExitCode)" }
            $Process.Refresh()
            $Module = $Process.Modules | Where-Object ModuleName -EQ 'vcomp140.dll'
            if ($Module) {
                Write-BuildProgress "OpenMP loaded from $($Module.FileName)"
                if ($Module.FileName -ne $Expected) { throw "Expected $Expected, loaded $($Module.FileName)" }
                return $Module.FileName
            }
            Start-Sleep -Milliseconds 100
        } while ($Watch.Elapsed.TotalSeconds -lt 15)
        throw 'Timed out waiting for vcomp140.dll.'
    } finally {
        try {
            if ($Started -and !$Process.HasExited) {
                $Process.StandardInput.Close()
                if (!$Process.WaitForExit(2000)) { $Process.Kill($true); [void]$Process.WaitForExit(5000) }
            }
        } finally { $Process.Dispose() }
    }
}

function Test-JpegSimd {
    param([string]$Header, [string]$Members, [bool]$Expected)
    $Configured = $Header -match '(?m)^#define\s+WITH_SIMD\s+1\s*$'
    $Assembled = $Members -match '(?i)jsimd_\w+_sse2\b'
    Write-BuildProgress "JPEG SIMD requested=$Expected configured=$Configured SSE2 symbols=$Assembled"
    if ($Configured -ne $Expected -or $Assembled -ne $Expected) { throw 'Static JPEG SIMD configuration mismatch.' }
}

function Test-Distribution {
    param([string]$Root, [string]$TestRoot, [string]$DumpBin)
    $Exe = Join-Path $Root 'bin\magick.exe'
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { throw "Missing $Exe" }
    $Version = Invoke-MagickCapture $Exe @('-version')
    Write-Host $Version
    if ($Version -notmatch 'ImageMagick 7\.1\.2-37\b' -or $Version -notmatch '\bQ16\b' -or
        $Version -match 'HDRI|OpenCL' -or ($Version -match '\bOpenMP\b') -ne $EnableOpenMP.IsPresent) { throw 'Unexpected ImageMagick build configuration.' }
    $Manifest.ImageMagickVersionOutput = $Version
    $Manifest.ResourceLimits = Invoke-MagickCapture $Exe @('-list','resource')
    $Formats = Invoke-MagickCapture $Exe @('-list', 'format')
    Write-Utf8 (Join-Path $DiagnosticsDirectory 'formats.txt') $Formats
    if ($Formats -notmatch '(?im)^\s*JPEG\*?\s+(?:JPEG\*?\s+)?rw[-+]?\s') {
        throw 'JPEG read/write capability was not reported.'
    }
    $Delegates = Invoke-MagickCapture $Exe @('-list', 'delegate')
    Write-Utf8 (Join-Path $DiagnosticsDirectory 'delegates.txt') $Delegates
    if ($Version -notmatch '(?im)^Delegates \(built-in\):\s+jpeg\s*$' -or
        $Formats -match '(?im)^\s*(?:PS[23]?|EPS\w*|PDF)\*?\s' -or $Delegates -match 'gswin(?:32|64)c|@PSDelegate@') {
        throw 'Unexpected delegate or PostScript support in minimal build.'
    }
    $Config = Invoke-MagickCapture $Exe @('-list', 'configure')
    Write-Utf8 (Join-Path $DiagnosticsDirectory 'configure-runtime.txt') $Config
    if ($Config.IndexOf((Join-Path $Root 'bin'), [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        throw "Runtime configuration discovery did not report the staged bin directory: $Root"
    }
    Invoke-BuildStep ("Dependency inspection " + $Root) {
        $Runtime = Join-Path (Split-Path $Exe) 'vcomp140.dll'
        $Binaries = @($Exe)
        if ((Test-Path -LiteralPath $Runtime -PathType Leaf) -ne $EnableOpenMP.IsPresent) {
            throw "Unexpected OpenMP runtime layout: $Root"
        }
        if ($EnableOpenMP) {
            if ((Get-FileHash -LiteralPath $Runtime).Hash -ne $Manifest.Runtime.SHA256) { throw 'OpenMP hash mismatch.' }
            $Binaries += $Runtime
        }
        foreach ($Binary in $Binaries) {
            $Headers = (Invoke-LoggedProcess -Executable $DumpBin -Arguments @('/headers',$Binary) -TimeoutSeconds 120 -Capture -Quiet).Stdout
            if ($Headers -notmatch '8664 machine \(x64\)') { throw "Expected x64 PE: $Binary" }
            $Imports = (Invoke-LoggedProcess -Executable $DumpBin -Arguments @('/dependents',$Binary) -TimeoutSeconds 120 -Capture -Quiet).Stdout
            Write-Host $Imports
            $Allowed = @('KERNEL32','USER32','ADVAPI32','GDI32','SHELL32','OLE32','OLEAUT32',
                'COMDLG32','COMCTL32','WS2_32','MSIMG32','BCRYPT','DNSAPI','IPHLPAPI',
                'GDIPLUS','URLMON','SHLWAPI','RPCRT4','WINMM','IMM32','VERSION','DWMAPI',
                'UXTHEME','MSVCRT','UCRTBASE','NORMALIZ','CRYPT32','PSAPI','SETUPAPI',
                'WINDOWSCODECS','WINHTTP','NETAPI32','WTSAPI32','COMBASE')
            $Names = [regex]::Matches($Imports, '(?im)^\s+([a-z0-9_.-]+)\.dll\s*$')
            if ($Names.Count -eq 0) { throw 'No PE imports were identified.' }
            $Dependencies = @($Names | ForEach-Object { $_.Groups[1].Value.ToUpperInvariant() })
            $Manifest.Dependencies[(Split-Path $Binary -Leaf)] = $Dependencies
            $NeedsOpenMP = $Binary -eq $Exe -and $EnableOpenMP
            if ($NeedsOpenMP) { $Allowed += 'VCOMP140' }
            if (($Dependencies -contains 'VCOMP140') -ne $NeedsOpenMP) {
                throw "Unexpected OpenMP import configuration for $Binary"
            }
            foreach ($Match in $Names) {
                $Name = $Match.Groups[1].Value.ToUpperInvariant()
                if ($Name -notin $Allowed -and $Name -notmatch '^(API|EXT)-MS-WIN-') {
                    throw "Unexpected non-system runtime dependency: $Name"
                }
            }
        }
        if ($EnableOpenMP) {
            $Manifest.LoadedRuntimePaths += (Test-LoadedOpenMP $Exe $Runtime)
        }
    }

    New-Item -ItemType Directory -Force -Path $TestRoot | Out-Null
    $InputImage = Join-Path $TestRoot ("input O" + [char]39 + "Brien " + [char]0x00E9 + '.jpg')
    $OutputImage = Join-Path $TestRoot ("output O" + [char]39 + "Brien " + [char]0x00E9 + '.jpg')
    $ScriptFile = Join-Path $TestRoot 'plugin drawing commands.mgk'
    Invoke-Checked $Exe @('-size','1200x800','gradient:#245070-#ffffff','-quality','90',$InputImage)
    Write-PluginScript $ScriptFile $InputImage $OutputImage '600x600' 20
    Invoke-Checked $Exe @('-script', $ScriptFile)
    if (-not (Test-Path -LiteralPath $OutputImage -PathType Leaf)) { throw "No JPEG output: $OutputImage" }
    $Info = Invoke-MagickCapture $Exe @('identify','-format','%m %wx%h %Q',$OutputImage)
    if ($Info -ne 'JPEG 600x400 85') { throw "Unexpected output format, dimensions or quality: $Info" }
    Test-MarkerColors $Exe $OutputImage
    Write-Host "JPEG script smoke test passed: $Info"
}

function Compare-Baseline {
    param([string]$Exe, [string]$TestRoot)
    if (-not (Test-Path -LiteralPath $BaselineExecutable -PathType Leaf)) { throw "Baseline executable missing: $BaselineExecutable" }
    Write-Utf8 (Join-Path $DiagnosticsDirectory 'baseline-version.txt') (Invoke-MagickCapture $BaselineExecutable @('-version'))
    Write-Utf8 (Join-Path $DiagnosticsDirectory 'baseline-formats.txt') (Invoke-MagickCapture $BaselineExecutable @('-list','format'))
    Write-Utf8 (Join-Path $DiagnosticsDirectory 'baseline-delegates.txt') (Invoke-MagickCapture $BaselineExecutable @('-list','delegate'))
    New-Item -ItemType Directory -Force -Path $TestRoot | Out-Null
    # Compare identical JPEG input and marker commands using both processors.
    $Fixture = Join-Path $TestRoot 'comparison-input.jpg'
    $OldOutput = Join-Path $TestRoot 'comparison-old.jpg'
    $NewOutput = Join-Path $TestRoot 'comparison-new.jpg'
    $Commands = Join-Path $TestRoot 'comparison.mgk'
    Invoke-Checked $Exe @('-size','1200x800','gradient:#245070-#ffffff','-quality','90',$Fixture)
    Write-PluginScript $Commands $Fixture $OldOutput '600x600' 20
    Invoke-Checked $BaselineExecutable @('-script',$Commands)
    Test-MarkerColors $BaselineExecutable $OldOutput
    Write-PluginScript $Commands $Fixture $NewOutput '600x600' 20
    Invoke-Checked $Exe @('-script',$Commands)
    Test-MarkerColors $Exe $NewOutput
    $Comparison = Invoke-LoggedProcess -Executable $Exe -Arguments @('compare','-metric','RMSE',$OldOutput,$NewOutput,'null:') -TimeoutSeconds 300 -Capture -Quiet -AllowedExitCodes @(0,1)
    $Metric = ($Comparison.Stdout + $Comparison.Stderr).TrimEnd()
    Write-Utf8 (Join-Path $DiagnosticsDirectory 'visual-comparison-rmse.txt') $Metric
    $Results = @()
    foreach ($Size in @('1200x800','4000x3000','8000x6000')) {
        $InputImage = Join-Path $TestRoot "input-$Size.jpg"
        $OutputImage = Join-Path $TestRoot "output-$Size.jpg"
        $ScriptFile = Join-Path $TestRoot "benchmark-$Size.mgk"
        Invoke-Checked $Exe @('-size',$Size,'gradient:#245070-#ffffff','-quality','90',$InputImage)
        Write-PluginScript $ScriptFile $InputImage $OutputImage '1600x1200' 250
        foreach ($Candidate in @(@{Name='baseline';Path=$BaselineExecutable}, @{Name='experimental';Path=$Exe})) {
            Invoke-Checked $Candidate.Path @('-script',$ScriptFile)
            $Samples = @()
            for ($Run = 0; $Run -lt $BenchmarkRuns; $Run++) {
                $Watch = [Diagnostics.Stopwatch]::StartNew()
                Invoke-Checked $Candidate.Path @('-script',$ScriptFile)
                $Watch.Stop()
                $Samples += $Watch.Elapsed.TotalMilliseconds
            }
            $Info = Invoke-MagickCapture $Candidate.Path @('identify','-format','%m %wx%h %Q',$OutputImage)
            $Sorted = @($Samples | Sort-Object)
            $Results += [pscustomobject]@{
                Input=$Size; Processor=$Candidate.Name; Runs=$BenchmarkRuns
                MedianMs=[math]::Round($Sorted[[int][math]::Floor($Sorted.Count / 2)], 2)
                Output=$Info; SamplesMs=($Samples | ForEach-Object { [math]::Round($_,2) }) -join ','
            }
        }
        $Pair = @($Results | Where-Object Input -eq $Size)
        if ($Pair[0].Output -ne $Pair[1].Output) { throw "Baseline output mismatch at $Size." }
    }
    $Results | Export-Csv -NoTypeInformation -Encoding UTF8 (Join-Path $DiagnosticsDirectory 'benchmark.csv')
    $Results | Format-Table -AutoSize | Out-Host
}

if (-not [Environment]::Is64BitProcess -or $env:OS -ne 'Windows_NT') { throw 'Run this build in 64-bit PowerShell on Windows.' }
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
$DiagnosticsDirectory = [IO.Path]::GetFullPath($DiagnosticsDirectory)
if (Test-Path -LiteralPath $OutputDirectory) { throw "Output already exists: $OutputDirectory" }
New-Item -ItemType Directory -Force -Path $DiagnosticsDirectory | Out-Null
$script:ProgressLog = Join-Path $DiagnosticsDirectory 'operations.log'
$script:NativeLog = Join-Path $DiagnosticsDirectory 'native-process.log'
[IO.File]::WriteAllText($script:ProgressLog, '')
[IO.File]::WriteAllText($script:NativeLog, '')
$Work = Join-Path ([IO.Path]::GetTempPath()) ('focuspoints-im-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Work | Out-Null
$ManifestPath = Join-Path $DiagnosticsDirectory "manifest-$Variant.json"
$Manifest = [ordered]@{
    Variant=$Variant; OpenMP=$EnableOpenMP.IsPresent; JpegSimd=$EnableJpegSimd.IsPresent
    Commit=$env:GITHUB_SHA; Run=$env:GITHUB_RUN_ID; Attempt=$env:GITHUB_RUN_ATTEMPT; RunnerImage=$env:ImageVersion
    ImageMagick=@{Version=$ImVersion; SHA256=$ImSha}
    Jpeg=@{Version=$JpegVersion; SHA256=$JpegSha}
    Configure=@{Version=$ConfigureVersion; SHA256=$ConfigureSha; TemplatesSHA256=$TemplatesSha}
    Nasm=$null; Runtime=$null; Dependencies=@{}; LoadedRuntimePaths=@(); Status='Incomplete'
}
Start-Transcript -Path (Join-Path $DiagnosticsDirectory 'build.log') -Force | Out-Null
try {
    Write-BuildProgress "Variant $Variant OpenMP=$EnableOpenMP JPEG SIMD=$EnableJpegSimd"
    $MsBuild = Invoke-BuildStep 'Locate MSBuild' { Find-VisualStudioTool 'MSBuild\Current\Bin\amd64\MSBuild.exe' }
    $ToolsetRoot = Invoke-BuildStep 'Locate MSVC toolset' { Find-VisualStudioTool 'VC\Tools\MSVC' }
    $Toolset = Get-ChildItem -LiteralPath $ToolsetRoot -Directory | Sort-Object Name -Descending | Select-Object -First 1
    $DumpBin = Join-Path $Toolset.FullName 'bin\Hostx64\x64\dumpbin.exe'
    if (-not (Test-Path -LiteralPath $DumpBin)) { throw "dumpbin not found: $DumpBin" }
    $Manifest.MSBuild = [Diagnostics.FileVersionInfo]::GetVersionInfo($MsBuild).FileVersion
    $Manifest.Toolset = $Toolset.Name
    $Manifest.Compiler = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $Toolset.FullName 'bin\Hostx64\x64\cl.exe')).FileVersion
    $ImArchive = Join-Path $Work 'imagemagick.tar.xz'
    $JpegArchive = Join-Path $Work 'jpeg.tar.gz'
    $ConfigureArchive = Join-Path $Work 'files.zip'
    $ConfigureExe = Join-Path $Work 'Configure\Configure.exe'
    New-Item -ItemType Directory -Path (Split-Path $ConfigureExe) | Out-Null
    Get-PinnedDownload "https://download.imagemagick.org/archive/releases/ImageMagick-$ImVersion.tar.xz" $ImArchive $ImSha
    Get-PinnedDownload "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/$JpegVersion/libjpeg-turbo-$JpegVersion.tar.gz" $JpegArchive $JpegSha
    $ConfigureBase = "https://github.com/ImageMagick/Configure/releases/download/$ConfigureVersion"
    Get-PinnedDownload "$ConfigureBase/Configure.Release.x64.exe" $ConfigureExe $ConfigureSha
    Get-PinnedDownload "$ConfigureBase/files.zip" $ConfigureArchive $TemplatesSha

    $SevenZip = Invoke-BuildStep 'Identify 7-Zip' {
        $Exe = Join-Path $env:ProgramFiles '7-Zip\7z.exe'
        if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { throw "7-Zip not found: $Exe" }
        $Version = [Diagnostics.FileVersionInfo]::GetVersionInfo($Exe).FileVersion
        Write-BuildProgress "7-Zip path=$Exe version=$Version"
        $Manifest.SevenZip = $Version
        return $Exe
    }
    Expand-SourceArchive 'ImageMagick' $ImArchive 'xz' "ImageMagick-$ImVersion"
    Expand-SourceArchive 'libjpeg-turbo' $JpegArchive 'gzip' "libjpeg-turbo-$JpegVersion"
    Invoke-BuildStep 'Extract Visual Studio templates' {
        $Destination = (Split-Path $ConfigureExe).Replace("'", "''")
        $ArchivePath = $ConfigureArchive.Replace("'", "''")
        $Command = "Expand-Archive -LiteralPath '$ArchivePath' -DestinationPath '$Destination' -Force -ErrorAction Stop"
        $Encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))
        Invoke-Checked (Get-Process -Id $PID).Path @('-NoLogo','-NoProfile','-NonInteractive','-EncodedCommand',$Encoded) 600
    }
    Invoke-BuildStep 'Prepare source directories' {
        Move-Item -LiteralPath (Join-Path $Work "ImageMagick-$ImVersion") -Destination (Join-Path $Work 'ImageMagick')
        Move-Item -LiteralPath (Join-Path $Work "libjpeg-turbo-$JpegVersion") -Destination (Join-Path $Work 'jpeg-source')
    }

    $SimdArgs = @('-DWITH_SIMD=FALSE')
    if ($EnableJpegSimd) {
        $NasmArchive = Join-Path $Work "nasm-$NasmVersion-win64.zip"
        Get-PinnedDownload "https://www.nasm.us/pub/nasm/releasebuilds/$NasmVersion/win64/nasm-$NasmVersion-win64.zip" $NasmArchive $NasmSha
        $Nasm = Join-Path $Work "nasm-$NasmVersion\nasm.exe"
        Invoke-BuildStep 'Extract and check NASM' {
            Invoke-Checked $SevenZip @('x','-tzip','-y','-bd',"-o$Work",$NasmArchive) 300
            $Banner = (Invoke-LoggedProcess $Nasm @('-v') 30 -Capture).Stdout.Trim()
            if (!$Banner.StartsWith("NASM version $NasmVersion ")) { throw "Unexpected NASM: $Banner" }
            $Manifest.Nasm = @{Version=$Banner; SHA256=$NasmSha; Path=$Nasm}
        }
        $SimdArgs = @('-DWITH_SIMD=TRUE','-DREQUIRE_SIMD=TRUE',"-DCMAKE_ASM_NASM_COMPILER=$($Nasm.Replace('\','/'))")
    }
    $JpegInstall = Join-Path $Work 'jpeg-install'
    $JpegBuild = Join-Path $Work 'jpeg-build'
    Invoke-BuildStep 'Configure libjpeg-turbo' {
        $CmakeArgs = @('-S',(Join-Path $Work 'jpeg-source'),'-B',$JpegBuild,
            '-G','Visual Studio 17 2022','-A','x64',"-DCMAKE_INSTALL_PREFIX=$JpegInstall",
            '-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded','-DCMAKE_POLICY_DEFAULT_CMP0091=NEW',
            '-DENABLE_SHARED=FALSE','-DENABLE_STATIC=TRUE','-DWITH_TURBOJPEG=FALSE') + $SimdArgs
        $Manifest.Jpeg.CMakeArguments = $CmakeArgs
        Invoke-Checked 'cmake' $CmakeArgs 600
    }
    Invoke-BuildStep 'Compile libjpeg-turbo' {
        Invoke-Checked 'cmake' @('--build',$JpegBuild,'--config','Release','--parallel') 1800
    }
    Invoke-BuildStep 'Install libjpeg-turbo' {
        Invoke-Checked 'cmake' @('--install',$JpegBuild,'--config','Release') 600
    }
    $JpegLibs = @(Get-ChildItem (Join-Path $JpegInstall 'lib') -Filter '*jpeg*.lib' -File)
    if ($JpegLibs.Count -ne 1) { throw 'Expected exactly one installed static JPEG library.' }
    if (-not (Test-Path (Join-Path $JpegInstall 'include\jpeglib.h'))) { throw 'JPEG headers missing.' }

    Invoke-BuildStep 'Verify static JPEG SIMD' {
        $Header = [IO.File]::ReadAllText((Join-Path $JpegInstall 'include\jconfig.h'))
        $Members = (Invoke-LoggedProcess $DumpBin @('/linkermember:1',$JpegLibs[0].FullName) 120 -Quiet -Capture).Stdout
        Test-JpegSimd $Header $Members $EnableJpegSimd.IsPresent
        $Manifest.Jpeg.VerifiedSimd = $EnableJpegSimd.IsPresent
        $Manifest.Jpeg.StaticLibrarySHA256 = (Get-FileHash -LiteralPath $JpegLibs[0].FullName).Hash
    }

    Invoke-BuildStep 'Generate Visual Studio projects' {
        # The upstream generator expects the historical LICENSE name and some
        # directories absent from release tarballs. Its optional fuzz project is unused.
        Copy-Item (Join-Path $Work 'ImageMagick\LICENSE.md') (Join-Path $Work 'ImageMagick\LICENSE')
        # The release tarball stores the tagged repository's ImageMagick.ico
        # as www/image/wand.ico. Restore the path used by utilities/ImageMagick.rc.
        $WandIcon = Join-Path $Work 'ImageMagick\www\image\wand.ico'
        $AppIcon = Join-Path $Work 'ImageMagick\ImageMagick.ico'
        Copy-Item -LiteralPath $WandIcon -Destination $AppIcon
        if ((Get-FileHash -LiteralPath $AppIcon -Algorithm SHA256).Hash -ne 'd28bd1f9c03f4a52f4c8968132cd319d7351bc95e6399965852d998378dd4419') {
            throw "Unexpected ImageMagick $ImVersion Windows icon: $AppIcon"
        }
        foreach ($Directory in @('Artifacts\config','Artifacts\license','ImageMagick\MagickWand\tests')) {
            New-Item -ItemType Directory -Force -Path (Join-Path $Work $Directory) | Out-Null
        }
        Write-Utf8 (Join-Path $Work 'Configure\Configs\oss-fuzz\Config.txt') ("[FUZZ]" + [Environment]::NewLine + [Environment]::NewLine + "[OPTIONAL]" + [Environment]::NewLine)
        $ConfigureArgs = @('-noWizard','-x64','-static',
            '-linkRuntime','-Q16','-noHdri','-noOpenMP','-noDpc','-VS2022','-onlyMagick')
        if ($EnableOpenMP) { $ConfigureArgs = @($ConfigureArgs -ne '-noOpenMP') }
        $Manifest.Configure.Arguments = $ConfigureArgs
        Invoke-LoggedProcess -Executable $ConfigureExe -Arguments $ConfigureArgs -TimeoutSeconds 600 -WorkingDirectory (Split-Path $ConfigureExe)
    }
    Invoke-BuildStep 'Configure ImageMagick projects' {
        # The generator has no noOpenCL switch. Disable its generated OpenCL define.
        # JPEG is built by its pinned upstream CMake project and linked statically.
        $Header = Join-Path $Work 'ImageMagick\MagickCore\magick-baseconfig.h'
        $HeaderText = [IO.File]::ReadAllText($Header)
        if ($HeaderText -notmatch '#define MAGICKCORE_HAVE_CL_CL_H') { throw 'Unexpected generated OpenCL configuration.' }
        $HeaderText = $HeaderText.Replace('#define MAGICKCORE_HAVE_CL_CL_H', '#undef MAGICKCORE_HAVE_CL_CL_H')
        $HeaderText += [Environment]::NewLine + '#define MAGICKCORE_JPEG_DELEGATE 1' + [Environment]::NewLine
        Write-Utf8 $Header $HeaderText

        # GetMagickDelegates assumes Windows alone implies gslib and ps.
        # Keep the actual GS/DPS checks without changing Windows support.
        $VersionSource = Join-Path $Work 'ImageMagick\MagickCore\version.c'
        $VersionText = [IO.File]::ReadAllText($VersionSource)
        $WindowsFallback = ' \|\| (?:\\\r?\n +)?defined\(MAGICKCORE_WINDOWS_SUPPORT\)(?=\r?\n +" (?:gslib|ps)")'
        if ([regex]::Matches($VersionText, $WindowsFallback).Count -ne 2) {
            throw 'Unexpected Windows delegate reporting in version.c'
        }
        Write-Utf8 $VersionSource ($VersionText -replace $WindowsFallback, '')

        # Restrict the static coder registry to the formats used by the plugin
        # and the smoke tests. Keep upstream license text in the generated copy.
        $CoderList = Join-Path $Work 'ImageMagick\coders\coders-list.h'
        $CoderText = [IO.File]::ReadAllText($CoderList)
        $IncludeOffset = $CoderText.IndexOf('#include "coders/coders-private.h"')
        if ($IncludeOffset -lt 0) { throw 'Unexpected upstream static coder registry.' }
        $CoderNames = @('JPEG','XC','GRADIENT','NULL','MIFF','RGB')
        foreach ($CoderName in $CoderNames) {
            if (-not $CoderText.Contains("AddMagickCoder($CoderName)")) { throw "Missing upstream coder: $CoderName" }
        }
        $CoderText = $CoderText.Substring(0,$IncludeOffset) + '#include "coders/coders-private.h"' + [Environment]::NewLine
        foreach ($CoderName in $CoderNames) { $CoderText += "AddMagickCoder($CoderName)" + [Environment]::NewLine }
        Write-Utf8 $CoderList $CoderText

        $Projects = Get-ChildItem (Join-Path $Work 'ProjectFiles') -Recurse -Filter '*.vcxproj' -File
        if (-not $Projects) { throw 'No generated Visual Studio projects.' }
        foreach ($Project in $Projects) {
            $Text = [IO.File]::ReadAllText($Project.FullName)
            if ($Text -notmatch '>MultiThreaded</RuntimeLibrary>') { throw "Expected static CRT in $($Project.FullName)" }
            if (!$Text.Contains("<OpenMPSupport>$($EnableOpenMP.IsPresent.ToString().ToLowerInvariant())</OpenMPSupport>")) {
                throw "Unexpected OpenMP setting in $($Project.Name)"
            }
            $Text = $Text.Replace('%(AdditionalIncludeDirectories)', '$(SolutionDir)jpeg-install\include;%(AdditionalIncludeDirectories)')
            if ($Project.Name -eq 'CORE_coders.vcxproj') {
                # Without BZLIB, LZMA and ZLIB, three MIFF compression switches
                # contain only default: break. Keep /WX for all other warnings.
                $MiffItem = '<ClCompile Include="$(SolutionDir)ImageMagick\coders\miff.c" />'
                if ($Text.IndexOf($MiffItem) -lt 0 -or $Text.IndexOf($MiffItem) -ne $Text.LastIndexOf($MiffItem)) {
                    throw 'Expected exactly one generated miff.c compile item.'
                }
                $MiffCompile = $MiffItem.Replace(' />', '>') +
                    '<DisableSpecificWarnings Condition="''$(Configuration)''==''Release''">4065;%(DisableSpecificWarnings)</DisableSpecificWarnings>' +
                    '</ClCompile>'
                $Text = $Text.Replace($MiffItem, $MiffCompile)
            }
            if ($Project.Name -eq 'APP_magick.vcxproj') {
                $Text = $Text.Replace('%(AdditionalDependencies)', ('$(SolutionDir)jpeg-install\lib\' + $JpegLibs[0].Name + ';%(AdditionalDependencies)'))
            }
            Write-Utf8 $Project.FullName $Text
        }
    }
    $Solution = Join-Path $Work 'IM7.Static.x64.sln'
    Invoke-BuildStep 'Compile ImageMagick' {
        # Use the solution folder so MSBuild selects the app and follows its
        # ProjectReferences with SolutionDir set, instead of forwarding a custom target.
        Invoke-Checked $MsBuild @($Solution,'/t:Applications\APP_magick','/m','/p:Configuration=Release','/p:Platform=x64','/verbosity:normal','/nodeReuse:false','/nologo') 5400
    }
    $BuiltBin = Join-Path $Work 'Artifacts\bin'
    $BuiltExe = Join-Path $BuiltBin 'magick.exe'
    $StageBin = Join-Path $OutputDirectory 'bin'
    Invoke-BuildStep 'Stage distribution' {
        if (-not (Test-Path -LiteralPath $BuiltExe)) { throw "Built executable missing: $BuiltExe" }
        New-Item -ItemType Directory -Path $StageBin -Force | Out-Null
        Copy-Item -LiteralPath $BuiltExe -Destination $StageBin
        if ($EnableOpenMP) { Install-OpenMPRuntime (Join-Path $StageBin 'vcomp140.dll') }
        Get-ChildItem -LiteralPath $BuiltBin -File | Where-Object {
            $_.Extension -in @('.xml','.icc') -and $_.Name -ne 'type-ghostscript.xml'
        } | Copy-Item -Destination $StageBin
        # Omit external Ghostscript commands and the matching font map.
        $DelegateFile = Join-Path $StageBin 'delegates.xml'
        $DelegateText = [IO.File]::ReadAllText($DelegateFile)
        $DelegateText = $DelegateText -replace '(?m)^[ \t]*<delegate [^>\r\n]*@PSDelegate@[^>\r\n]*/>\r?\n?', ''
        if ($DelegateText.Contains('@PSDelegate@')) { throw 'Unresolved Ghostscript commands.' }
        Write-Utf8 $DelegateFile $DelegateText
        $TypeFile = Join-Path $StageBin 'type.xml'
        $TypeText = [IO.File]::ReadAllText($TypeFile)
        $TypeText = $TypeText.Replace('<include file="type-ghostscript.xml"/>','')
        if ($TypeText.Contains('type-ghostscript.xml')) { throw 'Unresolved Ghostscript font map.' }
        Write-Utf8 $TypeFile ($TypeText.Replace('<!ELEMENT typemap (type)+>', '<!ELEMENT typemap (type)*>'))
        Copy-Item (Join-Path $Work 'ImageMagick\LICENSE.md') (Join-Path $OutputDirectory 'LICENSE-ImageMagick.md')
        Copy-Item (Join-Path $Work 'jpeg-source\LICENSE.md') (Join-Path $OutputDirectory 'LICENSE-libjpeg-turbo.md')
        Copy-Item (Join-Path $Work 'jpeg-source\README.ijg') (Join-Path $OutputDirectory 'README.ijg')
        Write-Utf8 (Join-Path $OutputDirectory 'NOTICE.txt') ("Focus-Points ImageMagick Windows x86-64 experimental distribution." +
            [Environment]::NewLine + "This software is based in part on the work of the Independent JPEG Group." +
            [Environment]::NewLine + "See the accompanying ImageMagick and libjpeg-turbo licenses and README.ijg." + [Environment]::NewLine)
    }
    $ExeSize = (Get-Item (Join-Path $StageBin 'magick.exe')).Length
    $TotalSize = (Get-ChildItem -LiteralPath $OutputDirectory -Recurse -File | Measure-Object Length -Sum).Sum
    $Manifest.ExecutableSHA256 = (Get-FileHash -LiteralPath (Join-Path $StageBin 'magick.exe')).Hash
    $Manifest.ExecutableBytes = $ExeSize
    $Manifest.DistributionBytes = $TotalSize
    Write-BuildProgress "Staged executable bytes: $ExeSize; distribution bytes: $TotalSize"
    # Hide the build tree so discovery cannot accidentally use build resources.
    $Hidden = $Work + '-hidden'
    Move-Item -LiteralPath $Work -Destination $Hidden
    $Work = $Hidden
    $TestBase = Join-Path ([IO.Path]::GetTempPath()) ('FocusPoints test ' + [guid]::NewGuid().ToString('N'))
    $Relocated = Join-Path $TestBase ("relocated O" + [char]39 + "Brien " + [char]0x00E9)
    New-Item -ItemType Directory -Path $TestBase | Out-Null
    $SavedEnvironment = @{}
    foreach ($Variable in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'MAGICK_*' -or $_.Name -eq 'PATH' })) {
        $SavedEnvironment[$Variable.Name] = $Variable.Value
    }
    try {
        try {
            foreach ($Name in @($SavedEnvironment.Keys | Where-Object { $_ -like 'MAGICK_*' })) {
                [Environment]::SetEnvironmentVariable($Name, $null, 'Process')
            }
            [Environment]::SetEnvironmentVariable('PATH', (Join-Path $env:SystemRoot 'System32'), 'Process')
            Invoke-BuildStep 'Functional validation original' {
                Test-Distribution $OutputDirectory (Join-Path $TestBase 'original test data') $DumpBin
            }
            Invoke-BuildStep 'Relocate distribution' {
                Copy-Item -LiteralPath $OutputDirectory -Destination $Relocated -Recurse
            }
            Invoke-BuildStep 'Functional validation relocated' {
                Test-Distribution $Relocated (Join-Path $TestBase 'relocated test data') $DumpBin
            }
        } finally {
            foreach ($Name in $SavedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($Name, $SavedEnvironment[$Name], 'Process') }
        }
        Invoke-BuildStep 'Performance and visual comparison' {
            Compare-Baseline (Join-Path $OutputDirectory 'bin\magick.exe') (Join-Path $TestBase 'benchmark')
        }
    } finally { Remove-Item -LiteralPath $TestBase -Recurse -Force -ErrorAction SilentlyContinue }

    Invoke-BuildStep 'Create distribution archive and size report' {
        $ExeSize = (Get-Item (Join-Path $StageBin 'magick.exe')).Length
        $TotalSize = (Get-ChildItem -LiteralPath $OutputDirectory -Recurse -File | Measure-Object Length -Sum).Sum
        $Archive = Join-Path (Split-Path $OutputDirectory) "ImageMagick-windows-x86_64-$Variant.zip"
        if (Test-Path -LiteralPath $Archive) { throw "Archive already exists: $Archive" }
        Compress-Archive -Path $OutputDirectory -DestinationPath $Archive -CompressionLevel Optimal
        Write-Host "Experimental executable bytes: $ExeSize; distribution bytes: $TotalSize; ZIP bytes: $((Get-Item $Archive).Length)"
        $BaselineRoot = Split-Path $BaselineExecutable
        $BaselineBytes = (Get-ChildItem -LiteralPath $BaselineRoot -Recurse -File | Measure-Object Length -Sum).Sum
        $BaselineZip = Join-Path $DiagnosticsDirectory ('baseline-' + [guid]::NewGuid().ToString('N') + '.zip')
        Compress-Archive -LiteralPath $BaselineRoot -DestinationPath $BaselineZip -CompressionLevel Optimal
        Write-Host "Baseline executable bytes: $((Get-Item -LiteralPath $BaselineExecutable).Length); directory bytes: $BaselineBytes; ZIP bytes: $((Get-Item $BaselineZip).Length)"
        Remove-Item -LiteralPath $BaselineZip -Force
        $Manifest.ArchiveBytes = (Get-Item -LiteralPath $Archive).Length
        $Manifest.ArchiveSHA256 = (Get-FileHash -LiteralPath $Archive).Hash
        Write-Host "Validated archive: $Archive"
    }
    $Manifest.Status = 'Validated'
} catch {
    $Manifest.Status = 'Failed'
    $Manifest.Error = $_.Exception.Message
    throw
} finally {
    try {
        Write-Utf8 $ManifestPath ($Manifest | ConvertTo-Json -Depth 8)
    } finally {
        try {
            if (-not $KeepBuild -and (Test-Path -LiteralPath $Work)) {
                $TempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
                $FullWork = [IO.Path]::GetFullPath($Work)
                if (-not $FullWork.StartsWith($TempRoot, [StringComparison]::OrdinalIgnoreCase) -or
                    (Split-Path $FullWork -Leaf) -notmatch '^focuspoints-im-[0-9a-f]{32}(-hidden)?$') {
                    throw "Refusing to remove unexpected build directory: $FullWork"
                }
                Invoke-BuildStep 'Clean build workspace' { Remove-Item -LiteralPath $FullWork -Recurse -Force }
            }
        } finally { Stop-Transcript | Out-Null }
    }
}
