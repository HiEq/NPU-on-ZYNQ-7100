# Run the M2 AXI-shell simulation (Vivado xsim).
#
# 与 run_all.ps1 / run_m1.ps1 并列：那两条是 M0/M1 的冻结证据链，这条是 M2 的
# AXI 壳（npu_axi_top）自检 —— 用 AXI4-Lite 主机模型走完整条数据通路：
# 写 A/W -> start -> 读 C，与 gen_m1_vectors.py 的预言机逐元素 bit-exact 对拍。
#
# 本机的坑（沿用前两条脚本）：
#   * vivado/xsim 的 .bat 包装会吃掉参数里的 '='，所以参数都走文件
#     （用例名走 ../vectors/current.txt，用例上限走 ../vectors/axi_limit.txt）；
#   * xsim 不接受 --mt，线程只在 xelab；
#   * 中文输出走子进程管道会乱码 -> 脚本里只匹配 ASCII 锚点（TB_RESULT）。
#
# Usage: powershell -ExecutionPolicy Bypass -File .\tb\run_axi.ps1
#        powershell -ExecutionPolicy Bypass -File .\tb\run_axi.ps1 -MaxCase 1   # 只跑第一个用例
#        powershell -ExecutionPolicy Bypass -File .\tb\run_axi.ps1 -Gen         # 顺便重生成向量
#        powershell -ExecutionPolicy Bypass -File .\tb\run_axi.ps1 -Stall 3 -MaxCase 2
#             每 3 拍把 feeder 的 stall_in 拉高 2 拍（背压注入），验证"带背压也 bit-exact"
param(
    [string]$VivadoBin = "",          # 留空 = 自动找（scripts\vivado-env.ps1）
    [int]   $Threads   = 20,          # i9-13900H = 20 logical processors
    [int]   $MaxCase   = 0,           # 0 = 跑向量文件里的全部用例
    [int]   $Stall     = 0,           # 背压注入周期（0 = 关闭）。每次运行都会写文件，
                                      # 免得上一轮的残留值静默生效
    [switch]$Gen                      # also regenerate the vectors (needs python + numpy)
)

$ErrorActionPreference = "Stop"
$root   = Split-Path -Parent $PSScriptRoot

# Vivado 不再写死在本机某个盘：解析顺序见 scripts\vivado-env.ps1
. (Join-Path $root "scripts\vivado-env.ps1")
$VivadoBin = Resolve-VivadoBin $VivadoBin
$rtl    = Join-Path $root "rtl"
$tbd    = Join-Path $root "tb"
$vecDir = Join-Path $tbd  "vectors"
$work   = Join-Path $tbd  "sim"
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

$lib = "lib_axi"
$files = @(
    (Join-Path $rtl "pe.sv"),
    (Join-Path $rtl "pe_tile.sv"),
    (Join-Path $rtl "m0_top.sv"),
    (Join-Path $rtl "abuf.sv"),
    (Join-Path $rtl "wbuf.sv"),
    (Join-Path $rtl "cpost.sv"),
    (Join-Path $rtl "operand_feeder.sv"),
    (Join-Path $rtl "npu_dma.sv"),
    (Join-Path $rtl "vunit.sv"),
    (Join-Path $rtl "vunit_regs.sv"),
    (Join-Path $rtl "im2col_gen.sv"),
        (Join-Path $rtl "npu_axi_top.sv"),
    (Join-Path $tbd "tb_axi.sv")
)
# PACK=1（NPU_PACK2）：与 run_m1.ps1 同一份配置
$xv = & $xvlog -sv -work $lib -d NPU_PACK2 @files 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    # 编译报错必须打出来：xvlog 的报错是 ASCII（VRFC...），不会被管道弄乱
    Write-Host "--- xvlog output (last 30 lines) ---"
    ($xv -split "`n") | Select-Object -Last 30 | ForEach-Object { Write-Host ("  | " + $_.TrimEnd()) }
    throw "xvlog failed"
}

$xe = & $xelab -L $lib "$lib.tb_axi" -s snap_axi --mt $Threads 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    Write-Host "--- xelab output (last 30 lines) ---"
    ($xe -split "`n") | Select-Object -Last 30 | ForEach-Object { Write-Host ("  | " + $_.TrimEnd()) }
    throw "xelab failed"
}

# 用例上限通过文件传给 TB（不用 plusargs，见文件头）
[System.IO.File]::WriteAllText((Join-Path $vecDir "axi_limit.txt"), "$MaxCase")
# 背压注入周期（写 0 = 明确关闭，避免残留）
[System.IO.File]::WriteAllText((Join-Path $vecDir "axi_stall.txt"), "$Stall")

$results = @()
function Run-Case {
    param([string]$Vec, [switch]$ExpectMismatch, [string]$Label)
    $content = if ($ExpectMismatch) { "../vectors/$Vec NEG" } else { "../vectors/$Vec" }
    [System.IO.File]::WriteAllText((Join-Path $vecDir "current.txt"), $content)
    $out  = & $xsim snap_axi --runall 2>&1 | Out-String
    $safe = ("axi_" + $Label.Trim()) -replace '\s+', '_'
    $log  = Join-Path $work "$safe.log"
    [System.IO.File]::WriteAllText($log, $out)      # 全量日志留证据（probe/PAGE/MISMATCH 都在里面）
    $line = ($out -split "`n" | Where-Object { $_ -match "TB_RESULT" } | Select-Object -First 1)
    if (-not $line) { $line = "TB_RESULT FAIL  cases=0 passes=0 mismatches=0  (no output / crash)" }
    $line = $line.Trim()
    $script:results += [pscustomobject]@{ Case = $Label; Result = $line; Log = "$safe.log" }
    Write-Host ("  " + $line)
    if ($line -notmatch "TB_RESULT PASS") {
        Write-Host "  --- tail of $safe.log ---"
        ($out -split "`n") | Select-Object -Last 22 | ForEach-Object { Write-Host ("  | " + $_.TrimEnd()) }
    }
}

Write-Host "=== M2 AXI shell (PACK=1, MaxCase=$MaxCase, Stall=$Stall) ==="
$lbl = if ($Stall -gt 0) { "stall$Stall" } else { "" }
Run-Case "m1_p1.txt"     -Label "m1_p1$lbl"
Run-Case "m1_p1_NEG.txt" -ExpectMismatch -Label "NEG$lbl"

Write-Host ""
Write-Host "=================== SUMMARY ==================="
$results | Format-Table -AutoSize
$bad = @($results | Where-Object { $_.Result -notmatch "TB_RESULT PASS" })
if ($bad.Count -eq 0) { Write-Host "ALL PASS (including negative control)" }
else { Write-Host ("$($bad.Count) case(s) FAILED") }
