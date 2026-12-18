# Run all M0 simulation cases (Vivado xsim).
#
# ASCII-only output on purpose: Windows PowerShell 5.1 reads .ps1 as ANSI and
# non-ASCII bytes break the parser (verified the hard way).
#
# Note on this machine: the Vivado .bat wrappers (xvlog/xelab/xsim) eat '=' in
# command-line arguments (e.g. "--generic_top PACK=1" arrives as "PACK 1").
# So this script only uses '='-free options, and passes the test case to the
# testbench through the file ../vectors/current.txt instead of a plusarg.
#
# Usage: powershell -ExecutionPolicy Bypass -File .\tb\run_all.ps1
#        powershell -ExecutionPolicy Bypass -File .\tb\run_all.ps1 -VivadoBin "C:\Xilinx\Vivado\2026.1\bin"
param(
    [string]$VivadoBin = "",          # empty = auto-detect (scripts\vivado-env.ps1)
    [int]   $Threads   = 20           # i9-13900H = 20 logical processors, use all of them
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot

# Vivado 不再写死在本机某个盘：解析顺序见 scripts\vivado-env.ps1
# （参数 > scripts\vivado.local.ps1 > $env:VIVADO_BIN > PATH > 常见安装根）。
. (Join-Path $root "scripts\vivado-env.ps1")
$VivadoBin = Resolve-VivadoBin $VivadoBin
$rtl  = Join-Path $root "rtl"
$tbd  = Join-Path $root "tb"
$vecDir = Join-Path $tbd "vectors"
$work = Join-Path $tbd  "sim"
New-Item -ItemType Directory -Force -Path $work | Out-Null
Set-Location $work

$xvlog = Join-Path $VivadoBin "xvlog.bat"
$xelab = Join-Path $VivadoBin "xelab.bat"
$xsim  = Join-Path $VivadoBin "xsim.bat"
foreach ($t in @($xvlog, $xelab, $xsim)) { if (-not (Test-Path $t)) { throw "not found: $t" } }

$results = @()

function Run-Case {
    param([string]$Snapshot, [string]$Vec, [switch]$ExpectMismatch, [string]$Label)
    $content = if ($ExpectMismatch) { "../vectors/$Vec NEG" } else { "../vectors/$Vec" }
    [System.IO.File]::WriteAllText((Join-Path $vecDir "current.txt"), $content)
    $out = & $xsim $Snapshot --runall 2>&1 | Out-String
    $line = ($out -split "`n" | Where-Object { $_ -match "TB_RESULT" } | Select-Object -First 1)
    if (-not $line) { $line = "TB_RESULT FAIL  (no output / crash)" }
    $script:results += [pscustomobject]@{ Case = $Label; Result = $line.Trim() }
    Write-Host ("  " + $line.Trim())
}

function Elab {
    param([string]$Top, [string]$Snap)
    # xsim itself has no thread switch (--mt is rejected); threads only apply to xelab
    & $xelab -L "lib_p$pack" "lib_p$pack.$Top" -s $Snap -debug typical --mt $Threads | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "xelab $Top failed" }
}

foreach ($pack in 0, 1) {
    Write-Host ("=== PACK=" + $pack + " ===")
    $lib = "lib_p$pack"
    $files = @((Join-Path $rtl "pe.sv"), (Join-Path $rtl "pe_tile.sv"),
               (Join-Path $tbd "tb_pe.sv"), (Join-Path $tbd "tb_pe_tile.sv"))
    if ($pack -eq 1) { & $xvlog -sv -work $lib -d NPU_PACK2 @files | Out-Null }
    else             { & $xvlog -sv -work $lib              @files | Out-Null }
    if ($LASTEXITCODE -ne 0) { throw "xvlog failed (pack=$pack)" }

    Elab "tb_pe"      "snap_pe_p$pack"
    Elab "tb_pe_tile" "snap_tile_p$pack"

    Run-Case "snap_pe_p$pack" "pe_pack$pack.txt" -Label "pe   PACK=$pack"
    foreach ($case in "K01", "K16", "K48", "K49", "MASK") {
        Run-Case "snap_tile_p$pack" "tile_p${pack}_$case.txt" -Label "tile PACK=$pack $case"
    }
    Run-Case "snap_tile_p$pack" "tile_p${pack}_NEG.txt" -ExpectMismatch -Label "tile PACK=$pack NEG"
}

Write-Host ""
Write-Host "=================== SUMMARY ==================="
$results | Format-Table -AutoSize
$bad = @($results | Where-Object { $_.Result -notmatch "TB_RESULT PASS" })
if ($bad.Count -eq 0) { Write-Host "ALL PASS (including negative control)" }
else { Write-Host ("$($bad.Count) case(s) FAILED") }
