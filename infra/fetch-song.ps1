# Download one song from the private storage:   .\infra\fetch-song.ps1 <blob-name> [output-file]
#   e.g.  .\infra\fetch-song.ps1 2026-12-05/song-025826-turbo_lm_s7000.mp3 .\my-song.mp3
# (song.ps1 already does this for the songs it generates; this is for fetching an older blob by name.)
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$Blob,
    [Parameter(Position = 1)][string]$Output = ''
)
. (Join-Path $PSScriptRoot '_common.ps1')
if ($Output) { $Output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Output) }
$code = Invoke-SongCli -Command 'fetch' -Request @{ blob = $Blob; out = $Output }
exit $code
