# PowerShell version of config.sh. Dot-source it: . .\config.ps1
# NOTE: keep this file ASCII-only (Windows PowerShell 5.1 reads BOM-less files as ANSI).
# Edit as needed. Serverless GPU (T4) is only in some regions: westus3, australiaeast, swedencentral.

$env:PYTHONUTF8 = '1'
$env:PYTHONIOENCODING = 'utf-8'
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }

function Get-ConfigValue($Name, $Default) {
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ($v) { return $v } else { return $Default }
}

$LOC         = Get-ConfigValue 'LOC' 'swedencentral'
$RG          = Get-ConfigValue 'RG' 'rg-aimusic-test'
$ENV_NAME    = Get-ConfigValue 'ENV_NAME' 'cae-aimusic'
$JOB         = Get-ConfigValue 'JOB' 'job-aimusic-daily'
$IDENTITY    = Get-ConfigValue 'IDENTITY' 'id-aimusic'
$VNET        = Get-ConfigValue 'VNET' 'vnet-aimusic'
$GPU_PROFILE = 'gpu-t4'
$CRON        = Get-ConfigValue 'CRON' '0 2 * * *'

# ACR/Storage names must be globally unique, so they need a suffix. No manual setup needed:
# priority: $env:SUFFIX > ..\.suffix file (shared with the bash scripts) > hash of the subscription id.
# The hash is md5(subscriptionId + "\n"), identical to what config.sh computes, so both shells agree.
$SuffixFile = Join-Path (Split-Path $PSScriptRoot -Parent) '.suffix'
$SUFFIX = $env:SUFFIX
if (-not $SUFFIX -and (Test-Path $SuffixFile)) {
    $m = Select-String -Path $SuffixFile -Pattern '^SUFFIX=(.+)$' | Select-Object -First 1
    if ($m) { $SUFFIX = $m.Matches[0].Groups[1].Value.Trim() }
}
if (-not $SUFFIX) {
    $subId = ((& az account show --query id -o tsv) | Out-String).Trim()
    if (-not $subId) { throw 'Not logged in to Azure. Run: az login' }
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $hash = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($subId + "`n"))
    $SUFFIX = (($hash | ForEach-Object { $_.ToString('x2') }) -join '').Substring(0, 6)
    [System.IO.File]::WriteAllText($SuffixFile, "SUFFIX=$SUFFIX`n", (New-Object System.Text.UTF8Encoding($false)))
}
$env:SUFFIX = $SUFFIX

$ACR = Get-ConfigValue 'ACR' "acraimusic$SUFFIX"
$SA  = Get-ConfigValue 'SA'  "saaimusic$SUFFIX"
