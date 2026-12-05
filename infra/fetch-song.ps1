# Download a generated song to your PC (Storage is private, so a one-off job inside the VNet reads it and prints it to the logs).
# Usage:  .\fetch-song.ps1 2026-12-03/vocal-080339.wav
#         .\fetch-song.ps1 2026-12-03/vocal-080339.wav C:\temp\mysong.wav
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$Blob,
    [Parameter(Position = 1)][string]$Output = ''
)
. (Join-Path $PSScriptRoot '_common.ps1')

if (-not $Output) { $Output = Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) 'output') (Split-Path $Blob -Leaf) }
$Output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Output)
New-Item -ItemType Directory -Force -Path (Split-Path $Output -Parent) | Out-Null

# Rebuild the WAV from the base64 chunks in the logs and verify SHA256. Returns 'ok' | 'wait' | 'bad'.
function Save-WavFromLogs($Rows, [string]$OutPath) {
    $hdr = $null; $chunks = @{}
    foreach ($r in $Rows) {
        $l = [string]$r.Log_s
        if ($l -match '^B64BEGIN (\S+) (\d+)') { $hdr = @{ sha = $Matches[1]; len = [int]$Matches[2] } }
        elseif ($l -match '^B64:(\d{5}):(.*)$') { $chunks[[int]$Matches[1]] = $Matches[2] }
    }
    if (-not $hdr) { Write-Host 'waiting: header not in logs yet'; return 'wait' }
    $need = [int][math]::Ceiling($hdr.len / 3000.0)
    if ($chunks.Count -ne $need) { Write-Host "waiting: $($chunks.Count)/$need chunks"; return 'wait' }
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $need; $i++) { [void]$sb.Append($chunks[$i]) }
    $bytes = [Convert]::FromBase64String($sb.ToString())
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $got = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLower()
    if ($got -ne $hdr.sha) { Write-Host 'checksum mismatch'; return 'bad' }
    [System.IO.File]::WriteAllBytes($OutPath, $bytes)
    Write-Host "saved $OutPath ($($bytes.Length) bytes, sha256 ok)"
    return 'ok'
}

$fjob = 'job-aimusic-fetch'
$idRes = Get-AzValue identity show -n $IDENTITY -g $RG --query id -o tsv
$cid = Get-AzValue identity show -n $IDENTITY -g $RG --query clientId -o tsv
if (-not (Test-Az containerapp job show -n $fjob -g $RG -o none)) {
    Invoke-Az containerapp job create -n $fjob -g $RG --environment $ENV_NAME --workload-profile-name Consumption `
        --trigger-type Manual --replica-timeout 900 --replica-retry-limit 0 --replica-completion-count 1 --parallelism 1 `
        --image "$ACR.azurecr.io/$IMG_BASE" --cpu 1 --memory 2Gi `
        --registry-server "$ACR.azurecr.io" --registry-identity $idRes --mi-user-assigned $idRes `
        --command python --args fetch.py $Blob --env-vars "STORAGE_ACCOUNT=$SA" CONTAINER=songs "AZURE_CLIENT_ID=$cid" -o none | Out-Null
} else {
    Invoke-Az containerapp job update -n $fjob -g $RG --image "$ACR.azurecr.io/$IMG_BASE" --command python --args fetch.py $Blob -o none | Out-Null
}
$ex = Get-AzValue containerapp job start -n $fjob -g $RG --query name -o tsv
Write-Host "fetch execution: $ex"
$st = Wait-JobExecution -JobName $fjob -Exec $ex -TimeoutSec 900 -IntervalSec 20
if ($st -ne 'Succeeded') { throw "fetch job $st" }

Test-Az extension add -n log-analytics -y -o none | Out-Null
$ws = Get-AzValue containerapp env show -n $ENV_NAME -g $RG --query properties.appLogsConfiguration.logAnalyticsConfiguration.customerId -o tsv
$q = "ContainerAppConsoleLogs_CL | where ContainerGroupName_s startswith '$ex' | where Log_s startswith 'B64' | project Log_s"
for ($i = 0; $i -lt 30; $i++) {
    $json = (Invoke-Az monitor log-analytics query -w $ws --analytics-query $q -o json) -join "`n"
    # Windows PowerShell 5.1 returns a JSON array as ONE object; enumerate it explicitly (harmless on PowerShell 7).
    $rows = @(); if ($json.Trim()) { $parsed = $json | ConvertFrom-Json; $rows = @($parsed | ForEach-Object { $_ }) }
    $res = Save-WavFromLogs $rows $Output
    if ($res -eq 'ok') { return }
    if ($res -eq 'bad') { throw 'checksum mismatch' }
    Start-Sleep -Seconds 30   # Log Analytics ingestion can lag by a few minutes
}
throw 'timed out waiting for logs'
