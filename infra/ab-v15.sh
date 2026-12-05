#!/usr/bin/env bash
# One-off A/B test of ACE-Step v1.5 variants on the serverless T4 profile (separate job: does not touch the daily job).
# Usage: bash ab-v15.sh [-v "turbo_nolm,turbo_lm,sft_nolm"] [-p "caption"] [-f lyrics.txt] [-d 60] [-s 42] [-t float32|auto] [-b BPM] [-S "42,43,44"]
# Prints the blob names of the generated songs; download them with: bash fetch-song.sh <blob> <out.wav>
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
VARIANTS="turbo_nolm,turbo_lm,sft_nolm"; DUR=60; SEED=42; LYF=""
PROMPT="soft, gentle, calm, mellow, lullaby, acoustic guitar, piano, soft male vocal, whisper, ballad, intimate, warm, slow tempo, 70 BPM"
DTYPE=float32; BPMV=""; SEEDS=""
while getopts "v:p:f:d:s:t:b:S:" o; do case $o in v) VARIANTS=$OPTARG;; p) PROMPT=$OPTARG;; f) LYF=$OPTARG;; d) DUR=$OPTARG;; s) SEED=$OPTARG;; t) DTYPE=$OPTARG;; b) BPMV=$OPTARG;; S) SEEDS=$OPTARG;; *) sed -n '2,4p' "$0"; exit 1;; esac; done
if [ -n "$LYF" ]; then LY=$(sed ':a;N;$!ba;s/\n/\\n/g' "$LYF"); else
  LY='[verse]\nSoftly the evening settles down\nQuiet lights across the town\n\n[chorus]\nRest your heart, let it be\nBreathe with me, gently, easily\n\n[verse]\nSlow the river, calm the night\nWhisper dreams in silver light\n\n[chorus]\nRest your heart, let it be\nBreathe with me, gently, easily'
fi

EXPJOB=job-aimusic-exp
ID_RES=$(az identity show -n $IDENTITY -g $RG --query id -o tsv); CID=$(az identity show -n $IDENTITY -g $RG --query clientId -o tsv)
if ! az containerapp job show -n $EXPJOB -g $RG -o none 2>/dev/null; then
  echo "creating $EXPJOB (GPU T4, 60 min timeout)"
  az containerapp job create -n $EXPJOB -g $RG --environment $ENV_NAME --workload-profile-name $GPU_PROFILE \
    --trigger-type Manual --replica-timeout 3600 --replica-retry-limit 0 --replica-completion-count 1 --parallelism 1 \
    --image $ACR.azurecr.io/$IMG_V15 --container-name generator --cpu 8 --memory 56Gi \
    --registry-server $ACR.azurecr.io --registry-identity "$ID_RES" --mi-user-assigned "$ID_RES" \
    --env-vars STORAGE_ACCOUNT=$SA CONTAINER=songs AZURE_CLIENT_ID=$CID -o none 2>&1 | grep -v WARNING || true
fi
EX=$(az containerapp job start -n $EXPJOB -g $RG --image $ACR.azurecr.io/$IMG_V15 --container-name generator --cpu 8 --memory 56Gi \
  --env-vars "PROMPT=$PROMPT" "LYRICS=$LY" "SEED=$SEED" "DURATION_SEC=$DUR" "V15_VARIANTS=$VARIANTS" "V15_DTYPE=$DTYPE" "BPM=$BPMV" "V15_SEEDS=$SEEDS" STORAGE_ACCOUNT=$SA CONTAINER=songs AZURE_CLIENT_ID=$CID \
  --query name -o tsv 2>&1 | tail -1)
echo "execution: $EX  (GPU node start + image pull take ~6 min before the container runs; allow 15-25 min)"; echo "$EX" > "$HERE/../.exp_exec"
for i in $(seq 1 130); do
  st=$(az containerapp job execution show -n $EXPJOB -g $RG --job-execution-name "$EX" --query properties.status -o tsv 2>/dev/null || true)
  echo "$(date +%T) $st"; case "$st" in Succeeded|Failed|Stopped|Degraded) break;; esac; sleep 30
done
echo "final status: $st"
az extension add -n log-analytics -y -o none 2>/dev/null || true
WS=$(az containerapp env show -n $ENV_NAME -g $RG --query properties.appLogsConfiguration.logAnalyticsConfiguration.customerId -o tsv)
sleep 60   # log ingestion delay
az monitor log-analytics query -w $WS -o tsv --analytics-query "ContainerAppConsoleLogs_CL | where ContainerGroupName_s startswith '$EX' | where Log_s has_any ('uploaded','VARIANT_','DIT_INIT_FAILED','SUMMARY','META[','cuda=','DiT init','LM init','Error','Traceback') | order by TimeGenerated asc | project Log_s" 2>/dev/null | cut -c1-600
