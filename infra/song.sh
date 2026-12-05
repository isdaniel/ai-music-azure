#!/usr/bin/env bash
# idea -> lyrics (Azure OpenAI) -> song (ACE-Step v1.5 on an Azure GPU) -> MP3 in <repo>/output/<time>-<idea>/
#
#   bash infra/song.sh "a gentle lullaby about the night"                 # 60 s song, lyrics written by the LLM
#   bash infra/song.sh "一首關於夜晚的輕柔搖籃曲" -d 240                     # 4 minutes, Chinese lyrics
#   bash infra/song.sh "rainy day lofi" --instrumental -d 120             # no vocals
#   bash infra/song.sh "bedtime song" -f my-lyrics.txt -s "acoustic guitar" -n 3   # your own lyrics, 3 candidates
#   bash infra/song.sh -h                                                  # all options
case " $* " in *" -h "*|*" --help "*) NO_CONFIG=1;; esac        # help needs no Azure lookups
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
PY=$(find_python) || { echo "Python 3.8+ is required (python --version)" >&2; exit 1; }
exec "$PY" "$(winpath "$HERE/songcli.py")" song "$@"
