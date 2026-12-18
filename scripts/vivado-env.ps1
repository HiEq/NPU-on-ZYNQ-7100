# Resolve the Vivado bin directory without hardcoding a machine-specific path.
#
# Resolution order:
#   1. -VivadoBin <path>         explicit argument, wins
#   2. scripts\vivado.local.ps1  local override, gitignored (see the .example next to it)
#   3. $env:VIVADO_BIN
#   4. vivado.bat on PATH
#   5. common install roots      (C:\Xilinx\Vivado\<ver>\bin, $env:XILINX_VIVADO\bin)
#
# Throws with an actionable message if none of them works.
# ASCII only (PowerShell 5.1 reads .ps1 as ANSI unless it has a UTF-8 BOM).

$script:VivadoBinLocal = $null
$localCfg = Join-Path $PSScriptRoot 'vivado.local.ps1'
if (Test-Path $localCfg) {
    . $localCfg
    if ($VIVADO_BIN) { $script:VivadoBinLocal = $VIVADO_BIN }
}

function Resolve-VivadoBin {
    param([string]$Explicit)

    function _VivadoCheck([string]$p) {
        if (-not $p) { return $null }
        if (Test-Path (Join-Path $p 'vivado.bat')) { return (Resolve-Path $p).Path }
        return $null
    }

    $hit = _VivadoCheck $Explicit
    if ($hit) { return $hit }

    $hit = _VivadoCheck $script:VivadoBinLocal
    if ($hit) { return $hit }

    $hit = _VivadoCheck $env:VIVADO_BIN
    if ($hit) { return $hit }

    $cmd = Get-Command vivado.bat -ErrorAction SilentlyContinue
    if ($cmd) { return (Split-Path -Parent $cmd.Source) }

    $roots = @()
    if ($env:XILINX_VIVADO) { $roots += (Split-Path -Parent $env:XILINX_VIVADO) }
    $roots += 'C:\Xilinx\Vivado'
    foreach ($r in $roots) {
        if (-not (Test-Path $r)) { continue }
        $cand = Get-ChildItem $r -Directory -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending | Select-Object -First 1
        if ($cand) {
            $hit = _VivadoCheck (Join-Path $cand.FullName 'bin')
            if ($hit) { return $hit }
        }
    }

    throw ("Vivado not found. Use -VivadoBin <dir>, or copy scripts\vivado.local.example.ps1 " +
           "to scripts\vivado.local.ps1 and edit it, or set `$env:VIVADO_BIN, or put vivado.bat on PATH.")
}
