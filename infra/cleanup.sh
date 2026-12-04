#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"; source ./config.sh
az group delete -n $RG --yes --no-wait
