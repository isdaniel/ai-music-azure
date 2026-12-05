#!/usr/bin/env bash
# idea -> lyrics + style caption (Azure OpenAI). No GPU, takes ~20 s. Edit the file, then feed it to song.sh --lyrics-file.
#
#   bash infra/lyrics.sh "a gentle lullaby about the night" -d 240
#   bash infra/lyrics.sh "一首關於夜晚的輕柔搖籃曲" -o my-song          # writes my-song/lyrics.txt, caption.txt, brief.json
#   bash infra/song.sh  "night lullaby" -f my-song/lyrics.txt -s "$(cat my-song/caption.txt)"
NO_CONFIG=1                                                       # only needs `az login`, not the Azure resources
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
PY=$(find_python) || { echo "Python 3.8+ is required (python --version)" >&2; exit 1; }
exec "$PY" "$(winpath "$HERE/songcli.py")" lyrics "$@"
