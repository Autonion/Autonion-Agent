param(
    [string]$FlutterPath = 'flutter',
    [string]$IsccPath = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
    [switch]$ValidateOnly,
    [switch]$Offline
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$pubspec = Get-Content -LiteralPath (Join-Path $projectRoot 'pubspec.yaml') -Raw
$appConfig = Get-Content -LiteralPath (Join-Path $projectRoot 'lib/core/config/app_config.dart') -Raw
$setup = Get-Content -LiteralPath (Join-Path $projectRoot 'setup.iss') -Raw

$packageMatch = [regex]::Match($pubspec, '(?m)^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$')
$appMatch = [regex]::Match($appConfig, "appVersion\s*=\s*'(\d+\.\d+\.\d+)'")
# Inno Setup derives its version from the release EXE. Verify the actual
# installer metadata after compilation, including the fourth (build) number.
$usesBinaryVersion = $setup -match '(?m)^AppVersion=\{#AgentVersion\}\s*$' -and
    $setup -match '(?m)^VersionInfoVersion=\{#AgentFileVersion\}\s*$'
if (!$packageMatch.Success -or !$appMatch.Success -or !$usesBinaryVersion) {
    throw 'Expected a stable pubspec version, AppConfig.appVersion and binary-derived installer versions.'
}
$version = $packageMatch.Groups[1].Value
$buildNumber = $packageMatch.Groups[2].Value
if ($appMatch.Groups[1].Value -ne $version) {
    throw 'Version mismatch: pubspec.yaml and AppConfig.appVersion must match before publishing.'
}
& (Join-Path $PSScriptRoot 'verify_release_workers.ps1')
Write-Host "Validated release version $version+$buildNumber. Publish as GitHub tag v$version."
if ($ValidateOnly) { return }
if (!(Test-Path -LiteralPath $IsccPath)) { throw "Inno Setup compiler not found: $IsccPath" }

Push-Location -LiteralPath $projectRoot
try {
    $pubArgs = @('pub','get','--enforce-lockfile')
    if ($Offline) { $pubArgs += '--offline' }
    & $FlutterPath @pubArgs
    if ($LASTEXITCODE -ne 0) { throw 'Flutter dependency resolution failed.' }
    & $FlutterPath test --no-pub test/update_service_test.dart test/update_widgets_test.dart
    if ($LASTEXITCODE -ne 0) { throw 'Update checks failed; installer was not rebuilt.' }
    & $FlutterPath build windows --release --no-pub
    if ($LASTEXITCODE -ne 0) { throw 'Windows release build failed; installer was not rebuilt.' }

    $appExe = Join-Path $projectRoot 'build/windows/x64/runner/Release/autonion_cross_device.exe'
    $binaryVersion = (Get-Item -LiteralPath $appExe).VersionInfo.ProductVersion.Trim()
    if ($binaryVersion -ne "$version+$buildNumber") {
        throw "Built application version $binaryVersion does not match $version+$buildNumber."
    }

    $bundle = Split-Path -Parent $appExe
    foreach ($file in 'autonion_unlock_helper.exe','data/app.so','flutter_windows.dll') {
        if (!(Test-Path -LiteralPath (Join-Path $bundle $file) -PathType Leaf)) {
            throw "Incomplete Windows release, missing $file."
        }
    }
    & (Join-Path $PSScriptRoot 'verify_release_workers.ps1') -BundlePath $bundle
    & $IsccPath /Qp (Join-Path $projectRoot 'setup.iss')
    if ($LASTEXITCODE -ne 0) { throw 'Installer compilation failed.' }
    $installer = Join-Path $projectRoot 'Output/Autonion Agent.exe'
    $info = (Get-Item -LiteralPath $installer).VersionInfo
    $fileVersion = $info.FileMajorPart,$info.FileMinorPart,$info.FileBuildPart,$info.FilePrivatePart -join '.'
    if ($info.ProductVersion.Trim() -ne $version -or $fileVersion -ne "$version.$buildNumber") {
        throw "Installer version $($info.ProductVersion) ($fileVersion) does not match $version+$buildNumber."
    }
    $hash = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash.ToLowerInvariant()
    Set-Content -LiteralPath "$installer.sha256" -Value "$hash  Autonion Agent.exe" -Encoding ascii
    Write-Host "Ready to upload: $installer (v$version)"
    Write-Host "SHA256: $hash"
} finally {
    Pop-Location
}
