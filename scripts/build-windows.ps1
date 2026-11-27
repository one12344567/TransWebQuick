param(
    [switch]$SkipDictionary,
    [switch]$TestOnly,
    [switch]$Release
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$Manifest = Join-Path $Root "windows\Cargo.toml"
$AssetsDir = Join-Path $Root "windows\assets"
$DictPath = Join-Path $AssetsDir "dictionary.sqlite"

if (-not $SkipDictionary) {
    if (-not (Test-Path $DictPath)) {
        Write-Host "Building offline SQLite dictionary into $AssetsDir..."
        python (Join-Path $Root "scripts\build-dictionary.py") --output $AssetsDir
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    } else {
        Write-Host "Offline dictionary already present at $DictPath"
    }
}

Write-Host "Running Rust workspace tests..."
if (Test-Path $DictPath) {
    $env:PRESSTRANS_DICTIONARY = $DictPath
}
cargo test --workspace --manifest-path $Manifest
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

if ($TestOnly) {
    exit 0
}

$BuildArgs = @("build", "--workspace", "--manifest-path", $Manifest)
if ($Release) {
    $BuildArgs += "--release"
}
Write-Host "Building Windows workspace..."
cargo @BuildArgs
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
