# One-time setup (safe to re-run): resource group, VNet, ACR, private Storage, identity, Container Apps environment (serverless GPU),
# the two images, the GPU song job and the download-helper job. Ends with a test of the lyrics LLM.
# Usage:  .\infra\deploy.ps1 [-Legacy] [-Rebuild]
#   -Legacy    also build the old v1 vocal image and (re)create the daily MusicGen schedule job (MusicGen weights are non-commercial)
#   -Rebuild   rebuild images even if their tag already exists in ACR (needed after you change app\*.py or bump IMG_* in config)
# Resource names are resolved by config.ps1 (existing resources are reused; a new deployment gets a name derived from the subscription).
[CmdletBinding()]
param([switch]$Legacy, [switch]$Rebuild)
. (Join-Path $PSScriptRoot '_common.ps1')
$appDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'app'
function Step([string]$Text) { Write-Host ''; Write-Host "== $Text" }

Step 'providers'
Invoke-Az extension add --name containerapp --upgrade -y -o none | Out-Null
foreach ($p in 'Microsoft.App', 'Microsoft.OperationalInsights', 'Microsoft.ContainerRegistry', 'Microsoft.Storage', 'Microsoft.Network') {
    Invoke-Az provider register -n $p --wait -o none | Out-Null
}

Step "resource group $RG ($LOC), ACR $ACR, Storage $SA"
Invoke-Az group create -n $RG -l $LOC -o none | Out-Null

# --- Network ---
if (-not (Test-Az network vnet show -n $VNET -g $RG -o none)) {
    Invoke-Az network vnet create -n $VNET -g $RG -l $LOC --address-prefixes 10.0.0.0/16 --subnet-name snet-cae --subnet-prefixes 10.0.0.0/23 -o none | Out-Null
    Invoke-Az network vnet subnet update -n snet-cae --vnet-name $VNET -g $RG --delegations Microsoft.App/environments -o none | Out-Null
    Invoke-Az network vnet subnet create -n snet-pe --vnet-name $VNET -g $RG --address-prefixes 10.0.2.0/27 -o none | Out-Null
}

# --- ACR / Storage ---
Invoke-Az acr create -n $ACR -g $RG --sku Basic -o none | Out-Null
Invoke-Az storage account create -n $SA -g $RG -l $LOC --sku Standard_LRS --allow-blob-public-access false -o none | Out-Null
# management-plane container creation (works even when public access is disabled by policy)
Invoke-Az storage container-rm create --storage-account $SA -g $RG -n songs -o none | Out-Null

$saId = Get-AzValue storage account show -n $SA -g $RG --query id -o tsv
if (-not (Test-Az network private-dns zone show -g $RG -n privatelink.blob.core.windows.net -o none)) {
    Invoke-Az network private-endpoint create -n "pe-$SA" -g $RG -l $LOC --vnet-name $VNET --subnet snet-pe `
        --private-connection-resource-id $saId --group-id blob --connection-name "pec-$SA" -o none | Out-Null
    Invoke-Az network private-dns zone create -g $RG -n privatelink.blob.core.windows.net -o none | Out-Null
    Invoke-Az network private-dns link vnet create -g $RG -n "link-$VNET" -z privatelink.blob.core.windows.net -v $VNET -e false -o none | Out-Null
    Invoke-Az network private-endpoint dns-zone-group create -g $RG --endpoint-name "pe-$SA" -n default `
        --private-dns-zone privatelink.blob.core.windows.net --zone-name blob -o none | Out-Null
}

# --- Identity + roles ---
Step "managed identity $IDENTITY + roles"
$newId = -not (Test-Az identity show -n $IDENTITY -g $RG -o none)
Invoke-Az identity create -n $IDENTITY -g $RG -o none | Out-Null
$idRes = Get-AzValue identity show -n $IDENTITY -g $RG --query id -o tsv
$idPrincipal = Get-AzValue identity show -n $IDENTITY -g $RG --query principalId -o tsv
$idClient = Get-AzValue identity show -n $IDENTITY -g $RG --query clientId -o tsv
$acrId = Get-AzValue acr show -n $ACR --query id -o tsv
Invoke-Az role assignment create --assignee-object-id $idPrincipal --assignee-principal-type ServicePrincipal --role AcrPull --scope $acrId -o none | Out-Null
Invoke-Az role assignment create --assignee-object-id $idPrincipal --assignee-principal-type ServicePrincipal --role 'Storage Blob Data Contributor' --scope $saId -o none | Out-Null

# --- Images: queue the ACR builds now (they run in parallel with the environment creation below) ---
# -f is resolved relative to the current directory, so build from app\. `az acr build --no-wait` returns before the build ends.
function Queue-Build([string]$Tag, [string]$Dockerfile, [switch]$Force) {
    if (-not $Rebuild -and -not $Force -and (Test-Az acr repository show -n $ACR --image $Tag -o none)) {
        Write-Host "image $Tag already exists - skipping the build (use -Rebuild to force)"
        return ''
    }
    Write-Host "queue build $Tag ($Dockerfile)"
    Push-Location $appDir
    try { Invoke-Az acr build -r $ACR -t $Tag -f $Dockerfile --no-logs --no-wait . -o none | Out-Null } finally { Pop-Location }
    Start-Sleep -Seconds 5
    return (Get-AzValue acr task list-runs -r $ACR --top 1 --query '[0].runId' -o tsv)
}
function Wait-Build([string]$RunId) {   # returns $true / $false
    for ($i = 0; $i -lt 120; $i++) {
        $st = ''
        try { $st = Get-AzValue acr task show-run -r $ACR --run-id $RunId --query status -o tsv } catch { $st = '(retry)' }
        Write-Host "  build ${RunId}: $st"
        if ($st -eq 'Succeeded') { return $true }
        if ($st -in 'Failed', 'Canceled', 'Error', 'Timeout') { Write-Host "ACR build $RunId $st (see: az acr task logs -r $ACR --run-id $RunId)"; return $false }
        Start-Sleep -Seconds 30
    }
    Write-Host "ACR build $RunId timed out"
    return $false
}
# Builds sometimes fail for reasons outside our code (Docker Hub token timeouts are common), so a failed build is retried twice.
function Wait-BuildRetry($Build) {
    if (-not $Build.Id) { return }                           # nothing was queued (image already existed)
    $attempt = 1
    while (-not (Wait-Build $Build.Id)) {
        if ($attempt -ge 3) { throw "ACR build of $($Build.Tag) failed after $attempt attempts" }
        $attempt++
        Write-Host "retrying $($Build.Tag) (attempt $attempt/3): a transient registry error is common"
        $Build.Id = Queue-Build $Build.Tag $Build.File -Force
    }
}
Step 'images (built in ACR, no local docker)'
$builds = @()
$builds += @{ Tag = $IMG_BASE; File = 'Dockerfile'; Id = (Queue-Build $IMG_BASE 'Dockerfile') }
$builds += @{ Tag = $IMG_V15; File = 'Dockerfile.v15'; Id = (Queue-Build $IMG_V15 'Dockerfile.v15') }
if ($Legacy) { $builds += @{ Tag = $IMG_VOCAL; File = 'Dockerfile.vocal'; Id = (Queue-Build $IMG_VOCAL 'Dockerfile.vocal') } }

# --- Container Apps environment (VNet-integrated, serverless GPU) ---
Step "container apps environment $ENV_NAME (first time: several minutes)"
$subnetId = Get-AzValue network vnet subnet show -n snet-cae --vnet-name $VNET -g $RG --query id -o tsv
if (-not (Test-Az containerapp env show -n $ENV_NAME -g $RG -o none)) {
    Invoke-Az containerapp env create -n $ENV_NAME -g $RG -l $LOC --enable-workload-profiles `
        --infrastructure-subnet-resource-id $subnetId --internal-only true -o none | Out-Null
}
$hasGpu = Get-AzValue containerapp env workload-profile list -n $ENV_NAME -g $RG --query "[?name=='$GPU_PROFILE'] | length(@)" -o tsv
if ($hasGpu -ne '1') {
    Invoke-Az containerapp env workload-profile add -n $ENV_NAME -g $RG --workload-profile-name $GPU_PROFILE --workload-profile-type Consumption-GPU-NC8as-T4 -o none | Out-Null
}

Step 'waiting for the image builds'
foreach ($b in $builds) { Wait-BuildRetry $b }
if ($newId) { Write-Host 'waiting 60 s for role assignments to propagate'; Start-Sleep -Seconds 60 }

# --- Jobs ---
Step "job $GEN_JOB (GPU song generator)"
if (Test-Az containerapp job show -n $GEN_JOB -g $RG -o none) {
    Invoke-Az containerapp job update -n $GEN_JOB -g $RG --container-name generator --image "$ACR.azurecr.io/$IMG_V15" --cpu 8 --memory 56Gi -o none | Out-Null
} else {
    Invoke-Az containerapp job create -n $GEN_JOB -g $RG --environment $ENV_NAME --workload-profile-name $GPU_PROFILE `
        --trigger-type Manual --replica-timeout 3600 --replica-retry-limit 0 --replica-completion-count 1 --parallelism 1 `
        --image "$ACR.azurecr.io/$IMG_V15" --container-name generator --cpu 8 --memory 56Gi `
        --registry-server "$ACR.azurecr.io" --registry-identity $idRes --mi-user-assigned $idRes `
        --env-vars "STORAGE_ACCOUNT=$SA" CONTAINER=songs "AZURE_CLIENT_ID=$idClient" -o none | Out-Null
}

Step "job $FETCH_JOB (downloads a song from the private storage)"
if (Test-Az containerapp job show -n $FETCH_JOB -g $RG -o none) {
    Invoke-Az containerapp job update -n $FETCH_JOB -g $RG --image "$ACR.azurecr.io/$IMG_BASE" -o none | Out-Null
} else {
    Invoke-Az containerapp job create -n $FETCH_JOB -g $RG --environment $ENV_NAME --workload-profile-name Consumption `
        --trigger-type Manual --replica-timeout 900 --replica-retry-limit 0 --replica-completion-count 1 --parallelism 1 `
        --image "$ACR.azurecr.io/$IMG_BASE" --cpu 1 --memory 2Gi `
        --registry-server "$ACR.azurecr.io" --registry-identity $idRes --mi-user-assigned $idRes `
        --command python --args fetch.py none --env-vars "STORAGE_ACCOUNT=$SA" CONTAINER=songs "AZURE_CLIENT_ID=$idClient" -o none | Out-Null
}

if ($Legacy) {
    Step "job $JOB (legacy daily MusicGen schedule, cron '$CRON')"
    $envId = Get-AzValue containerapp env show -n $ENV_NAME -g $RG --query id -o tsv
    $tpl = Get-Content -Raw -Encoding UTF8 -Path (Join-Path $PSScriptRoot 'job.template.yaml')
    $yaml = $tpl.Replace('__LOC__', $LOC).Replace('__ENV__', $envId).Replace('__ID_RES__', $idRes).Replace('__ID_CLIENT__', $idClient).Replace('__ACR__', $ACR).Replace('__IMG__', $IMG_BASE).Replace('__SA__', $SA).Replace('__GPU__', $GPU_PROFILE).Replace('__CRON__', $CRON)
    $yamlPath = Join-Path $PSScriptRoot 'job.generated.yaml'
    [System.IO.File]::WriteAllText($yamlPath, $yaml, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Az containerapp job show -n $JOB -g $RG -o none) {
        Invoke-Az containerapp job update -n $JOB -g $RG --yaml $yamlPath -o none | Out-Null
    } else {
        Invoke-Az containerapp job create -n $JOB -g $RG --yaml $yamlPath -o none | Out-Null
    }
}

Step 'lyrics LLM (Azure OpenAI)'
try {
    $py = Find-Python
    & $py[0] @(@($py | Select-Object -Skip 1) + @((Join-Path $PSScriptRoot 'songcli.py'), 'check'))
} catch { Write-Host "  $($_.Exception.Message)" }

Write-Host ''
Write-Host 'Setup done.   Try:   .\infra\song.ps1 "a gentle lullaby about the night" -Duration 60'
