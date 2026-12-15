[CmdletBinding()]
param(
    [string]$OutputDirectory = (Join-Path $env:LOCALAPPDATA 'FocusPoints\ImageMagickExperiment\dist\windows-x86_64'),
    [string]$DiagnosticsDirectory = (Join-Path $env:LOCALAPPDATA 'FocusPoints\ImageMagickExperiment\logs'),
    [string]$BaselineExecutable = '',
    [ValidateRange(1, 20)][int]$BenchmarkRuns = 5,
    [switch]$KeepBuild
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$ImVersion = '7.1.2-37'
$ImSha = 'cca061f7a353652c837f5d47c7aef95b33b41aa3583073a04e24620bba9cfe7f'
$JpegVersion = '3.1.3'
$JpegSha = '075920b826834ac4ddf97661cc73491047855859affd671d52079c6867c1c6c0'
$ConfigureVersion = '2026.12.06.1514'
$ConfigureSha = '3b2d0847abfb05b63aa584bade095e7d0983c595cadb602c9bd26dbac0d970d3'
$TemplatesSha = '18f9ec6cbf5f55785096efe96274b2a1348f7c3f0c85ffaded8fede37d51d6ea'
$PluginRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if (-not $BaselineExecutable) { $BaselineExecutable = Join-Path $PluginRoot 'bin\ImageMagick\magick.exe' }

function Invoke-Checked {
    param([string]$Executable, [string[]]$Arguments)
    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Executable exited with code $LASTEXITCODE." }
}

function Get-PinnedDownload {
    param([string]$Uri, [string]$Path, [string]$Sha256)
    Write-Host "Downloading $Uri"
    Invoke-WebRequest -Uri $Uri -OutFile $Path -UseBasicParsing
    $Actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
    if ($Actual -ne $Sha256) { throw "SHA-256 mismatch for $Path. Expected $Sha256, got $Actual." }
    Write-Host "Verified SHA-256 $Actual"
}

function Find-VisualStudioTool {
    param([string]$RelativePath)
    $ProgramFilesX86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    $VsWhere = Join-Path $ProgramFilesX86 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $VsWhere)) { throw 'Visual Studio Installer / vswhere was not found.' }
    $VsRoot = & $VsWhere -latest -products '*' -version '[17.0,18.0)' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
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
    $Result = & $Executable @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "$Executable $Arguments failed: $Result" }
    return ($Result -join [Environment]::NewLine)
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
        $Crop = '1x1+' + $Sample.X + '+' + $Sample.Y
        $Pixel = Invoke-MagickCapture $Executable @($Image,'-crop',$Crop,'+repage','-depth','8','txt:-')
        if ($Pixel -notmatch '#([0-9a-fA-F]{6})') { throw "Cannot read marker pixel: $Pixel" }
        $Hex = $Matches[1]
        for ($Channel = 0; $Channel -lt 3; $Channel++) {
            $Value = [Convert]::ToInt32($Hex.Substring($Channel * 2, 2), 16)
            if ([math]::Abs($Value - $Sample.RGB[$Channel]) -gt 65) {
                throw "Unexpected marker color at $Crop : $Hex"
            }
        }
        Write-Host "Marker color at $Crop : $Hex"
    }
}

function Test-Distribution {
    param([string]$Root, [string]$TestRoot, [string]$DumpBin)
    $Exe = Join-Path $Root 'bin\magick.exe'
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { throw "Missing $Exe" }
    $Version = Invoke-MagickCapture $Exe @('-version')
    Write-Host $Version
    if ($Version -notmatch 'ImageMagick 7\.1\.2-37\b' -or $Version -notmatch '\bQ16\b' -or
        $Version -match 'HDRI|OpenMP|OpenCL') { throw 'Unexpected ImageMagick build configuration.' }
    $Formats = Invoke-MagickCapture $Exe @('-list', 'format')
    Write-Utf8 (Join-Path $DiagnosticsDirectory 'formats.txt') $Formats
    if ($Formats -notmatch '(?im)^\s*JPEG\*?\s+(?:JPEG\*?\s+)?rw[-+]?\s') {
        throw 'JPEG read/write capability was not reported.'
    }
    Write-Utf8 (Join-Path $DiagnosticsDirectory 'delegates.txt') (Invoke-MagickCapture $Exe @('-list', 'delegate'))
    $Config = Invoke-MagickCapture $Exe @('-list', 'configure')
    Write-Utf8 (Join-Path $DiagnosticsDirectory 'configure-runtime.txt') $Config
    if ($Config.IndexOf((Join-Path $Root 'bin'), [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        throw "Runtime configuration discovery did not report the staged bin directory: $Root"
    }
    $Headers = (& $DumpBin /headers $Exe 2>&1) -join [Environment]::NewLine
    if ($LASTEXITCODE -ne 0 -or $Headers -notmatch '8664 machine \(x64\)') { throw 'Executable is not x86-64 PE.' }
    $Imports = (& $DumpBin /dependents $Exe 2>&1) -join [Environment]::NewLine
    if ($LASTEXITCODE -ne 0) { throw 'dumpbin dependency inspection failed.' }
    Write-Host $Imports
    $Allowed = @('KERNEL32','USER32','ADVAPI32','GDI32','SHELL32','OLE32','OLEAUT32',
        'COMDLG32','COMCTL32','WS2_32','MSIMG32','BCRYPT','DNSAPI','IPHLPAPI',
        'GDIPLUS','URLMON','SHLWAPI','RPCRT4','WINMM','IMM32','VERSION','DWMAPI',
        'UXTHEME','MSVCRT','UCRTBASE','NORMALIZ','CRYPT32','PSAPI','SETUPAPI',
        'WINDOWSCODECS','WINHTTP','NETAPI32','WTSAPI32','COMBASE')
    $Names = [regex]::Matches($Imports, '(?im)^\s+([a-z0-9_.-]+)\.dll\s*$')
    if ($Names.Count -eq 0) { throw 'No PE imports were identified.' }
    foreach ($Match in $Names) {
        $Name = $Match.Groups[1].Value.ToUpperInvariant()
        if ($Name -notin $Allowed -and $Name -notmatch '^(API|EXT)-MS-WIN-') {
            throw "Unexpected non-system runtime dependency: $Name"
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
    $Metric = (& $Exe compare -metric RMSE $OldOutput $NewOutput 'null:' 2>&1) -join [Environment]::NewLine
    if ($LASTEXITCODE -gt 1) { throw "Image comparison failed: $Metric" }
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
$Work = Join-Path ([IO.Path]::GetTempPath()) ('focuspoints-im-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Work | Out-Null
Start-Transcript -Path (Join-Path $DiagnosticsDirectory 'build.log') -Force | Out-Null
try {
    $MsBuild = Find-VisualStudioTool 'MSBuild\Current\Bin\amd64\MSBuild.exe'
    $ToolsetRoot = Find-VisualStudioTool 'VC\Tools\MSVC'
    $Toolset = Get-ChildItem -LiteralPath $ToolsetRoot -Directory | Sort-Object Name -Descending | Select-Object -First 1
    $DumpBin = Join-Path $Toolset.FullName 'bin\Hostx64\x64\dumpbin.exe'
    if (-not (Test-Path -LiteralPath $DumpBin)) { throw "dumpbin not found: $DumpBin" }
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
    Invoke-Checked 'tar.exe' @('-xf',$ImArchive,'-C',$Work)
    Invoke-Checked 'tar.exe' @('-xf',$JpegArchive,'-C',$Work)
    Move-Item -LiteralPath (Join-Path $Work "ImageMagick-$ImVersion") -Destination (Join-Path $Work 'ImageMagick')
    Move-Item -LiteralPath (Join-Path $Work "libjpeg-turbo-$JpegVersion") -Destination (Join-Path $Work 'jpeg-source')
    Expand-Archive -LiteralPath $ConfigureArchive -DestinationPath (Split-Path $ConfigureExe) -Force

    $JpegInstall = Join-Path $Work 'jpeg-install'
    $JpegBuild = Join-Path $Work 'jpeg-build'
    Invoke-Checked 'cmake' @('-S',(Join-Path $Work 'jpeg-source'),'-B',$JpegBuild,
        '-G','Visual Studio 17 2022','-A','x64',"-DCMAKE_INSTALL_PREFIX=$JpegInstall",
        '-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded','-DCMAKE_POLICY_DEFAULT_CMP0091=NEW',
        '-DENABLE_SHARED=FALSE','-DENABLE_STATIC=TRUE','-DWITH_SIMD=FALSE','-DWITH_TURBOJPEG=FALSE')
    Invoke-Checked 'cmake' @('--build',$JpegBuild,'--config','Release','--parallel')
    Invoke-Checked 'cmake' @('--install',$JpegBuild,'--config','Release')
    $JpegLibs = @(Get-ChildItem (Join-Path $JpegInstall 'lib') -Filter '*jpeg*.lib' -File)
    if ($JpegLibs.Count -ne 1) { throw 'Expected exactly one installed static JPEG library.' }
    if (-not (Test-Path (Join-Path $JpegInstall 'include\jpeglib.h'))) { throw 'JPEG headers missing.' }

    # The upstream generator expects the historical LICENSE name and some
    # directories absent from release tarballs. Its optional fuzz project is unused.
    Copy-Item (Join-Path $Work 'ImageMagick\LICENSE.md') (Join-Path $Work 'ImageMagick\LICENSE')
    foreach ($Directory in @('Artifacts\config','Artifacts\license','ImageMagick\MagickWand\tests')) {
        New-Item -ItemType Directory -Force -Path (Join-Path $Work $Directory) | Out-Null
    }
    Write-Utf8 (Join-Path $Work 'Configure\Configs\oss-fuzz\Config.txt') ("[FUZZ]" + [Environment]::NewLine + [Environment]::NewLine + "[OPTIONAL]" + [Environment]::NewLine)
    Push-Location (Split-Path $ConfigureExe)
    try {
        $Process = Start-Process -FilePath $ConfigureExe -ArgumentList @('-noWizard','-x64','-static',
            '-linkRuntime','-Q16','-noHdri','-noOpenMP','-noDpc','-VS2022','-onlyMagick') -Wait -PassThru -NoNewWindow
        if ($Process.ExitCode -ne 0) { throw "VisualMagick configuration failed: $($Process.ExitCode)" }
    } finally { Pop-Location }

    # The generator has no noOpenCL switch. Disable its generated OpenCL define.
    # JPEG is built by its pinned upstream CMake project and linked statically.
    $Header = Join-Path $Work 'ImageMagick\MagickCore\magick-baseconfig.h'
    $HeaderText = [IO.File]::ReadAllText($Header)
    if ($HeaderText -notmatch '#define MAGICKCORE_HAVE_CL_CL_H') { throw 'Unexpected generated OpenCL configuration.' }
    $HeaderText = $HeaderText.Replace('#define MAGICKCORE_HAVE_CL_CL_H', '#undef MAGICKCORE_HAVE_CL_CL_H')
    $HeaderText += [Environment]::NewLine + '#define MAGICKCORE_JPEG_DELEGATE 1' + [Environment]::NewLine
    Write-Utf8 $Header $HeaderText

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
        $Text = $Text.Replace('%(AdditionalIncludeDirectories)', '$(SolutionDir)jpeg-install\include;%(AdditionalIncludeDirectories)')
        if ($Project.Name -eq 'APP_magick.vcxproj') {
            $Text = $Text.Replace('%(AdditionalDependencies)', ('$(SolutionDir)jpeg-install\lib\' + $JpegLibs[0].Name + ';%(AdditionalDependencies)'))
        }
        Write-Utf8 $Project.FullName $Text
    }
    $Solution = Join-Path $Work 'IM7.Static.x64.sln'
    Invoke-Checked $MsBuild @($Solution,'/t:APP_magick','/m','/p:Configuration=Release','/p:Platform=x64','/verbosity:minimal','/nologo')
    $BuiltBin = Join-Path $Work 'Artifacts\bin'
    $BuiltExe = Join-Path $BuiltBin 'magick.exe'
    if (-not (Test-Path -LiteralPath $BuiltExe)) { throw "Built executable missing: $BuiltExe" }

    $StageBin = Join-Path $OutputDirectory 'bin'
    New-Item -ItemType Directory -Path $StageBin -Force | Out-Null
    Copy-Item -LiteralPath $BuiltExe -Destination $StageBin
    Get-ChildItem -LiteralPath $BuiltBin -File | Where-Object { $_.Extension -in @('.xml','.icc') } |
        Copy-Item -Destination $StageBin
    Copy-Item (Join-Path $Work 'ImageMagick\LICENSE.md') (Join-Path $OutputDirectory 'LICENSE-ImageMagick.md')
    Copy-Item (Join-Path $Work 'jpeg-source\LICENSE.md') (Join-Path $OutputDirectory 'LICENSE-libjpeg-turbo.md')
    Copy-Item (Join-Path $Work 'jpeg-source\README.ijg') (Join-Path $OutputDirectory 'README.ijg')
    Write-Utf8 (Join-Path $OutputDirectory 'NOTICE.txt') ("Focus-Points ImageMagick Windows x86-64 experimental distribution." +
        [Environment]::NewLine + "This software is based in part on the work of the Independent JPEG Group." +
        [Environment]::NewLine + "See the accompanying ImageMagick and libjpeg-turbo licenses and README.ijg." + [Environment]::NewLine)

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
        foreach ($Name in @($SavedEnvironment.Keys | Where-Object { $_ -like 'MAGICK_*' })) {
            [Environment]::SetEnvironmentVariable($Name, $null, 'Process')
        }
        [Environment]::SetEnvironmentVariable('PATH', (Join-Path $env:SystemRoot 'System32'), 'Process')
        Test-Distribution $OutputDirectory (Join-Path $TestBase 'original test data') $DumpBin
        Copy-Item -LiteralPath $OutputDirectory -Destination $Relocated -Recurse
        Test-Distribution $Relocated (Join-Path $TestBase 'relocated test data') $DumpBin
    } catch {
        Remove-Item -LiteralPath $TestBase -Recurse -Force -ErrorAction SilentlyContinue
        throw
    } finally {
        foreach ($Name in $SavedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($Name, $SavedEnvironment[$Name], 'Process') }
    }
    try {
        Compare-Baseline (Join-Path $OutputDirectory 'bin\magick.exe') (Join-Path $TestBase 'benchmark')
    } finally {
        Remove-Item -LiteralPath $TestBase -Recurse -Force -ErrorAction SilentlyContinue
    }
    $ExeSize = (Get-Item (Join-Path $StageBin 'magick.exe')).Length
    $TotalSize = (Get-ChildItem -LiteralPath $OutputDirectory -Recurse -File | Measure-Object Length -Sum).Sum
    $Archive = Join-Path (Split-Path $OutputDirectory) 'ImageMagick-windows-x86_64-experimental.zip'
    if (Test-Path -LiteralPath $Archive) { throw "Archive already exists: $Archive" }
    Compress-Archive -Path $OutputDirectory -DestinationPath $Archive -CompressionLevel Optimal
    Write-Host "Experimental executable bytes: $ExeSize; distribution bytes: $TotalSize; ZIP bytes: $((Get-Item $Archive).Length)"
    $BaselineRoot = Split-Path $BaselineExecutable
    $BaselineBytes = (Get-ChildItem -LiteralPath $BaselineRoot -Recurse -File | Measure-Object Length -Sum).Sum
    $BaselineZip = Join-Path $DiagnosticsDirectory ('baseline-' + [guid]::NewGuid().ToString('N') + '.zip')
    Compress-Archive -LiteralPath $BaselineRoot -DestinationPath $BaselineZip -CompressionLevel Optimal
    Write-Host "Baseline executable bytes: $((Get-Item -LiteralPath $BaselineExecutable).Length); directory bytes: $BaselineBytes; ZIP bytes: $((Get-Item $BaselineZip).Length)"
    Remove-Item -LiteralPath $BaselineZip -Force
    Write-Host "Validated archive: $Archive"
} finally {
    Stop-Transcript | Out-Null
    if (-not $KeepBuild -and (Test-Path -LiteralPath $Work)) { Remove-Item -LiteralPath $Work -Recurse -Force }
}
