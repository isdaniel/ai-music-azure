#!/usr/bin/env bash
# Trigger the job once now and show results.
set -euo pipefail
cd "$(dirname "$0")"; source ./config.sh
az containerapp job start -n $JOB -g $RG --query name -o tsv
echo "Check status: az containerapp job execution list -n $JOB -g $RG -o table"
echo "List output:  az storage blob list --account-name $SA -c songs --auth-mode login -o table"
