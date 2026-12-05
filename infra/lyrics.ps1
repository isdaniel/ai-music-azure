<#
.SYNOPSIS
  idea -> lyrics + style caption (Azure OpenAI). No GPU, takes ~20 s. Edit the file, then feed it to song.ps1 -LyricsFile.
.EXAMPLE
  .\infra\lyrics.ps1 "a gentle lullaby about the night" -Duration 240
.EXAMPLE
  .\infra\lyrics.ps1 "a calm night lullaby" -Language zh -Output .\my-song   # writes my-song\lyrics.txt, caption.txt, brief.json
  .\infra\song.ps1 "night lullaby" -LyricsFile .\my-song\lyrics.txt -Style (Get-Content .\my-song\caption.txt -Raw).Trim()
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Idea = '',
    [int]$Duration = 60,
    [string]$Lyrics = '',
    [string]$LyricsFile = '',
    [string]$Style = '',
    [string]$Language = '',
    [switch]$Instrumental,
    [switch]$NoLlm,
    [string]$Output = ''
)
. (Join-Path $PSScriptRoot '_common.ps1')
if ($LyricsFile) { $LyricsFile = (Resolve-Path -LiteralPath $LyricsFile).Path }
if ($Output) { $Output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Output) }
$code = Invoke-SongCli -Command 'lyrics' -Request @{
    idea = $Idea; duration = $Duration; lyrics = $Lyrics; lyrics_file = $LyricsFile; style = $Style; language = $Language
    instrumental = [bool]$Instrumental; no_llm = [bool]$NoLlm; out = $Output
}
exit $code
