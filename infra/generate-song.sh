#!/usr/bin/env bash
# Generate a song from a prompt, then download it.
# Usage:
#   bash generate-song.sh -m vocal -p "energetic rock, male vocal, 150 BPM" -l "[verse]\nline1\n[chorus]\nline2" -d 60
#   bash generate-song.sh -m vocal -p "city pop, female vocal" -f lyrics.txt
#   bash generate-song.sh -m instrumental -p "calm lofi piano, rainy night" -d 30
# Options: -m vocal|instrumental (default instrumental)  -p prompt (style description, required)
#          -l lyrics text (use \n for newline)  -f lyrics file  -d seconds (default 30)  -s seed (vocal)
#          -o output.wav (default output/<blob>)  -n (generate only, do not download)
source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"
MODE=instrumental; PROMPT=""; LY=""; DUR=30; SEED=42; OUT=""; FETCH=1
while getopts "m:p:l:f:d:s:o:n" o; do case $o in
  m) MODE=$OPTARG;; p) PROMPT=$OPTARG;; l) LY=$OPTARG;; d) DUR=$OPTARG;; s) SEED=$OPTARG;; o) OUT=$OPTARG;; n) FETCH=0;;
  f) LY=$(sed ':a;N;$!ba;s/\n/\n/g' "$OPTARG");; *) sed -n '2,11p' "$0"; exit 1;; esac; done
[ -n "$PROMPT" ] || { echo "-p prompt is required"; sed -n '2,11p' "$0"; exit 1; }
case $MODE in vocal) IMG=aimusic-vocal:v1;; instrumental) IMG=aimusic:v4;; *) echo "-m must be vocal|instrumental"; exit 1;; esac
CID=$(az identity show -n $IDENTITY -g $RG --query clientId -o tsv)
echo "mode=$MODE duration=${DUR}s image=$IMG"
EX=$(az containerapp job start -n $JOB -g $RG --image $ACR.azurecr.io/$IMG --container-name generator --cpu 8 --memory 56Gi \
  --env-vars "MODE=$MODE" "PROMPT=$PROMPT" "LYRICS=$LY" "SEED=$SEED" "DURATION_SEC=$DUR" STORAGE_ACCOUNT=$SA CONTAINER=songs AZURE_CLIENT_ID=$CID \
  --query name -o tsv 2>&1 | tail -1); echo "execution: $EX (GPU cold start + generation takes ~4-8 min)"
for i in $(seq 1 90); do
  st=$(az containerapp job execution show -n $JOB -g $RG --job-execution-name "$EX" --query properties.status -o tsv 2>/dev/null || true)
  echo "$(date +%T) $st"; case "$st" in Succeeded) break;; Failed|Stopped|Degraded) echo "generation $st (see README troubleshooting)"; exit 1;; esac; sleep 30
done
BLOB=""
for i in $(seq 1 10); do
  BLOB=$(az containerapp job logs show -n $JOB -g $RG --execution "$EX" --container generator --format json 2>/dev/null | grep -a -o 'uploaded [^ "\]*' | head -1 | cut -d' ' -f2 || true)
  [ -n "$BLOB" ] && break; sleep 15
done
[ -n "$BLOB" ] || { echo "generated, but could not read blob name from logs; check Log Analytics"; exit 1; }
echo "BLOB: $BLOB"
[ $FETCH -eq 1 ] && bash "$HERE/fetch-song.sh" "$BLOB" ${OUT:+"$OUT"}
