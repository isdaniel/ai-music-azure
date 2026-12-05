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

# ACR and the Storage account have PUBLIC DNS names, so Azure requires them to be globally unique and they carry a suffix.
# Every other resource is unique only inside the resource group. No manual setup and no state file: each name is
#   1. an explicit override: the ACR / SA environment variable (or SUFFIX to set both: <prefix><SUFFIX>)
#   2. else an EXISTING resource in $RG whose name starts with the prefix -> reused (works for any suffix, even legacy ones)
#   3. else (a NEW deployment) <prefix> + first 6 hex chars of md5(subscriptionId + "\n"), identical to config.sh.
$ACR_PREFIX = Get-ConfigValue 'ACR_PREFIX' 'acraimusic'
$SA_PREFIX  = Get-ConfigValue 'SA_PREFIX' 'saaimusic'

# Run az quietly; never throws (a missing resource group or no login is an expected case here). Returns stdout lines.
function Find-AzFirst {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & az @args 2>$null } finally { $ErrorActionPreference = $prev }
    if ($LASTEXITCODE -ne 0 -or -not $out) { return '' }
    return (@($out) | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -First 1)
}

function Get-SubscriptionHash {
    $subId = Find-AzFirst account show --query id -o tsv
    if (-not $subId) { throw 'config.ps1: not logged in to Azure. Run: az login' }
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $hash = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($subId + "`n"))
    return ((($hash | ForEach-Object { $_.ToString('x2') }) -join '').Substring(0, 6))
}

# NOTE: the queries contain a space after the comma on purpose: Windows PowerShell 5.1 only wraps an argument in quotes
# when it has whitespace, and an unquoted ')' breaks az.cmd.
$ACR = Get-ConfigValue 'ACR' ''
if (-not $ACR) {
    if ($env:SUFFIX) { $ACR = "$ACR_PREFIX$($env:SUFFIX)" }
    else {
        $ACR = Find-AzFirst acr list -g $RG --query "[?starts_with(name, '$ACR_PREFIX')].name" -o tsv
        if (-not $ACR) { $ACR = "$ACR_PREFIX$(Get-SubscriptionHash)" }
    }
}
$SA = Get-ConfigValue 'SA' ''
if (-not $SA) {
    if ($env:SUFFIX) { $SA = "$SA_PREFIX$($env:SUFFIX)" }
    else {
        $SA = Find-AzFirst storage account list -g $RG --query "[?starts_with(name, '$SA_PREFIX')].name" -o tsv
        if (-not $SA) { $SA = "$SA_PREFIX$(Get-SubscriptionHash)" }
    }
}

# Jobs and images live here so the scripts and deploy never disagree.
$GEN_JOB    = Get-ConfigValue 'GEN_JOB' 'job-aimusic-gen'        # ACE-Step v1.5 song generator (GPU)
$FETCH_JOB  = Get-ConfigValue 'FETCH_JOB' 'job-aimusic-fetch'    # one-off helper: reads a private blob and prints it to the log
$IMG_V15    = Get-ConfigValue 'IMG_V15' 'aimusic-v15:v5'         # app\Dockerfile.v15   (generate_v15.py)
$IMG_BASE   = Get-ConfigValue 'IMG_BASE' 'aimusic:v5'            # app\Dockerfile       (fetch.py + legacy MusicGen daily job)
$IMG_VOCAL  = Get-ConfigValue 'IMG_VOCAL' 'aimusic-vocal:v1'     # app\Dockerfile.vocal (legacy ACE-Step v1, only with -Legacy)
