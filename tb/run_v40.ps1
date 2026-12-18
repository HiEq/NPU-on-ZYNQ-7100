# V4.0 unit sims: flat weight cache + cpost.
# ASCII-only (Windows PowerShell 5.1 reads .ps1 as ANSI).
# Usage: powershell -ExecutionPolicy Bypass -File .\tb\run_v40.ps1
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

$lib = "lib_v40"
& $xvlog -sv -work $lib `
    (Join-Path $rtl "wbuf.sv") `
    (Join-Path $rtl "cpost.sv") `
    (Join-Path $rtl "vunit.sv") `
    (Join-Path $rtl "vunit_regs.sv") `
    (Join-Path $tbd "tb_wbuf_page.sv") `
    (Join-Path $tbd "tb_cpost.sv") `
    (Join-Path $tbd "tb_vunit_regs.sv") | Out-Null
if ($LASTEXITCODE -ne 0) { throw "xvlog failed" }

& $xelab -L $lib "$lib.tb_wbuf_page" -s snap_wbuf --mt $Threads | Out-Null
if ($LASTEXITCODE -ne 0) { throw "xelab tb_wbuf_page failed" }
& $xelab -L $lib "$lib.tb_cpost" -s snap_cpost --mt $Threads | Out-Null
if ($LASTEXITCODE -ne 0) { throw "xelab tb_cpost failed" }
& $xelab -L $lib "$lib.tb_vunit_regs" -s snap_vregs --mt $Threads | Out-Null
if ($LASTEXITCODE -ne 0) { throw "xelab tb_vunit_regs failed" }

$results = @()
foreach ($s in "snap_wbuf", "snap_cpost", "snap_vregs") {
    $out = & $xsim $s --runall 2>&1 | Out-String
    ($out -split "`n") | Where-Object { $_ -match "PASS|FAIL|ERROR|MISMATCH" } |
        ForEach-Object { Write-Host ("  " + $_.Trim()) }
    $results += [pscustomobject]@{
        Snap = $s
        Pass = [bool](($out -split "`n") | Where-Object { $_ -match "PASS" })
    }
}

$bad = @($results | Where-Object { -not $_.Pass })
$results | Format-Table -AutoSize
if ($bad.Count -eq 0) { Write-Host "V40 UNIT: ALL PASS" }
else { Write-Host "V40 UNIT: FAIL"; exit 1 }
