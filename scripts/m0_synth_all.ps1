# Run the standard M0 synthesis/implementation matrix (ASCII-only output).
#
# Usage: powershell -ExecutionPolicy Bypass -File .\scripts\m0_synth_all.ps1
#        powershell -ExecutionPolicy Bypass -File .\scripts\m0_synth_all.ps1 -Impl
#        powershell -ExecutionPolicy Bypass -File .\scripts\m0_synth_all.ps1 -ImplOnly
#
#   -Impl     also does place&route for the 2x3 PACK=1 array (the money number).
#   -ImplOnly runs only that one job (use it to retry a single long job).
# Reports land in reports/ (util_*.rpt, timing_*.rpt).
#
# A failing job does NOT abort the whole matrix any more: each job is caught,
# the failure is printed, and the script exits non-zero at the end if any job
# failed. (First version used $ErrorActionPreference=Stop with 2>&1, so the very
# first stderr line from vivado.bat killed the matrix - that is how a transient
# "Could not open 'C' for writing" startup error ate the place&route job.)
param(
    [string]$VivadoBin = "",          # 留空 = 自动找（scripts\vivado-env.ps1）
    [string]$Period    = "3.333",
    [switch]$Impl,
    [switch]$ImplOnly,
    [switch]$List
)

$ErrorActionPreference = "Stop"
$root   = Split-Path -Parent $PSScriptRoot

# Vivado 不再写死在本机某个盘：解析顺序见 scripts\vivado-env.ps1
. (Join-Path $PSScriptRoot "vivado-env.ps1")
$VivadoBin = Resolve-VivadoBin $VivadoBin
$tcl    = Join-Path $root "scripts\m0_synth.tcl"
$vivado = Join-Path $VivadoBin "vivado.bat"
if (-not (Test-Path $vivado)) { throw "not found: $vivado" }

$jobs = @(
    @(0, 1, 1, "synth"),
    @(1, 1, 1, "synth"),
    @(0, 2, 3, "synth"),
    @(1, 2, 3, "synth"),
    @(1, 2, 3, "impl")
)
if (-not $Impl) { $jobs = @($jobs | Where-Object { $_[3] -ne "impl" }) }
if ($ImplOnly)  { $jobs = @(, @(1, 2, 3, "impl")) }

# -List: print the jobs that would run and exit (no Vivado launch).
# Handy to verify the array-of-arrays parses correctly: a leading comma inside
# "@( , @(...) )" double-nests the first element and would pass "0 1 1 synth"
# as a single tclarg, so check this before launching a 30-minute job.
if ($List) {
    foreach ($j in $jobs) { Write-Host ("### job: pack=$($j[0]) tiles=$($j[1])x$($j[2]) mode=$($j[3]) argcount=$($j.Count)") }
    exit 0
}

$failed = @()
foreach ($j in $jobs) {
    $p = $j[0]; $r = $j[1]; $c = $j[2]; $m = $j[3]
    Write-Host "### dispatching: pack=$p tiles=${r}x${c} mode=$m period=$Period"
    $ErrorActionPreference = "Continue"   # a job's stderr must not abort the matrix
    $code = 0
    try {
        & $vivado -mode batch -source $tcl -tclargs $p $r $c $m $Period 2>&1 |
            Select-String -Pattern "### M0|ERROR:|CRITICAL" |
            ForEach-Object { Write-Host "    $_" }
        $code = $LASTEXITCODE
    } catch {
        Write-Host "    ### JOB EXCEPTION: $_"
        $code = -1
    }
    if ($code -ne 0) {
        Write-Host "    ### JOB FAILED: pack=$p tiles=${r}x${c} mode=$m exit=$code"
        $failed += "pack=$p tiles=${r}x${c} mode=$m"
    }
    $ErrorActionPreference = "Stop"
}
Write-Host "### matrix done. reports in: $root\reports"
if ($failed.Count -gt 0) {
    Write-Host ("### FAILED JOBS: " + ($failed -join "; "))
    exit 1
}
Write-Host "### all jobs OK"
