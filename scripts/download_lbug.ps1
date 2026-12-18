param(
    [string]$EnvFile
)

$ErrorActionPreference = "Stop"

# Guard: this script is Windows-only by design. build.rs calls it only on a
# Windows host building for a Windows target, when download_lbug.sh cannot be
# run or fails.
if ($env:OS -ne "Windows_NT") {
    Write-Error "download_lbug.ps1 is a Windows-only script. Use download_lbug.sh on this platform."
    exit 1
}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ProjectDir = Split-Path -Parent $ScriptDir

# Configuration (env vars with defaults matching the upstream .sh)
$LibKind = if ($env:LBUG_LIB_KIND) { $env:LBUG_LIB_KIND } else { "static" }
$Repository = if ($env:LBUG_GITHUB_REPOSITORY) { $env:LBUG_GITHUB_REPOSITORY } else { "LadybugDB/ladybug" }
$RunId = if ($env:LBUG_PRECOMPILED_RUN_ID) { $env:LBUG_PRECOMPILED_RUN_ID } else { "" }
$VersionOverride = if ($env:LBUG_VERSION) { $env:LBUG_VERSION } else { "" }
$TargetDir = if ($env:LBUG_TARGET_DIR) { $env:LBUG_TARGET_DIR } else { [System.IO.Path]::Combine($ProjectDir, ".cache", "lbug-prebuilt", "lib") }

if ($LibKind -ne "shared" -and $LibKind -ne "static") {
    Write-Error "Unsupported LBUG_LIB_KIND: $LibKind (expected 'shared' or 'static')"
    exit 1
}

# LBUG_ARCH selects the archive for a target other than the build host
# (build.rs sets it from CARGO_CFG_TARGET_ARCH); unset, the host decides.
$Arch = if ($env:LBUG_ARCH) { $env:LBUG_ARCH } else { $env:PROCESSOR_ARCHITECTURE }
# -eq is case-insensitive, so "AMD64" also matches "amd64", and so on.
if ($Arch -eq "AMD64" -or $Arch -eq "x86_64") {
    $Arch = "x86_64"
} elseif ($Arch -eq "ARM64" -or $Arch -eq "aarch64") {
    $Arch = "arm64"
} else {
    Write-Error "Unsupported Windows architecture: $Arch (prebuilt archives are published for x86_64 and arm64)"
    exit 1
}

if ($LibKind -eq "static") {
    $Archive = "liblbug-static-windows-${Arch}.zip"
    $ArtifactName = "liblbug-static-windows-${Arch}"
    $LibName = "lbug.lib"
} else {
    $Archive = "liblbug-windows-${Arch}.zip"
    $ArtifactName = "liblbug-windows-${Arch}"
    $LibName = "lbug_shared.dll"
}

$LibPath = Join-Path $TargetDir $LibName
if (Test-Path $LibPath) {
    Write-Output "liblbug already exists in $TargetDir"
    exit 0
}

New-Item -ItemType Directory -Force $TargetDir | Out-Null
$TmpDir = Join-Path ([System.IO.Path]::GetTempPath()) "lbug-download-$(Get-Random)"
New-Item -ItemType Directory -Force $TmpDir | Out-Null

try {
    $SourceDesc = ""
    if ($RunId) {
        if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
            Write-Error "gh CLI is required when LBUG_PRECOMPILED_RUN_ID is set"
            exit 1
        }
        gh run download $RunId --repo $Repository --name $ArtifactName --dir (Join-Path $TmpDir "artifact") *>$null
        if ($LASTEXITCODE -ne 0) {
            Write-Error "gh run download failed"
            exit 1
        }
        $ExtractedArchive = Get-ChildItem -Path (Join-Path $TmpDir "artifact") -Recurse -File -Name $Archive | Select-Object -First 1
        if (-not $ExtractedArchive) {
            Write-Error "Artifact ${ArtifactName} does not contain ${Archive}"
            exit 1
        }
        Move-Item -Path ([System.IO.Path]::Combine($TmpDir, "artifact", $ExtractedArchive)) -Destination ([System.IO.Path]::Combine($TmpDir, $Archive)) -Force
        $SourceDesc = "run:${RunId}/${ArtifactName}"
    } else {
        if ($VersionOverride) {
            $Version = $VersionOverride -replace '^v', ''
            $DownloadUrl = "https://github.com/${Repository}/releases/download/v${Version}/${Archive}"
            $SourceDesc = "release:v${Version}"
        } else {
            $DownloadUrl = "https://github.com/${Repository}/releases/latest/download/${Archive}"
            $SourceDesc = "release:latest"
        }
        try {
            Invoke-WebRequest -UseBasicParsing $DownloadUrl -OutFile (Join-Path $TmpDir $Archive)
        } catch {
            $statusCode = try { $_.Exception.Response.StatusCode.value__ } catch { 0 }
            Write-Error "Failed to download ${Archive} from ${DownloadUrl} (HTTP ${statusCode}). Check that the release exists and has this asset."
            exit 1
        }
    }

    $ArchivePath = Join-Path $TmpDir $Archive
    # Not Expand-Archive: Windows PowerShell 5.1 can pick up PowerShell 7's
    # Microsoft.PowerShell.Archive module through an inherited PSModulePath
    # (e.g. a cargo build started from pwsh), and that module calls a
    # three-argument ZipFile.ExtractToDirectory overload that .NET Framework
    # lacks. The two-argument overload exists everywhere; it refuses to
    # overwrite, so extract into the temp dir and copy over $TargetDir.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $ExtractDir = Join-Path $TmpDir "extract"
    [System.IO.Compression.ZipFile]::ExtractToDirectory($ArchivePath, $ExtractDir)
    Copy-Item -Path (Join-Path $ExtractDir "*") -Destination $TargetDir -Recurse -Force

    Write-Output "Installed ${Archive} from ${SourceDesc} to $TargetDir"
} finally {
    Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue
}

if (-not (Test-Path $LibPath)) {
    Write-Error "Expected precompiled library not found at $LibPath"
    exit 1
}

$OutEnvFile = if ($EnvFile) { $EnvFile } else { [System.IO.Path]::Combine($ProjectDir, ".cache", "lbug-prebuilt.env") }
$EnvFileDir = Split-Path -Parent $OutEnvFile
if (-not (Test-Path $EnvFileDir)) {
    New-Item -ItemType Directory -Force $EnvFileDir | Out-Null
}
@"
LBUG_LIBRARY_DIR=$TargetDir
LBUG_INCLUDE_DIR=$TargetDir
"@ | Set-Content -Path $OutEnvFile -Encoding utf8

Write-Output "Wrote $OutEnvFile"
Write-Output "Resolved precompiled library: $LibPath"
