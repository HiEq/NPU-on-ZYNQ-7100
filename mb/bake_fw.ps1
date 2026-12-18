# Bake the MB firmware into the bitstream so it survives QSPI cold boot
# (no JTAG needed at run time).
#
#   powershell -File mb\bake_fw.ps1                     # after a passing build
#   -> writes vivado/npu_proj/.../impl_1/system_wrapper_mb.bit
#
# Then use system_wrapper_mb.bit as the PL part of BOOT.BIN (boot/README-v40.md).
param(
    [string]$VivadoBin = "D:\AMDDesignTools\2026.1\Vivado\bin",
    [string]$BitIn  = "",
    [string]$BitOut = ""
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
if ($BitIn  -eq "") { $BitIn  = Join-Path $root "vivado\npu_proj\npu_z7100.runs\impl_1\system_wrapper.bit" }
if ($BitOut -eq "") { $BitOut = Join-Path $root "vivado\npu_proj\npu_z7100.runs\impl_1\system_wrapper_mb.bit" }
$elf  = Join-Path $root "mb\mb_fw.elf"
$mi   = Join-Path $root "vivado\npu_proj\npu_z7100.runs\impl_1\system_wrapper_meminfo.mmi"
if (-not (Test-Path $BitIn)) { throw "missing bitstream: $BitIn" }
if (-not (Test-Path $elf))   { throw "missing $elf (run mb\build_fw.ps1)" }
if (-not (Test-Path $mi)) {
    # meminfo is produced by write_mem_info on the implemented design; the
    # updatemem tool requires a .mmi extension.
    $t = @"
open_project {$root/vivado/npu_proj/npu_z7100.xpr}
open_run impl_1
write_mem_info {$mi}
puts "MEMINFO_OK"
exit
"@
    $fm = Join-Path $env:TEMP "mb_meminfo.tcl"
    Set-Content -Path $fm -Value $t -Encoding ascii
    & (Join-Path $VivadoBin "vivado.bat") -mode batch -nolog -nojournal -source $fm 2>&1 |
        ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ -match 'MEMINFO_OK|ERROR' }
    if (-not (Test-Path $mi)) { throw "missing meminfo: $mi" }
}

# updatemem is a standalone Vivado tool (not a Vivado Tcl command).
$updatemem = Join-Path $VivadoBin "updatemem.bat"
if (-not (Test-Path $updatemem)) { throw "missing updatemem: $updatemem" }
& $updatemem -force -meminfo $mi -data $elf -bit $BitIn -proc "system_i/microblaze_0" -out $BitOut 2>&1 |
    ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ -match 'update_mem completed|ERROR|CRITICAL|WARNING' }
if (-not (Test-Path $BitOut)) { throw "updatemem did not produce $BitOut" }
"BAKED $BitOut"
