#!/usr/bin/env bash
# Download one song from the private storage:   bash infra/fetch-song.sh <blob-name> [output-file]
#   e.g.  bash infra/fetch-song.sh 2026-12-05/song-025826-turbo_lm_s7000.mp3 my-song.mp3
# (song.sh / song.ps1 already do this for the songs they generate; this is for fetching an older blob by name.)
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
PY=$(find_python) || { echo "Python 3.8+ is required (python --version)" >&2; exit 1; }
[ $# -ge 2 ] && set -- "$1" -o "$2"
exec "$PY" "$(winpath "$HERE/songcli.py")" fetch "$@"
