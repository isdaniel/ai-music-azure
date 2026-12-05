#!/usr/bin/env bash
# One-time setup (safe to re-run): resource group, VNet, ACR, private Storage, identity, Container Apps environment (serverless GPU),
# the two images, the GPU song job and the download-helper job. Ends with a test of the lyrics LLM.
# Usage:  bash infra/deploy.sh [--legacy] [--rebuild]
#   --legacy    also build the old v1 vocal image and (re)create the daily MusicGen schedule job (MusicGen weights are non-commercial)
#   --rebuild   rebuild images even if their tag already exists in ACR (needed after you change app/*.py or bump IMG_* in config)
# Resource names are resolved by config.sh (existing resources are reused; a new deployment gets a name derived from the subscription).
set -euo pipefail
cd "$(dirname "$0")"; source ./config.sh
LEGACY=0; REBUILD=0
for arg in "$@"; do case "$arg" in --legacy) LEGACY=1;; --rebuild) REBUILD=1;; *) echo "unknown option $arg"; exit 1;; esac; done
VNET=${VNET:-vnet-aimusic}
step() { echo; echo "== $*"; }

step "providers"
az extension add --name containerapp --upgrade -y -o none 2>/dev/null || true
for p in Microsoft.App Microsoft.OperationalInsights Microsoft.ContainerRegistry Microsoft.Storage Microsoft.Network; do az provider register -n $p --wait; done

step "resource group $RG ($LOC), ACR $ACR, Storage $SA"
az group create -n $RG -l $LOC -o none

# --- Network ---
if ! az network vnet show -n $VNET -g $RG -o none 2>/dev/null; then
  az network vnet create -n $VNET -g $RG -l $LOC --address-prefixes 10.0.0.0/16 --subnet-name snet-cae --subnet-prefixes 10.0.0.0/23 -o none
  az network vnet subnet update -n snet-cae --vnet-name $VNET -g $RG --delegations Microsoft.App/environments -o none
  az network vnet subnet create -n snet-pe --vnet-name $VNET -g $RG --address-prefixes 10.0.2.0/27 -o none
fi

# --- ACR / Storage ---
az acr create -n $ACR -g $RG --sku Basic -o none
az storage account create -n $SA -g $RG -l $LOC --sku Standard_LRS --allow-blob-public-access false -o none
# management-plane container creation (works even when public access is disabled by policy)
az storage container-rm create --storage-account $SA -g $RG -n songs -o none

SA_ID=$(az storage account show -n $SA -g $RG --query id -o tsv)
if ! az network private-dns zone show -g $RG -n privatelink.blob.core.windows.net -o none 2>/dev/null; then
  az network private-endpoint create -n pe-$SA -g $RG -l $LOC --vnet-name $VNET --subnet snet-pe \
    --private-connection-resource-id "$SA_ID" --group-id blob --connection-name pec-$SA -o none
  az network private-dns zone create -g $RG -n privatelink.blob.core.windows.net -o none
  az network private-dns link vnet create -g $RG -n link-$VNET -z privatelink.blob.core.windows.net -v $VNET -e false -o none
  az network private-endpoint dns-zone-group create -g $RG --endpoint-name pe-$SA -n default \
    --private-dns-zone privatelink.blob.core.windows.net --zone-name blob -o none
fi

# --- Identity + roles ---
step "managed identity $IDENTITY + roles"
NEW_ID=0; az identity show -n $IDENTITY -g $RG -o none 2>/dev/null || NEW_ID=1
az identity create -n $IDENTITY -g $RG -o none
ID_RES=$(az identity show -n $IDENTITY -g $RG --query id -o tsv)
ID_PRINCIPAL=$(az identity show -n $IDENTITY -g $RG --query principalId -o tsv)
ID_CLIENT=$(az identity show -n $IDENTITY -g $RG --query clientId -o tsv)
az role assignment create --assignee-object-id $ID_PRINCIPAL --assignee-principal-type ServicePrincipal \
  --role AcrPull --scope "$(az acr show -n $ACR --query id -o tsv)" -o none
az role assignment create --assignee-object-id $ID_PRINCIPAL --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Contributor" --scope "$SA_ID" -o none

# --- Images: queue the ACR builds now (they run in parallel with the environment creation below) ---
# -f is resolved relative to the current directory, so build from ../app. `az acr build --no-wait` returns before the build ends.
queue_build() {  # $1=tag  $2=dockerfile  -> prints the ACR run id (nothing if the image already exists)
  if [ $REBUILD -eq 0 ] && az acr repository show -n $ACR --image "$1" -o none 2>/dev/null; then
    echo "image $1 already exists - skipping the build (use --rebuild to force)" >&2; return 0
  fi
  echo "queue build $1 ($2)" >&2
  (cd ../app && az acr build -r $ACR -t "$1" -f "$2" --no-logs --no-wait . -o none) >&2
  sleep 5
  az acr task list-runs -r $ACR --top 1 --query "[0].runId" -o tsv
}
wait_build() {  # $1=run id
  for i in $(seq 1 120); do
    st=$(az acr task show-run -r $ACR --run-id "$1" --query status -o tsv 2>/dev/null || true)
    echo "  build $1: $st"
    case "$st" in Succeeded) return 0;; Failed|Canceled|Error|Timeout) echo "ACR build $1 $st (see: az acr task logs -r $ACR --run-id $1)"; return 1;; esac
    sleep 30
  done
  echo "ACR build $1 timed out"; return 1
}
# Builds sometimes fail for reasons outside our code (Docker Hub token timeouts are common), so a failed build is retried twice.
B_ID=(); B_TAG=(); B_FILE=()
add_build() { B_ID+=("$(queue_build "$1" "$2")"); B_TAG+=("$1"); B_FILE+=("$2"); }
wait_build_retry() {  # $1 = index into the B_* arrays
  local i=$1 attempt=1
  while :; do
    [ -n "${B_ID[$i]}" ] || return 0                       # nothing was queued (image already existed)
    if wait_build "${B_ID[$i]}"; then return 0; fi
    if [ $attempt -ge 3 ]; then echo "giving up on ${B_TAG[$i]} after $attempt attempts"; return 1; fi
    attempt=$((attempt + 1))
    echo "retrying ${B_TAG[$i]} (attempt $attempt/3): a transient registry error is common"
    B_ID[$i]=$(REBUILD=1 queue_build "${B_TAG[$i]}" "${B_FILE[$i]}")
  done
}
step "images (built in ACR, no local docker)"
add_build "$IMG_BASE" Dockerfile
add_build "$IMG_V15" Dockerfile.v15
if [ $LEGACY -eq 1 ]; then add_build "$IMG_VOCAL" Dockerfile.vocal; fi

# --- Container Apps environment (VNet-integrated, serverless GPU) ---
step "container apps environment $ENV_NAME (first time: several minutes)"
SUBNET_ID=$(az network vnet subnet show -n snet-cae --vnet-name $VNET -g $RG --query id -o tsv)
if ! az containerapp env show -n $ENV_NAME -g $RG -o none 2>/dev/null; then
  az containerapp env create -n $ENV_NAME -g $RG -l $LOC --enable-workload-profiles \
    --infrastructure-subnet-resource-id "$SUBNET_ID" --internal-only true -o none
fi
if [ "$(az containerapp env workload-profile list -n $ENV_NAME -g $RG --query "[?name=='$GPU_PROFILE'] | length(@)" -o tsv)" != "1" ]; then
  az containerapp env workload-profile add -n $ENV_NAME -g $RG --workload-profile-name $GPU_PROFILE \
    --workload-profile-type Consumption-GPU-NC8as-T4 -o none
fi

step "waiting for the image builds"
for i in "${!B_ID[@]}"; do wait_build_retry "$i"; done
if [ $NEW_ID -eq 1 ]; then echo "waiting 60 s for role assignments to propagate"; sleep 60; fi

# --- Jobs ---
step "job $GEN_JOB (GPU song generator)"
if az containerapp job show -n $GEN_JOB -g $RG -o none 2>/dev/null; then
  az containerapp job update -n $GEN_JOB -g $RG --container-name generator --image $ACR.azurecr.io/$IMG_V15 --cpu 8 --memory 56Gi -o none
else
  az containerapp job create -n $GEN_JOB -g $RG --environment $ENV_NAME --workload-profile-name $GPU_PROFILE \
    --trigger-type Manual --replica-timeout 3600 --replica-retry-limit 0 --replica-completion-count 1 --parallelism 1 \
    --image $ACR.azurecr.io/$IMG_V15 --container-name generator --cpu 8 --memory 56Gi \
    --registry-server $ACR.azurecr.io --registry-identity "$ID_RES" --mi-user-assigned "$ID_RES" \
    --env-vars STORAGE_ACCOUNT=$SA CONTAINER=songs AZURE_CLIENT_ID=$ID_CLIENT -o none
fi

step "job $FETCH_JOB (downloads a song from the private storage)"
if az containerapp job show -n $FETCH_JOB -g $RG -o none 2>/dev/null; then
  az containerapp job update -n $FETCH_JOB -g $RG --image $ACR.azurecr.io/$IMG_BASE -o none
else
  az containerapp job create -n $FETCH_JOB -g $RG --environment $ENV_NAME --workload-profile-name Consumption \
    --trigger-type Manual --replica-timeout 900 --replica-retry-limit 0 --replica-completion-count 1 --parallelism 1 \
    --image $ACR.azurecr.io/$IMG_BASE --cpu 1 --memory 2Gi \
    --registry-server $ACR.azurecr.io --registry-identity "$ID_RES" --mi-user-assigned "$ID_RES" \
    --command python --args fetch.py none --env-vars STORAGE_ACCOUNT=$SA CONTAINER=songs AZURE_CLIENT_ID=$ID_CLIENT -o none
fi

if [ $LEGACY -eq 1 ]; then
  step "job $JOB (legacy daily MusicGen schedule, cron '$CRON')"
  sed -e "s|__LOC__|$LOC|" -e "s|__ENV__|$(az containerapp env show -n $ENV_NAME -g $RG --query id -o tsv)|" \
      -e "s|__ID_RES__|$ID_RES|" -e "s|__ID_CLIENT__|$ID_CLIENT|" -e "s|__ACR__|$ACR|" -e "s|__IMG__|$IMG_BASE|" \
      -e "s|__SA__|$SA|" -e "s|__GPU__|$GPU_PROFILE|" -e "s|__CRON__|$CRON|" job.template.yaml > job.generated.yaml
  if az containerapp job show -n $JOB -g $RG -o none 2>/dev/null; then
    az containerapp job update -n $JOB -g $RG --yaml job.generated.yaml -o none
  else
    az containerapp job create -n $JOB -g $RG --yaml job.generated.yaml -o none
  fi
fi

step "lyrics LLM (Azure OpenAI)"
PY=$(NO_CONFIG=1 bash -c 'source ./_common.sh; find_python' 2>/dev/null || true)
if [ -n "$PY" ]; then "$PY" ./songcli.py check || true; else echo "  Python 3.8+ not found: install it to use song.sh / lyrics.sh"; fi

echo
echo "Setup done.   Try:   bash infra/song.sh \"a gentle lullaby about the night\" -d 60"
