# Names of the deployed Azure resources. They are CREATED BY TERRAFORM (infra/terraform); override any of them with env vars.
# Serverless GPU (T4) is only in some regions: westus3, australiaeast, swedencentral.
export MSYS_NO_PATHCONV=1
export PYTHONUTF8=1 PYTHONIOENCODING=utf-8
export LOC=${LOC:-swedencentral}
export RG=${RG:-rg-aimusic}

# ACR and the Storage account have PUBLIC DNS names (<name>.azurecr.io, <name>.blob.core.windows.net), so Azure requires
# them to be globally unique and they carry a suffix. Every other resource is unique only inside the resource group.
# No manual export and no state file: each name is resolved like this
#   1. explicit override: the ACR / SA environment variable (or SUFFIX to set both: <prefix><SUFFIX>)
#   2. an EXISTING resource in $RG whose name starts with the prefix -> reuse it (works for any suffix, even legacy ones)
#   3. a NEW deployment: <prefix> + first 6 hex chars of md5(subscription id)  (deterministic: same subscription => same name)
_ACR_PREFIX=${ACR_PREFIX:-acraimusic}
_SA_PREFIX=${SA_PREFIX:-saaimusic}
_sub_hash() {
  local id; id="$(az account show --query id -o tsv 2>/dev/null | tr -d '\r')"
  [ -n "$id" ] || { echo "config.sh: not logged in to Azure (run: az login)" >&2; return 1; }
  printf '%s\n' "$id" | md5sum | cut -c1-6
}
if [ -z "${ACR:-}" ]; then
  if [ -n "${SUFFIX:-}" ]; then ACR="${_ACR_PREFIX}${SUFFIX}"
  else
    ACR="$(az acr list -g "$RG" --query "[?starts_with(name, '${_ACR_PREFIX}')].name" -o tsv 2>/dev/null | tr -d '\r' | head -1)" || true
    [ -n "$ACR" ] || ACR="${_ACR_PREFIX}$(_sub_hash)" || return 1 2>/dev/null || exit 1
  fi
fi
if [ -z "${SA:-}" ]; then
  if [ -n "${SUFFIX:-}" ]; then SA="${_SA_PREFIX}${SUFFIX}"
  else
    SA="$(az storage account list -g "$RG" --query "[?starts_with(name, '${_SA_PREFIX}')].name" -o tsv 2>/dev/null | tr -d '\r' | head -1)" || true
    [ -n "$SA" ] || SA="${_SA_PREFIX}$(_sub_hash)" || return 1 2>/dev/null || exit 1
  fi
fi
export ACR SA
export ENV_NAME=${ENV_NAME:-cae-aimusic}
export IDENTITY=${IDENTITY:-id-aimusic}

# Deployed by Terraform (infra/terraform); names follow its name_prefix variable ("aimusic").
export GEN_JOB=${GEN_JOB:-job-aimusic-gen}          # ACE-Step v1.5 song generator (GPU)
export FETCH_JOB=${FETCH_JOB:-job-aimusic-fetch}    # one-off helper: reads a private blob and prints it to the log
