#!/usr/bin/env bash
# Download a generated song to your PC (Storage is private, so we read it via a one-off job in the VNet).
# Usage: bash fetch-song.sh <blob-name> [output.wav]      e.g. bash fetch-song.sh 2026-12-03/vocal-080339.wav
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
BLOB="${1:?usage: fetch-song.sh <blob-name> [output.wav]}"
OUT="${2:-$HERE/../output/$(basename "$BLOB")}"; mkdir -p "$(dirname "$OUT")"
FJOB=job-aimusic-fetch
ID_RES=$(az identity show -n $IDENTITY -g $RG --query id -o tsv); CID=$(az identity show -n $IDENTITY -g $RG --query clientId -o tsv)
if ! az containerapp job show -n $FJOB -g $RG -o none 2>/dev/null; then
  az containerapp job create -n $FJOB -g $RG --environment $ENV_NAME --workload-profile-name Consumption \
    --trigger-type Manual --replica-timeout 900 --replica-retry-limit 0 --replica-completion-count 1 --parallelism 1 \
    --image $ACR.azurecr.io/$IMG_BASE --cpu 1 --memory 2Gi \
    --registry-server $ACR.azurecr.io --registry-identity "$ID_RES" --mi-user-assigned "$ID_RES" \
    --command python --args "fetch.py" "$BLOB" --env-vars STORAGE_ACCOUNT=$SA CONTAINER=songs AZURE_CLIENT_ID=$CID -o none 2>&1 | grep -v WARNING || true
else
  az containerapp job update -n $FJOB -g $RG --image $ACR.azurecr.io/$IMG_BASE --command python --args "fetch.py" "$BLOB" -o none 2>&1 | grep -v WARNING || true
fi
EX=$(az containerapp job start -n $FJOB -g $RG --query name -o tsv 2>&1 | tail -1); echo "fetch execution: $EX"
for i in $(seq 1 40); do
  st=$(az containerapp job execution show -n $FJOB -g $RG --job-execution-name "$EX" --query properties.status -o tsv 2>/dev/null || true)
  echo "$(date +%T) $st"; case "$st" in Succeeded) break;; Failed|Stopped|Degraded) echo "fetch job $st"; exit 1;; esac; sleep 20
done
az extension add -n log-analytics -y -o none 2>/dev/null || true
WS=$(az containerapp env show -n $ENV_NAME -g $RG --query properties.appLogsConfiguration.logAnalyticsConfiguration.customerId -o tsv)
ROWS="$(mktemp).json"
for i in $(seq 1 30); do
  az monitor log-analytics query -w $WS --analytics-query "ContainerAppConsoleLogs_CL | where ContainerGroupName_s startswith '$EX' | where Log_s startswith 'B64' | project Log_s" -o json 2>/dev/null > "$ROWS"
  rc=0; python -I "$(winpath "$HERE/assemble_wav.py")" "$(winpath "$ROWS")" "$(winpath "$OUT")" || rc=$?
  [ $rc -eq 0 ] && { rm -f "$ROWS"; exit 0; }
  [ $rc -eq 3 ] && exit 3
  sleep 30
done
echo "timed out waiting for logs"; exit 1
