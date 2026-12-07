<#
.SYNOPSIS
  idea -> lyrics (Azure OpenAI) -> song (ACE-Step v1.5 on an Azure GPU) -> MP3 in <repo>\output\<time>-<idea>\
.EXAMPLE
  .\infra\song.ps1 "a gentle lullaby about the night"                      # 60 s song, lyrics written by the LLM
.EXAMPLE
  .\infra\song.ps1 "a calm night lullaby" -Duration 240 -Language zh     # 4 minutes, Chinese lyrics (any idea language works)
.EXAMPLE
  .\infra\song.ps1 "rainy day lofi" -Instrumental -Duration 120            # no vocals
.EXAMPLE
  .\infra\song.ps1 "bedtime song" -LyricsFile .\my-lyrics.txt -Style "acoustic guitar" -Count 3   # your own lyrics, 3 candidates
.NOTES
  Needs: Azure CLI (az login), Python 3.8+, and the one-time setup:  terraform -chdir=infra/terraform apply
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Idea = '',          # short song idea, any language
    [int]$Duration = 60,                                   # seconds, 10-600
    [string]$Lyrics = '',                                  # your own lyrics (skips the LLM lyrics); `n or \n for line breaks
    [string]$LyricsFile = '',                              # ... or read them from a UTF-8 file
    [string]$Style = '',                                   # extra English style tags, e.g. 'acoustic guitar, warm'
    [string]$Language = '',                                # en, zh, ja, ko ... (default: detected from the idea)
    [switch]$Instrumental,                                 # no vocals
    [switch]$NoLlm,                                        # do not call Azure OpenAI (needs -Lyrics/-LyricsFile or -Instrumental)
    [int]$Count = 1,                                       # candidates (different seeds) in one GPU run, 1-8
    [Nullable[int]]$Seed = $null,                          # first seed (default random; printed for reproducibility)
    [ValidateSet('turbo', 'sft')][string]$Model = 'turbo', # turbo = fast, sft = slower / more detail
    [switch]$NoLm,                                         # switch the ACE-Step LM planner off (exact caption/lyrics/BPM)
    [int]$Bpm = 0,                                         # force a tempo (default: chosen by the LM planner)
    [switch]$Lossless,                                     # download WAV instead of MP3 (much slower)
    [switch]$LyricsOnly,                                   # only write lyrics + caption, no GPU run
    [string]$Output = '',                                  # output folder (default <repo>\output\<time>-<idea>)
    [switch]$Open                                          # open the folder when done
)
. (Join-Path $PSScriptRoot '_common.ps1')
# PowerShell's current location is not the process working directory: resolve relative paths here
if ($LyricsFile) { $LyricsFile = (Resolve-Path -LiteralPath $LyricsFile).Path }
if ($Output) { $Output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Output) }
$code = Invoke-SongCli -Command 'song' -Request @{
    idea = $Idea; duration = $Duration; lyrics = $Lyrics; lyrics_file = $LyricsFile; style = $Style; language = $Language
    instrumental = [bool]$Instrumental; no_llm = [bool]$NoLlm; count = $Count; seed = $Seed; model = $Model
    no_lm = [bool]$NoLm; bpm = $Bpm; lossless = [bool]$Lossless; lyrics_only = [bool]$LyricsOnly; out = $Output; open = [bool]$Open
}
exit $code
