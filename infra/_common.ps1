# Shared helpers for the PowerShell scripts (ASCII only).
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'config.ps1')

# Run az; throw if it fails; return stdout lines only (stderr such as WARNING/spinner is dropped on success).
function Invoke-Az {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $all = & az @args 2>&1; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $prev }
    $stdout = @($all | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    $stderr = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    if ($code -ne 0) {
        throw ("az " + ($args -join ' ') + " failed (exit $code):`n" + ($stderr -join "`n") + "`n" + ($stdout -join "`n"))
    }
    return $stdout
}

# Same as Invoke-Az but returns one trimmed string (for -o tsv single values).
function Get-AzValue {
    return ((Invoke-Az @args) -join "`n").Trim()
}

# True if the az command succeeds (use for "does this resource exist?" checks).
function Test-Az {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & az @args 2>$null | Out-Null; return ($LASTEXITCODE -eq 0) } finally { $ErrorActionPreference = $prev }
}

# Poll a Container Apps job execution until it finishes. Returns Succeeded/Failed/Stopped/Degraded/Timeout.
function Wait-JobExecution {
    param([string]$JobName, [string]$Exec, [int]$TimeoutSec = 2700, [int]$IntervalSec = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $st = ''
        try { $st = Get-AzValue containerapp job execution show -n $JobName -g $RG --job-execution-name $Exec --query properties.status -o tsv }
        catch { $st = '(transient error, retrying)' }   # az occasionally resets the connection
        Write-Host ("{0} {1}" -f (Get-Date -Format 'HH:mm:ss'), $st)
        if ($st -in 'Succeeded', 'Failed', 'Stopped', 'Degraded') { return $st }
        Start-Sleep -Seconds $IntervalSec
    }
    return 'Timeout'
}

# Python 3.8+ for songcli.py. Returns @(exe, extra-args...).
function Find-Python {
    foreach ($c in 'python', 'python3', 'py') {
        $cmd = Get-Command $c -ErrorAction SilentlyContinue
        if (-not $cmd) { continue }
        $pre = @(); if ($c -eq 'py') { $pre = @('-3') }
        try {
            $null = & $cmd.Source @pre -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' 2>$null
            if ($LASTEXITCODE -eq 0) { return , (@($cmd.Source) + $pre) }
        } catch { }
    }
    throw 'Python 3.8+ is required (python --version). Install it from https://www.python.org/downloads/'
}

# Run songcli.py with the Azure resource names as environment variables, restored afterwards
# (so they do not linger in your PowerShell session). All options travel in a UTF-8 JSON file: quotes and Chinese text are safe.
function Invoke-SongCli {
    param([string]$Command, [hashtable]$Request, [switch]$NoNames)
    $py = Find-Python
    $names = [ordered]@{ RG = $RG; ENV_NAME = $ENV_NAME; IDENTITY = $IDENTITY; ACR = $ACR; SA = $SA; GEN_JOB = $GEN_JOB
                         FETCH_JOB = $FETCH_JOB; IMG_V15 = $IMG_V15; IMG_BASE = $IMG_BASE }
    $saved = @{}
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        [System.IO.File]::WriteAllText($tmp, ($Request | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        foreach ($k in @($names.Keys)) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, [string]$names[$k]) }
        $script = Join-Path $PSScriptRoot 'songcli.py'
        $argList = @($py | Select-Object -Skip 1) + @($script, $Command, '--request', $tmp)
        $ErrorActionPreference = 'Continue'   # python's own error text goes to stderr; do not let PowerShell turn it into an exception
        & $py[0] @argList | Out-Host           # Out-Host: stream live instead of becoming the function's return value
        return $LASTEXITCODE
    } finally {
        foreach ($k in @($saved.Keys)) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
        Remove-Item -Force -ErrorAction SilentlyContinue $tmp
    }
}
