# Build the V4.2 MicroBlaze firmware (bare metal, no BSP).
#   powershell -File mb\build_fw.ps1
# Output: mb\mb_fw.elf (JTAG download) and mb\mb_fw.bin (raw image).
param(
    [string]$Gnu = "D:\AMDDesignTools\2026.1\gnu\microblaze\nt\bin"
)
$ErrorActionPreference = "Stop"
$here = Split-Path -Parent $PSScriptRoot
$src  = Join-Path $here "mb"
$gcc  = Join-Path $Gnu "mb-gcc.exe"
$objc = Join-Path $Gnu "mb-objcopy.exe"
if (-not (Test-Path $gcc)) { throw "missing $gcc" }

$elf = Join-Path $src "mb_fw.elf"
& $gcc -O2 -nostdlib -nostartfiles -ffreestanding -fno-stack-protector -mno-xl-soft-mul -mno-xl-soft-div -mlittle-endian `
    '-Wl,-Ttext=0x0' '-Wl,-e,_start' `
    -o $elf (Join-Path $src "start.S") (Join-Path $src "mb_fw.c")
if ($LASTEXITCODE -ne 0) { throw "mb-gcc failed" }
& $objc -O binary $elf (Join-Path $src "mb_fw.bin")
if ($LASTEXITCODE -ne 0) { throw "mb-objcopy failed" }
"FW_OK $elf"
