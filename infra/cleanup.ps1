# Delete the whole resource group (everything this project created). Asks for confirmation unless -Force.
[CmdletBinding()]
param([switch]$Force)
. (Join-Path $PSScriptRoot '_common.ps1')
if (-not $Force) {
    $a = Read-Host "Delete resource group '$RG' and EVERYTHING in it? Type the group name to confirm"
    if ($a -ne $RG) { Write-Host 'cancelled'; return }
}
Invoke-Az group delete -n $RG --yes --no-wait | Out-Null
Write-Host "deletion of $RG started (runs in the background)"
