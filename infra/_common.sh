# shared helpers for the bash scripts
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Resolves the Azure resource names (see config.sh). lyrics.sh sets NO_CONFIG=1: it only needs `az login`, not the resources.
[ -n "${NO_CONFIG:-}" ] || source "$HERE/config.sh"
# Windows python needs C:/... paths, not Git Bash /c/... paths
winpath() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else echo "$1"; fi; }
# Python 3.8+ for songcli.py. A fresh Windows 'python' can be the Microsoft Store stub, so check that it really runs.
find_python() {
  local c
  for c in python3 python; do
    if command -v "$c" >/dev/null 2>&1 && "$c" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
      echo "$c"; return 0
    fi
  done
  return 1
}
