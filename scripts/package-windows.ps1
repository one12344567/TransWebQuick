param(
    [string]$Version = "",
    [switch]$SkipBuild,
    [switch]$SkipDictionary,
    [switch]$SkipOcrModels,
    [switch]$SkipInstaller
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$WinRoot = Join-Path $Root "windows"
$Manifest = Join-Path $WinRoot "Cargo.toml"

if ([string]::IsNullOrWhiteSpace($Version)) {
    $CargoText = Get-Content -Path $Manifest -Raw
    if ($CargoText -match '(?m)^version\s*=\s*"([^"]+)"') {
        $Version = $Matches[1]
    } else {
        $Version = "3.1.0"
    }
}

$CleanVersion = $Version.Trim().TrimStart('v', 'V')
$TagLabel = "v$CleanVersion"
if ($CleanVersion -match '^(\d+\.\d+\.\d+)') {
    $NumericVersion = $Matches[1]
} else {
    $NumericVersion = "3.1.0"
}

if (-not $SkipBuild) {
    $BuildScript = Join-Path $PSScriptRoot "build-windows.ps1"
    $BuildParams = @{ Release = $true }
    if ($SkipDictionary) {
        $BuildParams["SkipDictionary"] = $true
    }
    if ($SkipOcrModels) {
        $BuildParams["SkipOcrModels"] = $true
    }
    & $BuildScript @BuildParams
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

$ExePath = Join-Path $WinRoot "target\release\presstrans-app.exe"
if (-not (Test-Path $ExePath)) {
    throw "Release binary not found at $ExePath. Run without -SkipBuild first."
}

$DistDir = Join-Path $Root "dist"
$StagingRoot = Join-Path $DistDir "staging"
$PackageName = "PressTrans-$TagLabel-win-x64"
$StageDir = Join-Path $StagingRoot $PackageName

if (Test-Path $StageDir) {
    Remove-Item -Path $StageDir -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $StageDir | Out-Null

Copy-Item -Path $ExePath -Destination (Join-Path $StageDir "PressTrans.exe") -Force

$ReleaseDir = Split-Path -Parent $ExePath
$OrtDlls = Get-ChildItem -Path $ReleaseDir -Filter "onnxruntime*.dll" -File -ErrorAction SilentlyContinue
foreach ($dll in $OrtDlls) {
    Copy-Item -Path $dll.FullName -Destination (Join-Path $StageDir $dll.Name) -Force
}

$OcrSrcDir = Join-Path $WinRoot "assets\ocr"
$OcrOnnxFiles = Get-ChildItem -Path $OcrSrcDir -Filter "*.onnx" -File -ErrorAction SilentlyContinue
if ($OcrOnnxFiles) {
    $StageOcrDir = Join-Path $StageDir "ocr"
    New-Item -ItemType Directory -Force -Path $StageOcrDir | Out-Null
    foreach ($model in $OcrOnnxFiles) {
        Copy-Item -Path $model.FullName -Destination (Join-Path $StageOcrDir $model.Name) -Force
    }
} else {
    Write-Warning "PP-OCRv5 ONNX models not found in $OcrSrcDir; package will fall back to Windows built-in OCR."
}

$DictPath = Join-Path $WinRoot "assets\dictionary.sqlite"
if (Test-Path $DictPath) {
    Copy-Item -Path $DictPath -Destination (Join-Path $StageDir "dictionary.sqlite") -Force
    $DictLicense = Join-Path $WinRoot "assets\ECDICT-LICENSE.txt"
    if (Test-Path $DictLicense) {
        Copy-Item -Path $DictLicense -Destination (Join-Path $StageDir "ECDICT-LICENSE.txt") -Force
    }
} else {
    Write-Warning "Offline dictionary not found at $DictPath; portable package will omit dictionary.sqlite."
}

$ReadmePath = Join-Path $WinRoot "README.md"
if (Test-Path $ReadmePath) {
    Copy-Item -Path $ReadmePath -Destination (Join-Path $StageDir "README.md") -Force
}

$LicensePath = Join-Path $Root "LICENSE"
if (Test-Path $LicensePath) {
    Copy-Item -Path $LicensePath -Destination (Join-Path $StageDir "LICENSE") -Force
}

$ZipPath = Join-Path $DistDir "$PackageName-portable.zip"
if (Test-Path $ZipPath) {
    Remove-Item -Path $ZipPath -Force
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::CreateFromDirectory(
    $StageDir,
    $ZipPath,
    [System.IO.Compression.CompressionLevel]::Optimal,
    $false
)
Write-Host "Created portable archive: $ZipPath"

if (-not $SkipInstaller) {
    $IsccCmd = Get-Command iscc -ErrorAction SilentlyContinue
    $IsccPath = $null
    if ($null -ne $IsccCmd) {
        $IsccPath = $IsccCmd.Source
    } else {
        $Candidates = @(
            "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
            "${env:ProgramFiles}\Inno Setup 6\ISCC.exe",
            "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe"
        )
        foreach ($cand in $Candidates) {
            if ($cand -and (Test-Path $cand)) {
                $IsccPath = $cand
                break
            }
        }
    }

    if ($IsccPath) {
        $IssPath = Join-Path $Root "packaging\windows\presstrans.iss"
        Write-Host "Building Inno Setup installer with $IsccPath..."
        & $IsccPath "/DAppVersion=$NumericVersion" "/DTagLabel=$TagLabel" "/DSourceDir=$StageDir" "/DOutputDir=$DistDir" $IssPath
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        Write-Host "Created installer: $(Join-Path $DistDir "$PackageName-setup.exe")"
    } else {
        Write-Host "Inno Setup (ISCC.exe) not found; skipping Setup.exe. Install via: winget install JRSoftware.InnoSetup"
    }
}

$SumsPath = Join-Path $DistDir "SHA256SUMS.txt"
$Artifacts = Get-ChildItem -Path $DistDir -File | Where-Object { $_.Extension -in ".zip", ".exe" } | Sort-Object Name
$SumLines = foreach ($item in $Artifacts) {
    $hash = (Get-FileHash -Path $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $($item.Name)"
}
Set-Content -Path $SumsPath -Value $SumLines -Encoding Ascii
Write-Host "Wrote checksums: $SumsPath"
