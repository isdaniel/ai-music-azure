# shared by generate-song.sh / fetch-song.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/config.sh"   # resolves SUFFIX automatically (see config.sh)
# Windows python needs C:/... paths, not Git Bash /c/... paths
winpath() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else echo "$1"; fi; }
