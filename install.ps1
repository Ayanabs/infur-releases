# Infur one-line auto-configuring Windows installer (PowerShell):
#   irm https://raw.githubusercontent.com/Ayanabs/infur-releases/main/install.ps1 | iex
#
# Environment overrides:
#   $env:INFUR_VERSION         Release tag, e.g. "v0.1.3" (default: latest)
#   $env:INFUR_INSTALL_DIR     Install folder (default: $env:LOCALAPPDATA\Programs\Infur)
#   $env:INFUR_DATA_DIR        Data/PTX folder (default: $env:LOCALAPPDATA\Infur)
#   $env:INFUR_CUDA            auto | 1 | 0 (default: auto)
#   $env:INFUR_NO_MODIFY_PATH  Set to "1" to skip updating User PATH / env vars

$ErrorActionPreference = "Stop"

$InfurRepo    = "Ayanabs/infur-releases"
$InfurVersion = if ($env:INFUR_VERSION)        { $env:INFUR_VERSION }        else { "latest" }
$InstallDir   = if ($env:INFUR_INSTALL_DIR)    { $env:INFUR_INSTALL_DIR }    else { Join-Path $env:LOCALAPPDATA "Programs\Infur" }
$DataDir      = if ($env:INFUR_DATA_DIR)       { $env:INFUR_DATA_DIR }       else { Join-Path $env:LOCALAPPDATA "Infur" }
$CudaMode     = if ($env:INFUR_CUDA)           { $env:INFUR_CUDA }           else { "auto" }
$NoModifyPath = if ($env:INFUR_NO_MODIFY_PATH) { $env:INFUR_NO_MODIFY_PATH } else { "0" }

function Write-Log($msg)  { Write-Host "[infur] $msg" }
function Write-Warn($msg) { Write-Warning "[infur] $msg" }

$Arch = switch ($env:PROCESSOR_ARCHITECTURE) {
    "AMD64" { "x86_64" }
    "ARM64" { "aarch64" }
    default { throw "Unsupported Windows architecture: $($env:PROCESSOR_ARCHITECTURE)" }
}

$RamGb = "0.0"
try {
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
    $RamGb = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1).ToString("0.0")
} catch {}

$HasCuda = $false
$GpuCount = 0
$GpuName = "none"
$GpuSm = "none"
$GpuVramGb = "0.0"
$GpuTotalVramGb = "0.0"
$VramBudgetGb = "0.0"
$PtxInstalled = $false

if ($CudaMode -ne "0") {
    $nvidiaSmi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if ($nvidiaSmi) {
        try {
            $gpuLines = @(& nvidia-smi --query-gpu=name,compute_cap,memory.total --format=csv,noheader,nounits 2>$null | Where-Object { $_.Trim() -ne "" })
            if ($gpuLines.Count -gt 0) {
                $HasCuda = $true
                $GpuCount = $gpuLines.Count
                $parts = $gpuLines[0].Split(",") | ForEach-Object { $_.Trim() }
                $GpuName = $parts[0]
                if ($parts.Length -ge 2 -and $parts[1]) {
                    $GpuSm = "sm_" + ($parts[1] -replace "\.", "")
                } else {
                    $GpuSm = "sm_75"
                }
                if ($parts.Length -ge 3 -and $parts[2]) {
                    $vramGbVal = [double]$parts[2] / 1024.0
                    $totalVramMib = ($gpuLines | ForEach-Object { [double]($_.Split(",")[2].Trim()) } | Measure-Object -Sum).Sum
                    $GpuVramGb = [math]::Round($vramGbVal, 1).ToString("0.0")
                    $GpuTotalVramGb = [math]::Round($totalVramMib / 1024.0, 1).ToString("0.0")
                    $sumBudget = 0.0
                    foreach ($gl in $gpuLines) {
                        $gb = [double]($gl.Split(",")[2].Trim()) / 1024.0
                        $b = $gb * 0.90
                        if ($gb -ge 8.0 -and ($gb - $b) -lt 1.0) { $b = $gb - 1.0 }
                        if ($b -lt 1.0) { $b = $gb * 0.80 }
                        $sumBudget += [math]::Floor($b * 10.0) / 10.0
                    }
                    $VramBudgetGb = [math]::Round($sumBudget, 1).ToString("0.0")
                }
            }
        } catch {}
    }
    if (-not $HasCuda -and $CudaMode -eq "1") {
        $HasCuda = $true
        $GpuCount = 1
        $GpuName = "NVIDIA GPU (forced)"
        $GpuSm = "sm_75"
        $VramBudgetGb = "14.0"
    }
}
$GpuDesc = if ($GpuCount -gt 1) { "${GpuCount}x $GpuName" } else { $GpuName }

Write-Log "Detected hardware: windows/$Arch (RAM=${RamGb} GB, GPU=${GpuDesc}, SM=${GpuSm}, VRAM=${GpuTotalVramGb} GB total / ${GpuVramGb} GB per GPU)"
Write-Log "Selected backend: $(if ($HasCuda) { 'CUDA Hybrid' } else { 'CPU-Only' })"
Write-Log "Target install directory: $InstallDir"

$TmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("infur-install-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $TmpDir | Out-Null
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

try {
    $asset = if ($Arch -eq "x86_64" -and $HasCuda) {
        "infur-windows-x86_64-cuda.zip"
    } else {
        "infur-windows-$Arch.zip"
    }
    $baseUrl = if ($InfurVersion -eq "latest") {
        "https://github.com/$InfurRepo/releases/latest/download"
    } else {
        "https://github.com/$InfurRepo/releases/download/$InfurVersion"
    }

    $zipUrl = "$baseUrl/$asset"
    $shaUrl = "$zipUrl.sha256"
    $zipPath = Join-Path $TmpDir $asset
    $shaPath = Join-Path $TmpDir "$asset.sha256"

    Write-Log "Downloading $asset..."
    Invoke-WebRequest -Uri $zipUrl -OutFile $zipPath -UseBasicParsing

    try {
        Invoke-WebRequest -Uri $shaUrl -OutFile $shaPath -UseBasicParsing
        $expected = (Get-Content $shaPath -Raw).Trim().Split()[0].ToLowerInvariant()
        $actual = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($expected -ne $actual) {
            throw "SHA256 mismatch for $asset (expected $expected, got $actual)"
        }
        Write-Log "SHA256 checksum verified."
    } catch {
        if ($_.Exception.Message -like "SHA256 mismatch*") { throw }
    }

    $extractDir = Join-Path $TmpDir "extract"
    Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force

    $bin = Get-ChildItem -Path $extractDir -Recurse -Filter "infur.exe" | Select-Object -First 1
    if (-not $bin) { throw "Release archive $asset did not contain infur.exe" }

    Copy-Item -Path $bin.FullName -Destination (Join-Path $InstallDir "infur.exe") -Force

    $ptxSrc = Join-Path $extractDir "ptx"
    if (Test-Path $ptxSrc) {
        $ptxDest = Join-Path $DataDir "ptx"
        New-Item -ItemType Directory -Force -Path $ptxDest | Out-Null
        Copy-Item -Path (Join-Path $ptxSrc "*.ptx") -Destination $ptxDest -Force -ErrorAction SilentlyContinue
        $PtxInstalled = $true
    }

    $Backend = if ($HasCuda) { "cuda-hybrid" } else { "cpu" }
    $ChatFlags = if ($HasCuda) { "--tmac" } else { "--q4-all" }
    $ServeFlags = if ($HasCuda) { "--vram-budget-gb $VramBudgetGb --tmac" } else { "" }

    if ($NoModifyPath -ne "1") {
        $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
        if (-not $userPath) { $userPath = "" }
        $pathEntries = $userPath.Split(";") | Where-Object { $_ -ne "" }
        if ($pathEntries -notcontains $InstallDir) {
            $newPath = ($pathEntries + $InstallDir) -join ";"
            [Environment]::SetEnvironmentVariable("Path", $newPath, "User")
            $env:PATH = "$InstallDir;$env:PATH"
        }
        [Environment]::SetEnvironmentVariable("INFUR_BACKEND", $Backend, "User")
        [Environment]::SetEnvironmentVariable("INFUR_CUDA_ARCH", $GpuSm, "User")
        [Environment]::SetEnvironmentVariable("INFUR_VRAM_BUDGET_GB", $VramBudgetGb, "User")
        if ($PtxInstalled) {
            $ptxPath = Join-Path $DataDir "ptx"
            [Environment]::SetEnvironmentVariable("INFUR_PTX_DIR", $ptxPath, "User")
            $env:INFUR_PTX_DIR = $ptxPath
        }
    }

    $infurExe = Join-Path $InstallDir "infur.exe"
    try {
        & $infurExe hw-probe | Set-Content -Path (Join-Path $DataDir "hardware.json") -Encoding UTF8
    } catch {}

    Write-Host ""
    Write-Log "Installation & auto-configuration complete!"
    Write-Log "  Binary:   $infurExe"
    Write-Log "  Data dir: $DataDir"
    Write-Log "  Mode:     $Backend (RAM=${RamGb} GB, VRAM budget=${VramBudgetGb} GB)"
    Write-Host ""
    Write-Log "Open a new terminal (or run 'infur --help' now) and try:"
    if ($HasCuda) {
        Write-Host "  infur serve --model-dir <model-dir> $ServeFlags"
        Write-Host "  infur chat  <model-dir> $ChatFlags"
    } else {
        Write-Host "  infur chat  <model-dir> $ChatFlags"
        Write-Host "  infur serve --model-dir <model-dir>"
    }
} finally {
    Remove-Item -Recurse -Force -Path $TmpDir -ErrorAction SilentlyContinue
}
