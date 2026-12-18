# Run the M1 operand-fabric simulation (Vivado xsim).
#
# Separate from run_all.ps1 on purpose: run_all.ps1 is the frozen M0 evidence
# script (14 cases, PACK=0/1). This one compiles the M1 RTL and runs tb_feeder.
#
# Same machine caveats as run_all.ps1: Vivado .bat wrappers eat '=' in args, so
# only '='-free options are used and the case name travels via ../vectors/current.txt.
#
# Usage: powershell -ExecutionPolicy Bypass -File .\tb\run_m1.ps1
#        powershell -ExecutionPolicy Bypass -File .\tb\run_m1.ps1 -Gen
param(
    [string]$VivadoBin = "",          # empty = auto-detect (scripts\vivado-env.ps1)
    [int]   $Threads   = 20,          # i9-13900H = 20 logical processors
    [switch]$Gen                      # also regenerate the vectors
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot

# Vivado 不再写死在本机某个盘：解析顺序见 scripts\vivado-env.ps1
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

if ($Gen) {
    & python (Join-Path $tbd "gen_m1_vectors.py")
    if ($LASTEXITCODE -ne 0) { throw "gen_m1_vectors.py failed" }
}

$lib = "lib_m1"
$files = @(
    (Join-Path $rtl "pe.sv"),
    (Join-Path $rtl "pe_tile.sv"),
    (Join-Path $rtl "m0_top.sv"),
    (Join-Path $rtl "abuf.sv"),
    (Join-Path $rtl "wbuf.sv"),
    (Join-Path $rtl "operand_feeder.sv"),
    (Join-Path $tbd "tb_feeder.sv")
)
# PACK=1 (NPU_PACK2): the config M0 settled on (64 logical rows, 1 DSP/PE)
& $xvlog -sv -work $lib -d NPU_PACK2 @files | Out-Null
if ($LASTEXITCODE -ne 0) { throw "xvlog failed" }

# xsim itself has no thread switch (--mt is rejected); threads only apply to xelab
# NOTE: piping the .bat loader straight to Out-Null occasionally makes the
# loader return non-zero before xelab starts (xelab.log is not even touched).
# Tee the output to a log so a real error is visible and the exit code is stable.
$elog = Join-Path $work "xelab_console.log"
& $xelab -L $lib "$lib.tb_feeder" -s snap_feeder --mt $Threads 2>&1 |
    Tee-Object -FilePath $elog | Out-Null
if ($LASTEXITCODE -ne 0) {
    Get-Content $elog -Tail 40
    throw "xelab failed (exit $LASTEXITCODE)"
}

$results = @()
function Run-Case {
    param([string]$Vec, [switch]$ExpectMismatch, [string]$Label)
    $content = if ($ExpectMismatch) { "../vectors/$Vec NEG" } else { "../vectors/$Vec" }
    [System.IO.File]::WriteAllText((Join-Path $vecDir "current.txt"), $content)
    $out = & $xsim snap_feeder --runall 2>&1 | Out-String
    $line = ($out -split "`n" | Where-Object { $_ -match "TB_RESULT" } | Select-Object -First 1)
    if (-not $line) { $line = "TB_RESULT FAIL  (no output / crash)" }
    # NOTE: tb_feeder 自己处理负控（NEG 模式下"有失配"才算 PASS），
    # 所以这里不要再翻一次，直接照抄 TB 的结论。
    Write-Host ("  " + $line.Trim())
    return [pscustomobject]@{ Case = $Label; Result = $line.Trim() }
}

Write-Host "=== M1 operand fabric (PACK=1) ==="
$results += Run-Case "m1_p1.txt"     -Label "feeder  m1_p1"
$results += Run-Case "m1_p1_NEG.txt" -ExpectMismatch -Label "feeder  NEG"

Write-Host ""
Write-Host "=================== SUMMARY ==================="
$results | Format-Table -AutoSize
$bad = @($results | Where-Object { $_.Result -notmatch "TB_RESULT PASS" })
if ($bad.Count -eq 0) { Write-Host "ALL PASS (including negative control)" }
else { Write-Host ("$($bad.Count) case(s) FAILED") }
