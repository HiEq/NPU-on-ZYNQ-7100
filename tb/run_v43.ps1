# V4.3 unit sim: streaming A read (ASTRM/ASTRD) + drain-path requant/ReLU.
# ASCII-only (Windows PowerShell 5.1 reads .ps1 as ANSI).
# Usage: powershell -ExecutionPolicy Bypass -File .\tb\run_v43.ps1
param(
    [string]$VivadoBin = "",
    [int]   $Threads   = 12
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root "scripts\vivado-env.ps1")
$VivadoBin = Resolve-VivadoBin $VivadoBin
$rtl  = Join-Path $root "rtl"
$tbd  = Join-Path $root "tb"
$work = Join-Path $tbd "sim_v43"
New-Item -ItemType Directory -Force -Path $work | Out-Null
Set-Location $work

$xvlog = Join-Path $VivadoBin "xvlog.bat"
$xelab = Join-Path $VivadoBin "xelab.bat"
$xsim  = Join-Path $VivadoBin "xsim.bat"
foreach ($t in @($xvlog, $xelab, $xsim)) { if (-not (Test-Path $t)) { throw "not found: $t" } }

$lib = "lib_v43"
$snap = "snap_v43"
$files = @((Get-ChildItem (Join-Path $rtl "*.sv") | ForEach-Object { $_.FullName })) + (Join-Path $tbd "tb_v43.sv")
& $xvlog -sv -work $lib @files | Out-Null
if ($LASTEXITCODE -ne 0) { throw "xvlog failed" }

& $xelab -L $lib "$lib.tb_v43" -s $snap --mt $Threads | Out-Null
if ($LASTEXITCODE -ne 0) { throw "xelab failed" }

$out = & $xsim $snap --runall 2>&1 | Out-String
($out -split "`n") | Where-Object { $_ -match 'V43 |TB_V43' } |
    ForEach-Object { Write-Host ("  " + $_.Trim()) }

if ($out -match "TB_V43 PASS") {
    Write-Host "V43: PASS"
    exit 0
}
Write-Host "V43: FAIL"
exit 1
