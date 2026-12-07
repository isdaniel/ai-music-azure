terraform {
  required_version = ">= 1.6"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.16"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.12"
    }
  }
}

# Authentication: the Azure CLI session (`az login`). The subscription is the one `az` currently selects
# (`az account show`); set ARM_SUBSCRIPTION_ID to target a different one.
provider "azurerm" {
  # Resource providers this project needs. azurerm v5 registers none by default; listing them here makes `terraform apply` work on a
  # fresh subscription without any extra step (already-registered providers are left alone).
  resource_providers_to_register = [
    "Microsoft.App",
    "Microsoft.OperationalInsights",
    "Microsoft.ContainerRegistry",
    "Microsoft.Storage",
    "Microsoft.Network",
    "Microsoft.ManagedIdentity",
  ]

  features {
    # The subscription's Defender for Storage plan auto-creates an Event Grid system topic INSIDE our resource group.
    # Terraform does not manage it, and the default (true) would make `terraform destroy` refuse to delete the group.
    resource_group {
      prevent_deletion_if_contains_resources = false
    }
    # Deleted Log Analytics workspaces are otherwise soft-deleted for 14 days.
    log_analytics_workspace {
      permanently_delete_on_destroy = true
    }
    # Storage has public network access disabled (subscription policy): never call the data plane from this machine.
    storage {
      data_plane_available = false
    }
  }
}
