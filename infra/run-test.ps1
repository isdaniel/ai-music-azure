# Trigger the daily job once now (uses the default prompt in job.template.yaml).
. (Join-Path $PSScriptRoot '_common.ps1')
$ex = Get-AzValue containerapp job start -n $JOB -g $RG --query name -o tsv
Write-Host "started: $ex"
Write-Host "Check status: az containerapp job execution list -n $JOB -g $RG -o table"
Write-Host "Output is in the private storage account; use .\fetch-song.ps1 <blob-name> to download."
