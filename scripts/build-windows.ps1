param(
    [switch]$SkipDictionary,
    [switch]$SkipOcrModels,
    [switch]$TestOnly,
    [switch]$Release
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$Manifest = Join-Path $Root "windows\Cargo.toml"
$AssetsDir = Join-Path $Root "windows\assets"
$DictPath = Join-Path $AssetsDir "dictionary.sqlite"
$OcrDir = Join-Path $AssetsDir "ocr"
$DetModelPath = Join-Path $OcrDir "ch_PP-OCRv5_mobile_det.onnx"

if (-not $SkipDictionary) {
    if (-not (Test-Path $DictPath)) {
        Write-Host "Building offline SQLite dictionary into $AssetsDir..."
        python (Join-Path $Root "scripts\build-dictionary.py") --output $AssetsDir
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    } else {
        Write-Host "Offline dictionary already present at $DictPath"
    }
}

if (-not $SkipOcrModels) {
    if (-not (Test-Path $DetModelPath)) {
        Write-Host "Downloading PP-OCRv5 offline OCR models into $OcrDir..."
        $PyCmd = Get-Command python -ErrorAction SilentlyContinue
        if ($null -ne $PyCmd) {
            python (Join-Path $Root "scripts\build-ocr-models.py") --output $OcrDir
        } else {
            py (Join-Path $Root "scripts\build-ocr-models.py") --output $OcrDir
        }
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    } else {
        Write-Host "Offline OCR models already present in $OcrDir"
    }
}

Write-Host "Running Rust workspace tests..."
if (Test-Path $DictPath) {
    $env:PRESSTRANS_DICTIONARY = $DictPath
}
if (Test-Path $DetModelPath) {
    $env:PRESSTRANS_OCR_DIR = $OcrDir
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
