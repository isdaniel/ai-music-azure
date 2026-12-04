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
