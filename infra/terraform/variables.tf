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
