variable "location" {
  description = "Azure region. Serverless GPU (T4) is only available in westus3, australiaeast and swedencentral."
  type        = string
  default     = "swedencentral"
}

variable "resource_group_name" {
  description = "Resource group that holds everything (created and destroyed by Terraform)."
  type        = string
  default     = "rg-aimusic"
}

variable "name_prefix" {
  description = "Short lowercase prefix used in resource names, e.g. job-<prefix>-gen, acr<prefix><hash>, sa<prefix><hash>."
  type        = string
  default     = "aimusic"

  validation {
    condition     = can(regex("^[a-z0-9]{3,12}$", var.name_prefix))
    error_message = "name_prefix must be 3-12 lowercase letters or digits (it becomes part of the globally unique ACR and Storage names)."
  }
}

variable "gpu_cpu" {
  description = "vCPU for the GPU job. The Consumption-GPU-NC8as-T4 profile is 8 vCPU / 56 GiB."
  type        = number
  default     = 8
}

variable "gpu_memory" {
  description = "Memory for the GPU job."
  type        = string
  default     = "56Gi"
}

variable "generation_timeout_seconds" {
  description = "Maximum run time of one generation execution (GPU node start + image pull + models + songs)."
  type        = number
  default     = 3600
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default = {
    project    = "ai-music-azure"
    managed_by = "terraform"
  }
}

variable "python_command" {
  description = "Python 3 executable used to run infra/build_image.py (the image build step). Use python3 on Linux/macOS if needed."
  type        = string
  default     = "python"
}

# ------------------------------------------------------------------------------------------------ web API (Azure Functions)
variable "invite_codes" {
  description = "Invite codes for the web API as a map: code => songs per day. Empty = nobody can generate. Put it in terraform.tfvars (git-ignored)."
  type        = map(number)
  default     = {}
  sensitive   = true

  validation {
    condition     = alltrue([for c, n in var.invite_codes : length(c) >= 12 && can(regex("^[A-Za-z0-9_-]+$", c)) && n >= 1])
    error_message = "Invite codes must be at least 12 characters of letters, digits, - or _ (no commas or colons), and give at least 1 point per day."
  }
}

variable "allowed_origins" {
  description = "Browser origins allowed to call the API (CORS). Add http://localhost:8080 for local testing of the web page."
  type        = list(string)
  default     = ["https://isdaniel.github.io"]
}

variable "openai_account_name" {
  description = "Existing Azure OpenAI / AI Foundry account used by the API to write lyrics."
  type        = string
}

variable "openai_resource_group" {
  description = "Resource group of that account."
  type        = string
}

variable "openai_model" {
  description = "Chat model deployment name in that account."
  type        = string
  default     = "gpt-5.4"
}

variable "max_concurrent_songs" {
  description = "Songs that may run at the same time (each one occupies a T4 GPU for ~15 minutes). More requests get HTTP 429."
  type        = number
  default     = 50
}

variable "api_max_instances" {
  description = "Maximum instances of the public API. Caps how far anonymous traffic can scale (and bill)."
  type        = number
  default     = 10
}

variable "lockout_max_fails" {
  description = "Wrong invite codes allowed per client IP and UTC hour before the API answers 429. Raise it temporarily (e.g. 1000) while testing."
  type        = number
  default     = 8

  validation {
    condition     = var.lockout_max_fails >= 1
    error_message = "lockout_max_fails must be at least 1."
  }
}

variable "lockout_reset" {
  description = "Any string. Change it (e.g. to the current time) and apply to clear every existing invite-code lockout immediately."
  type        = string
  default     = ""
}
