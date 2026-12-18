# Copy this file to scripts\vivado.local.ps1 (which is gitignored) and point it
# at your own Vivado install. Keeping machine paths out of the tracked scripts
# is what makes them reproducible on someone else's machine.
#
# The scripts resolve Vivado in this order (see vivado-env.ps1):
#   -VivadoBin  >  scripts\vivado.local.ps1  >  $env:VIVADO_BIN  >  PATH  >  common roots

$VIVADO_BIN = 'C:\Xilinx\Vivado\2026.1\bin'
