# V4.2 generic im2col engine sim.
# ASCII-only (Windows PowerShell 5.1 reads .ps1 as ANSI).
# Usage: powershell -ExecutionPolicy Bypass -File .\tb\run_im2col_gen.ps1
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
$work = Join-Path $tbd "sim_im2col"
New-Item -ItemType Directory -Force -Path $work | Out-Null
Set-Location $work

$xvlog = Join-Path $VivadoBin "xvlog.bat"
$xelab = Join-Path $VivadoBin "xelab.bat"
$xsim  = Join-Path $VivadoBin "xsim.bat"

& $xvlog -sv -work lib_im2col `
    (Join-Path $rtl "im2col_gen.sv") `
    (Join-Path $tbd "tb_im2col_gen.sv") | Out-Null
if ($LASTEXITCODE -ne 0) { throw "xvlog failed" }

& $xelab -L lib_im2col "lib_im2col.tb_im2col_gen" -s snap_im2col --mt $Threads | Out-Null
if ($LASTEXITCODE -ne 0) { throw "xelab failed" }

$out = & $xsim snap_im2col --runall 2>&1 | Out-String
($out -split "`n") | Where-Object { $_ -match 'IM2COL_GEN|MISMATCH|TIMEOUT|NEG|TB_IM2COL' } |
    ForEach-Object { "  $_" }
if ($out -notmatch 'TB_IM2COL_GEN PASS') { throw "IM2COL: FAIL" }
"IM2COL_GEN: PASS"
