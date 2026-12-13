param(
  [string]$PythonExe = ""
)

$ErrorActionPreference = "Stop"

$BuildRoot = (Resolve-Path $PSScriptRoot).Path
$PluginRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$LockFile = Join-Path $BuildRoot "requirements.lock"
$BuildCacheRoot = Join-Path $env:LOCALAPPDATA "FocusPoints\FocusMaskProcessor\windows-x86_64"
New-Item -ItemType Directory -Path $BuildCacheRoot -Force | Out-Null

if ([string]::IsNullOrWhiteSpace($PythonExe)) {
  $PythonCommand = Get-Command python -ErrorAction SilentlyContinue
  if (-not $PythonCommand) {
    throw "Python was not found. Install CPython 3.12.10 x64 or pass -PythonExe."
  }
  $PythonExe = $PythonCommand.Source
}

$PythonExe = (Get-Command $PythonExe -ErrorAction Stop).Source
$PythonDetails = & $PythonExe -c "import platform,sys; print('{}.{}.{}|{}'.format(*sys.version_info[:3], platform.machine()))"
if ($LASTEXITCODE -ne 0 -or $PythonDetails.Trim() -ne "3.12.10|AMD64") {
  throw "Build requires CPython 3.12.10 x64 (AMD64); found '$($PythonDetails.Trim())'."
}

$VenvPath = Join-Path $BuildCacheRoot ".venv"
$VenvPython = Join-Path $VenvPath "Scripts\python.exe"
if (-not (Test-Path -LiteralPath $VenvPython)) {
  & $PythonExe -m venv $VenvPath
  if ($LASTEXITCODE -ne 0) { throw "Unable to create the build virtual environment." }
}

$VenvDetails = & $VenvPython -c "import platform,sys; print('{}.{}.{}|{}'.format(*sys.version_info[:3], platform.machine()))"
if ($LASTEXITCODE -ne 0 -or $VenvDetails.Trim() -ne "3.12.10|AMD64") {
  throw "The existing build virtual environment does not use CPython 3.12.10 x64. Remove '$VenvPath' and rebuild it."
}

$PipVersion = & $VenvPython -m pip --version
if ($LASTEXITCODE -ne 0) { throw "Unable to check the build environment's pip version." }
if ($PipVersion -notmatch "pip 26\.0\.1\b") {
  & $VenvPython -m pip install --disable-pip-version-check --upgrade "pip==26.0.1"
  if ($LASTEXITCODE -ne 0) { throw "Unable to install the pinned pip version." }
}
& $VenvPython -m pip install --disable-pip-version-check --no-deps --requirement $LockFile
if ($LASTEXITCODE -ne 0) { throw "Unable to install the pinned build dependencies." }

$StageRoot = Join-Path $BuildCacheRoot "stage"
$DistRoot = Join-Path $StageRoot "dist"
$WorkRoot = Join-Path $StageRoot "work"
$StagedApp = Join-Path $DistRoot "FocusMaskProcessor"
$OutputRoot = Join-Path $PluginRoot "bin\FocusMaskProcessor\windows-x86_64"

foreach ($GeneratedPath in @($StagedApp, $WorkRoot)) {
  $FullGeneratedPath = [System.IO.Path]::GetFullPath($GeneratedPath)
  $FullStageRoot = [System.IO.Path]::GetFullPath($StageRoot).TrimEnd('\') + '\'
  if (-not $FullGeneratedPath.StartsWith(
      $FullStageRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Refusing to clean a path outside the build staging directory: $FullGeneratedPath"
  }
  if (Test-Path -LiteralPath $FullGeneratedPath) {
    Remove-Item -LiteralPath $FullGeneratedPath -Recurse -Force
  }
}

$ExpectedOutputParent = [System.IO.Path]::GetFullPath(
  (Join-Path $PluginRoot "bin\FocusMaskProcessor")
).TrimEnd('\') + '\'
$FullOutputRoot = [System.IO.Path]::GetFullPath($OutputRoot)
if (-not $FullOutputRoot.StartsWith(
    $ExpectedOutputParent, [System.StringComparison]::OrdinalIgnoreCase)) {
  throw "Refusing to write outside the processor distribution directory: $FullOutputRoot"
}

$TestAssets = @(
  @{ Source = "assets\imgs\corner\red\normal_fat_0.png"; Target = "assets\imgs\corner\red" },
  @{ Source = "assets\imgs\corner\blue\normal_90.png"; Target = "assets\imgs\corner\blue" },
  @{ Source = "assets\imgs\center\green\normal.png"; Target = "assets\imgs\center\green" },
  @{ Source = "assets\imgs\corner\yellow\normal_270.png"; Target = "assets\imgs\corner\yellow" },
  @{ Source = "assets\imgs\corner\grey\normal_0.png"; Target = "assets\imgs\corner\grey" }
)

$PyInstallerArgs = @(
  "-m", "PyInstaller",
  "--clean", "--noconfirm", "--onedir", "--console",
  "--name", "FocusMaskProcessor",
  "--distpath", $DistRoot,
  "--workpath", $WorkRoot,
  "--specpath", $StageRoot
)
foreach ($Asset in $TestAssets) {
  $AssetPath = Join-Path $PluginRoot $Asset.Source
  if (-not (Test-Path -LiteralPath $AssetPath)) {
    throw "Required test marker asset was not found: $AssetPath"
  }
  $PyInstallerArgs += @("--add-data", ($AssetPath + ";" + $Asset.Target))
}
$PyInstallerArgs += (Join-Path $PluginRoot "FocusMaskResize.py")

Push-Location $PluginRoot
try {
  & $VenvPython @PyInstallerArgs
  if ($LASTEXITCODE -ne 0) { throw "PyInstaller failed with exit code $LASTEXITCODE." }
} finally {
  Pop-Location
}

if (-not (Test-Path -LiteralPath (Join-Path $StagedApp "FocusMaskProcessor.exe"))) {
  throw "PyInstaller did not create the expected FocusMaskProcessor.exe."
}

if (Test-Path -LiteralPath $FullOutputRoot) {
  Remove-Item -LiteralPath $FullOutputRoot -Recurse -Force
}
New-Item -ItemType Directory -Path $FullOutputRoot -Force | Out-Null
Copy-Item -Path (Join-Path $StagedApp "*") -Destination $FullOutputRoot -Recurse -Force

Write-Host "Windows processor build created at: $FullOutputRoot"
