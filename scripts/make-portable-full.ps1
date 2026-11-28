# Build the Windows Full archive and optionally its NSIS installer.
param([switch]$NoBuild, [string]$UvPath = "", [switch]$Installer)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "windows\portable-common.ps1")
$root = Split-Path -Parent $PSScriptRoot
$appDir = Join-Path $root "app"
$tauriDir = Join-Path $appDir "src-tauri"
$sidecarDir = Join-Path $tauriDir "resources\sidecar"
$releaseDir = Join-Path $tauriDir "target\release"
$distDir = Join-Path $root "dist"
$fullLock = Join-Path $sidecarDir "requirements-full.lock"

if (-not $NoBuild) {
    Push-Location $appDir
    try { npm.cmd run tauri build -- --no-bundle; if ($LASTEXITCODE -ne 0) { throw "Application build failed." } } finally { Pop-Location }
}

$exe = Join-Path $releaseDir "app.exe"
if (-not (Test-Path -LiteralPath $exe)) { throw "Release executable not found at $exe" }
if (-not $UvPath) { $uvCommand = Get-Command uv -ErrorAction SilentlyContinue; if ($uvCommand) { $UvPath = $uvCommand.Source } }
if (-not $UvPath -or -not (Test-Path -LiteralPath $UvPath)) { throw "uv was not found. Install uv or pass -UvPath C:\\path\\to\\uv.exe" }

$managedPython = (& $UvPath python find --managed-python 3.12).Trim()
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $managedPython)) {
    & $UvPath python install 3.12
    if ($LASTEXITCODE -ne 0) { throw "Python 3.12 installation for the Full runtime failed." }
    $managedPython = (& $UvPath python find --managed-python 3.12).Trim()
}
if (-not (Test-Path -LiteralPath $managedPython)) { throw "A managed Python 3.12 runtime could not be located after installation." }
$pythonRoot = Split-Path -Parent $managedPython
$metadata = Get-MDFluxBuildMetadata -RepositoryRoot $root -TauriDirectory $tauriDir -FullLock $fullLock

New-Item -ItemType Directory -Force -Path $distDir | Out-Null
$stage = Assert-SafeStagePath -DistDirectory $distDir -StageDirectory (Join-Path $distDir "_portable_full_stage")
$zip = Join-Path $distDir "MDFlux_$($metadata.Version)_windows_x64_full.zip"
$setup = Join-Path $distDir "MDFlux_$($metadata.Version)_windows_x64_full-setup.exe"
Remove-SafeStageDirectory -DistDirectory $distDir -StageDirectory $stage
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
try {
    Copy-WindowsPortablePayload -RepositoryRoot $root -Executable $exe -SidecarDirectory $sidecarDir -Stage $stage
    $runtime = Join-Path $stage "resources\runtime"
    New-Item -ItemType Directory -Force -Path $runtime | Out-Null
    Copy-Item -Path (Join-Path $pythonRoot '*.dll') -Destination $runtime
    Copy-Item -LiteralPath (Join-Path $pythonRoot "python.exe"), (Join-Path $pythonRoot "LICENSE.txt") -Destination $runtime
    $excluded = @("site-packages", "__pycache__", "ensurepip", "idlelib", "tkinter", "turtledemo",
        "turtle.py", "_tkinter.pyd", "tcl86t.dll", "tk86t.dll")
    foreach ($directory in @("DLLs", "Lib")) {
        $destination = Join-Path $runtime $directory
        New-Item -ItemType Directory -Path $destination | Out-Null
        $items = Get-ChildItem -LiteralPath (Join-Path $pythonRoot $directory) |
            Where-Object { $_.Name -notin $excluded }
        Copy-Item -LiteralPath $items.FullName -Destination $destination -Recurse
    }
    $runtimePython = Join-Path $runtime "python.exe"
    if (-not (Test-Path -LiteralPath $runtimePython)) { throw "Bundled Python executable was not created." }
    $oldLinkMode = $env:UV_LINK_MODE
    $env:UV_LINK_MODE = "copy"
    try {
        & $UvPath pip install --python $runtimePython --system --break-system-packages --require-hashes -r $fullLock
        if ($LASTEXITCODE -ne 0) { throw "Bundled dependency installation failed." }
    } finally { $env:UV_LINK_MODE = $oldLinkMode }
    # MDFlux runs workers through python.exe and uses the installed packages as libraries.
    $scripts = Join-Path $runtime "Scripts"
    if (Test-Path -LiteralPath $scripts) { Remove-Item -LiteralPath $scripts -Recurse -Force }
    & $runtimePython -I -B -c "import markitdown, openai, httpx, rapidocr, onnxruntime, pypdfium2, faster_whisper, ctranslate2; print('bundled runtime imports: OK')"
    if ($LASTEXITCODE -ne 0) { throw "Bundled runtime smoke test failed." }
    $pythonVersion = (& $runtimePython -I -B -c "import platform; print(platform.python_version())").Trim()
    if ($pythonVersion -notmatch '^3\.12\.') { throw "Bundled runtime must be Python 3.12; found $pythonVersion" }
    Write-EditionManifest -ResourcesDirectory (Join-Path $stage "resources") -Edition "full" -Metadata $metadata -PythonVersion $pythonVersion
    Write-WindowsPortableSizes -Stage $stage
    Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip -CompressionLevel Optimal
    Test-WindowsPortableArchive -Zip $zip -DistDirectory $distDir -Edition "full"
    if ($Installer) {
        $resourceMap = @{ (Join-Path $stage "resources") = "resources" }
        foreach ($file in @("LICENSE", "NOTICE", "THIRD-PARTY-LICENSES.md")) {
            $resourceMap[(Join-Path $stage $file)] = $file
        }
        $config = @{
            bundle = @{
                active = $true
                resources = $resourceMap
                windows = @{ nsis = @{ compression = "lzma" } }
            }
        } | ConvertTo-Json -Depth 6
        $configPath = Join-Path $stage "nsis.json"
        [IO.File]::WriteAllText($configPath, $config)
        Push-Location $appDir
        try {
            npm.cmd run tauri bundle -- --bundles nsis --config $configPath --ci
            if ($LASTEXITCODE -ne 0) { throw "Windows Full installer build failed." }
        } finally { Pop-Location }
        $bundle = Join-Path $releaseDir "bundle\nsis\MDFlux_$($metadata.Version)_x64-setup.exe"
        Copy-Item -LiteralPath $bundle -Destination $setup -Force
        Write-Host "Full installer: $setup ($((Get-Item -LiteralPath $setup).Length) bytes)"
    }
} finally {
    Remove-SafeStageDirectory -DistDirectory $distDir -StageDirectory $stage
}
$size = [math]::Round((Get-Item -LiteralPath $zip).Length / 1MB, 1)
Write-Host "Full portable build: $zip ($size MB)"
