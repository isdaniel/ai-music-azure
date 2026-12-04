#!/usr/bin/env bash
# Deploys: RG, VNet, ACR, Storage (private only) + Private Endpoint, UAMI, Container Apps env (serverless GPU, VNet), daily Job.
# Re-runnable. Resource-name suffix is resolved automatically by config.sh (see ../.suffix).
set -euo pipefail
cd "$(dirname "$0")"; source ./config.sh
VNET=${VNET:-vnet-aimusic}
az extension add --name containerapp --upgrade -y -o none 2>/dev/null || true
for p in Microsoft.App Microsoft.OperationalInsights Microsoft.ContainerRegistry Microsoft.Storage Microsoft.Network; do az provider register -n $p --wait; done

az group create -n $RG -l $LOC -o none

# --- Network ---
if ! az network vnet show -n $VNET -g $RG -o none 2>/dev/null; then
  az network vnet create -n $VNET -g $RG -l $LOC --address-prefixes 10.0.0.0/16     --subnet-name snet-cae --subnet-prefixes 10.0.0.0/23 -o none
  az network vnet subnet update -n snet-cae --vnet-name $VNET -g $RG --delegations Microsoft.App/environments -o none
  az network vnet subnet create -n snet-pe --vnet-name $VNET -g $RG --address-prefixes 10.0.2.0/27 -o none
fi

# --- ACR / Storage / Identity ---
az acr create -n $ACR -g $RG --sku Basic -o none
az storage account create -n $SA -g $RG -l $LOC --sku Standard_LRS --allow-blob-public-access false -o none
# management-plane container creation (works even when public access is disabled)
az storage container-rm create --storage-account $SA -g $RG -n songs -o none

SA_ID=$(az storage account show -n $SA -g $RG --query id -o tsv)
if ! az network private-dns zone show -g $RG -n privatelink.blob.core.windows.net -o none 2>/dev/null; then
  az network private-endpoint create -n pe-$SA -g $RG -l $LOC --vnet-name $VNET --subnet snet-pe \
    --private-connection-resource-id "$SA_ID" --group-id blob --connection-name pec-$SA -o none
  az network private-dns zone create -g $RG -n privatelink.blob.core.windows.net -o none
  az network private-dns link vnet create -g $RG -n link-$VNET -z privatelink.blob.core.windows.net \
    -v $VNET -e false -o none
  az network private-endpoint dns-zone-group create -g $RG --endpoint-name pe-$SA -n default \
    --private-dns-zone privatelink.blob.core.windows.net --zone-name blob -o none
fi

az identity create -n $IDENTITY -g $RG -o none
ID_RES=$(az identity show -n $IDENTITY -g $RG --query id -o tsv)
ID_PRINCIPAL=$(az identity show -n $IDENTITY -g $RG --query principalId -o tsv)
ID_CLIENT=$(az identity show -n $IDENTITY -g $RG --query clientId -o tsv)
az role assignment create --assignee-object-id $ID_PRINCIPAL --assignee-principal-type ServicePrincipal \
  --role AcrPull --scope "$(az acr show -n $ACR --query id -o tsv)" -o none
az role assignment create --assignee-object-id $ID_PRINCIPAL --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Contributor" --scope "$SA_ID" -o none

# Build both images in ACR: instrumental (MusicGen) and vocal (ACE-Step). -f is resolved relative to the
# current directory, so build from ../app.
build_image() {  # $1=tag  $2=dockerfile
  echo "Building $1 ($2)..."
  (cd ../app && az acr build -r $ACR -t "$1" -f "$2" --no-logs --no-wait . -o none)
  for i in $(seq 1 90); do
    st=$(az acr task list-runs -r $ACR --top 1 --query "[0].status" -o tsv)
    echo "  build status: $st"
    [ "$st" = "Succeeded" ] && return 0
    case "$st" in Failed|Canceled|Error) echo "ACR build $st"; exit 1;; esac
    sleep 20
  done
  echo "ACR build timeout"; exit 1
}
build_image aimusic:v4 Dockerfile
build_image aimusic-vocal:v1 Dockerfile.vocal

# --- Container Apps env (VNet-integrated, serverless GPU) ---
SUBNET_ID=$(az network vnet subnet show -n snet-cae --vnet-name $VNET -g $RG --query id -o tsv)
az containerapp env create -n $ENV_NAME -g $RG -l $LOC --enable-workload-profiles \
  --infrastructure-subnet-resource-id "$SUBNET_ID" --internal-only true -o none
az containerapp env workload-profile add -n $ENV_NAME -g $RG \
  --workload-profile-name $GPU_PROFILE --workload-profile-type Consumption-GPU-NC8as-T4 -o none

sleep 60  # RBAC propagation
sed -e "s|__LOC__|$LOC|" -e "s|__ENV__|$(az containerapp env show -n $ENV_NAME -g $RG --query id -o tsv)|" \
    -e "s|__ID_RES__|$ID_RES|" -e "s|__ID_CLIENT__|$ID_CLIENT|" -e "s|__ACR__|$ACR|" \
    -e "s|__SA__|$SA|" -e "s|__GPU__|$GPU_PROFILE|" -e "s|__CRON__|$CRON|" job.template.yaml > job.generated.yaml
az containerapp job create -n $JOB -g $RG --yaml job.generated.yaml -o none
echo "Done. Test run: ./run-test.sh"
