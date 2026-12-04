# Generate a song from a prompt, then download it.
# Usage:
#   .\generate-song.ps1 -Mode vocal -Prompt "energetic rock, male vocal, 150 BPM" -Lyrics "[verse]\nline1\n\n[chorus]\nline2" -Duration 60
#   .\generate-song.ps1 -Mode vocal -Prompt "city pop, female vocal" -LyricsFile .\lyrics.txt
#   .\generate-song.ps1 -Mode instrumental -Prompt "calm lofi piano, rainy night" -Duration 30
# Parameters:
#   -Mode vocal|instrumental (default instrumental)   -Prompt style description (required)
#   -Lyrics text (use \n for newline)  -LyricsFile path   -Duration seconds (default 30)   -Seed (vocal, default 42)
#   -Output path.wav (default output\<blob name>)   -NoFetch (generate only, do not download)
[CmdletBinding()]
param(
    [ValidateSet('vocal', 'instrumental')][string]$Mode = 'instrumental',
    [Parameter(Mandatory = $true)][string]$Prompt,
    [string]$Lyrics = '',
    [string]$LyricsFile = '',
    [int]$Duration = 30,
    [int]$Seed = 42,
    [string]$Output = '',
    [switch]$NoFetch
)
. (Join-Path $PSScriptRoot '_common.ps1')

if ($LyricsFile) { $Lyrics = Get-Content -Raw -Encoding UTF8 -Path $LyricsFile }
# real line breaks -> literal \n (the container converts it back)
$Lyrics = ($Lyrics.Trim() -replace '\r?\n', '\n')

$img = if ($Mode -eq 'vocal') { 'aimusic-vocal:v1' } else { 'aimusic:v4' }
$cid = Get-AzValue identity show -n $IDENTITY -g $RG --query clientId -o tsv
Write-Host "mode=$Mode duration=${Duration}s image=$img"
$ex = Get-AzValue containerapp job start -n $JOB -g $RG --image "$ACR.azurecr.io/$img" --container-name generator --cpu 8 --memory 56Gi `
    --env-vars "MODE=$Mode" "PROMPT=$Prompt" "LYRICS=$Lyrics" "SEED=$Seed" "DURATION_SEC=$Duration" "STORAGE_ACCOUNT=$SA" CONTAINER=songs "AZURE_CLIENT_ID=$cid" `
    --query name -o tsv
Write-Host "execution: $ex (GPU cold start + generation takes ~4-8 min)"
$st = Wait-JobExecution -JobName $JOB -Exec $ex -TimeoutSec 2700 -IntervalSec 30
if ($st -ne 'Succeeded') { throw "generation $st (see README troubleshooting)" }

$blob = ''
for ($i = 0; $i -lt 10 -and -not $blob; $i++) {
    try {
        $logs = (Invoke-Az containerapp job logs show -n $JOB -g $RG --execution $ex --container generator --format json) -join "`n"
        if ($logs -match 'uploaded ([^ "\\]+)') { $blob = $Matches[1] }
    } catch { }
    if (-not $blob) { Start-Sleep -Seconds 15 }
}
if (-not $blob) { throw 'generated, but could not read blob name from logs; check Log Analytics' }
Write-Host "BLOB: $blob"
if (-not $NoFetch) {
    $fetchArgs = @{ Blob = $blob }
    if ($Output) { $fetchArgs.Output = $Output }
    & (Join-Path $PSScriptRoot 'fetch-song.ps1') @fetchArgs
}
