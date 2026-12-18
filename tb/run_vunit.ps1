# V4.1 vector unit sim (vunit): standalone module + self-checking tb.
# ASCII-only (Windows PowerShell 5.1 reads .ps1 as ANSI).
# Usage: powershell -ExecutionPolicy Bypass -File .\tb\run_vunit.ps1
param(
    [string]$VivadoBin = "",
    [int]   $Threads   = 20
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root "scripts\vivado-env.ps1")
$VivadoBin = Resolve-VivadoBin $VivadoBin
$rtl  = Join-Path $root "rtl"
$tbd  = Join-Path $root "tb"
$work = Join-Path $tbd "sim"
New-Item -ItemType Directory -Force -Path $work | Out-Null
Set-Location $work

$xvlog = Join-Path $VivadoBin "xvlog.bat"
$xelab = Join-Path $VivadoBin "xelab.bat"
$xsim  = Join-Path $VivadoBin "xsim.bat"
foreach ($t in @($xvlog, $xelab, $xsim)) { if (-not (Test-Path $t)) { throw "not found: $t" } }

$lib  = "lib_vunit"
$snap = "snap_vunit"

& $xvlog -sv -work $lib `
    (Join-Path $rtl "vunit.sv") `
    (Join-Path $tbd "tb_vunit.sv") | Out-Null
if ($LASTEXITCODE -ne 0) { throw "xvlog failed" }

& $xelab -L $lib "$lib.tb_vunit" -s $snap --mt $Threads | Out-Null
if ($LASTEXITCODE -ne 0) { throw "xelab tb_vunit failed" }

$out = & $xsim $snap --runall 2>&1 | Out-String
($out -split "`n") | Where-Object { $_ -match "PASS|FAIL|MISMATCH|NEG OK" } |
    ForEach-Object { Write-Host ("  " + $_.Trim()) }

if ($out -match "TB_VUNIT PASS") {
    Write-Host "VUNIT: PASS"
    exit 0
}
Write-Host "VUNIT: FAIL"
exit 1
