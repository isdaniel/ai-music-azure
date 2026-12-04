# PowerShell version of deploy.sh.
# Deploys: RG, VNet, ACR, Storage (private only) + Private Endpoint, UAMI, Container Apps env (serverless GPU, VNet), daily Job.
# Re-runnable. The resource-name suffix is resolved automatically by config.ps1 (see ..\.suffix).
[CmdletBinding()]
param()
. (Join-Path $PSScriptRoot '_common.ps1')
$appDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'app'

Invoke-Az extension add --name containerapp --upgrade -y -o none | Out-Null
foreach ($p in 'Microsoft.App', 'Microsoft.OperationalInsights', 'Microsoft.ContainerRegistry', 'Microsoft.Storage', 'Microsoft.Network') {
    Write-Host "registering provider $p"
    Invoke-Az provider register -n $p --wait -o none | Out-Null
}

Write-Host "== resource group $RG ($LOC)"
Invoke-Az group create -n $RG -l $LOC -o none | Out-Null

# --- Network ---
if (-not (Test-Az network vnet show -n $VNET -g $RG -o none)) {
    Write-Host '== vnet'
    Invoke-Az network vnet create -n $VNET -g $RG -l $LOC --address-prefixes 10.0.0.0/16 --subnet-name snet-cae --subnet-prefixes 10.0.0.0/23 -o none | Out-Null
    Invoke-Az network vnet subnet update -n snet-cae --vnet-name $VNET -g $RG --delegations Microsoft.App/environments -o none | Out-Null
    Invoke-Az network vnet subnet create -n snet-pe --vnet-name $VNET -g $RG --address-prefixes 10.0.2.0/27 -o none | Out-Null
}

# --- ACR / Storage / Identity ---
Write-Host "== acr $ACR, storage $SA"
Invoke-Az acr create -n $ACR -g $RG --sku Basic -o none | Out-Null
Invoke-Az storage account create -n $SA -g $RG -l $LOC --sku Standard_LRS --allow-blob-public-access false -o none | Out-Null
# management-plane container creation (works even when public access is disabled by policy)
Invoke-Az storage container-rm create --storage-account $SA -g $RG -n songs -o none | Out-Null

$saId = Get-AzValue storage account show -n $SA -g $RG --query id -o tsv
if (-not (Test-Az network private-dns zone show -g $RG -n privatelink.blob.core.windows.net -o none)) {
    Write-Host '== private endpoint + private DNS'
    Invoke-Az network private-endpoint create -n "pe-$SA" -g $RG -l $LOC --vnet-name $VNET --subnet snet-pe `
        --private-connection-resource-id $saId --group-id blob --connection-name "pec-$SA" -o none | Out-Null
    Invoke-Az network private-dns zone create -g $RG -n privatelink.blob.core.windows.net -o none | Out-Null
    Invoke-Az network private-dns link vnet create -g $RG -n "link-$VNET" -z privatelink.blob.core.windows.net -v $VNET -e false -o none | Out-Null
    Invoke-Az network private-endpoint dns-zone-group create -g $RG --endpoint-name "pe-$SA" -n default `
        --private-dns-zone privatelink.blob.core.windows.net --zone-name blob -o none | Out-Null
}

Write-Host '== identity + roles'
Invoke-Az identity create -n $IDENTITY -g $RG -o none | Out-Null
$idRes = Get-AzValue identity show -n $IDENTITY -g $RG --query id -o tsv
$idPrincipal = Get-AzValue identity show -n $IDENTITY -g $RG --query principalId -o tsv
$idClient = Get-AzValue identity show -n $IDENTITY -g $RG --query clientId -o tsv
$acrId = Get-AzValue acr show -n $ACR --query id -o tsv
Invoke-Az role assignment create --assignee-object-id $idPrincipal --assignee-principal-type ServicePrincipal --role AcrPull --scope $acrId -o none | Out-Null
Invoke-Az role assignment create --assignee-object-id $idPrincipal --assignee-principal-type ServicePrincipal --role 'Storage Blob Data Contributor' --scope $saId -o none | Out-Null

# --- Build images in ACR (no local docker). -f is resolved relative to the current directory, so build from app\ ---
function Build-Image([string]$Tag, [string]$Dockerfile) {
    Write-Host "== acr build $Tag ($Dockerfile)"
    Push-Location $appDir
    try { Invoke-Az acr build -r $ACR -t $Tag -f $Dockerfile --no-logs --no-wait . -o none | Out-Null } finally { Pop-Location }
    for ($i = 0; $i -lt 90; $i++) {
        $st = Get-AzValue acr task list-runs -r $ACR --top 1 --query '[0].status' -o tsv
        Write-Host "  build status: $st"
        if ($st -eq 'Succeeded') { return }
        if ($st -in 'Failed', 'Canceled', 'Error') { throw "ACR build $st" }
        Start-Sleep -Seconds 20
    }
    throw 'ACR build timeout'
}
Build-Image 'aimusic:v4' 'Dockerfile'
Build-Image 'aimusic-vocal:v1' 'Dockerfile.vocal'

# --- Container Apps env (VNet-integrated, serverless GPU) ---
$subnetId = Get-AzValue network vnet subnet show -n snet-cae --vnet-name $VNET -g $RG --query id -o tsv
if (-not (Test-Az containerapp env show -n $ENV_NAME -g $RG -o none)) {
    Write-Host '== container apps environment (takes several minutes)'
    Invoke-Az containerapp env create -n $ENV_NAME -g $RG -l $LOC --enable-workload-profiles `
        --infrastructure-subnet-resource-id $subnetId --internal-only true -o none | Out-Null
}
$hasGpu = Get-AzValue containerapp env workload-profile list -n $ENV_NAME -g $RG --query "[?name=='$GPU_PROFILE'] | length(@)" -o tsv
if ($hasGpu -ne '1') {
    Invoke-Az containerapp env workload-profile add -n $ENV_NAME -g $RG --workload-profile-name $GPU_PROFILE --workload-profile-type Consumption-GPU-NC8as-T4 -o none | Out-Null
}

Write-Host '== waiting 60s for RBAC propagation'
Start-Sleep -Seconds 60
$envId = Get-AzValue containerapp env show -n $ENV_NAME -g $RG --query id -o tsv
$tpl = Get-Content -Raw -Encoding UTF8 -Path (Join-Path $PSScriptRoot 'job.template.yaml')
$yaml = $tpl.Replace('__LOC__', $LOC).Replace('__ENV__', $envId).Replace('__ID_RES__', $idRes).Replace('__ID_CLIENT__', $idClient).Replace('__ACR__', $ACR).Replace('__SA__', $SA).Replace('__GPU__', $GPU_PROFILE).Replace('__CRON__', $CRON)
$yamlPath = Join-Path $PSScriptRoot 'job.generated.yaml'
[System.IO.File]::WriteAllText($yamlPath, $yaml, (New-Object System.Text.UTF8Encoding($false)))

Write-Host "== job $JOB"
if (Test-Az containerapp job show -n $JOB -g $RG -o none) {
    Invoke-Az containerapp job update -n $JOB -g $RG --yaml $yamlPath -o none | Out-Null
} else {
    Invoke-Az containerapp job create -n $JOB -g $RG --yaml $yamlPath -o none | Out-Null
}
Write-Host 'Done. Try: .\generate-song.ps1 -Mode instrumental -Prompt "calm lofi piano" -Duration 10'
