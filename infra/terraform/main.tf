data "azurerm_client_config" "current" {}

locals {
  # ACR and Storage names are public DNS names => must be globally unique. A short hash of (subscription, resource group)
  # keeps the names stable across destroy/apply and different between deployments. No state file or manual suffix needed.
  suffix   = substr(md5("${data.azurerm_client_config.current.subscription_id}/${var.resource_group_name}"), 0, 6)
  acr_name = "acr${var.name_prefix}${local.suffix}"
  sa_name  = "sa${var.name_prefix}${local.suffix}"

  vnet_name     = "vnet-${var.name_prefix}"
  identity_name = "id-${var.name_prefix}"
  env_name      = "cae-${var.name_prefix}"
  log_name      = "log-${var.name_prefix}"
  gen_job_name  = "job-${var.name_prefix}-gen"
  fetch_job     = "job-${var.name_prefix}-fetch"
  gpu_profile   = "gpu-t4"
}

resource "azurerm_resource_group" "main" {
  name     = var.resource_group_name
  location = var.location
  tags     = var.tags
}

# ------------------------------------------------------------------------------------------------ network
resource "azurerm_virtual_network" "main" {
  name                = local.vnet_name
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  address_space       = ["10.0.0.0/16"]
  tags                = var.tags
}

# Subnet for the Container Apps environment (workload-profiles environments need /27 or larger, delegated to Microsoft.App)
resource "azurerm_subnet" "cae" {
  name                 = "snet-cae"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.0.0.0/23"]

  delegation {
    name = "Microsoft.App.environments"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_subnet" "pe" {
  name                 = "snet-pe"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.0.2.0/27"]
}

# ------------------------------------------------------------------------------------------------ storage (private only)
resource "azurerm_storage_account" "main" {
  name                     = local.sa_name
  resource_group_name      = azurerm_resource_group.main.name
  location                 = azurerm_resource_group.main.location
  account_tier             = "Standard"
  account_replication_type = "LRS"
  account_kind             = "StorageV2"

  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = false # Entra ID only (matches the subscription policy)
  default_to_oauth_authentication = true
  public_network_access           = "Disabled" # reachable only through the private endpoint below
  tags                            = var.tags
}

# v5 creates containers through the management plane (storage_account_id), so this works while public access is disabled.
resource "azurerm_storage_container" "songs" {
  name                  = "songs"
  storage_account_id    = azurerm_storage_account.main.id
  container_access_type = "private"
}

resource "azurerm_private_dns_zone" "blob" {
  name                = "privatelink.blob.core.windows.net"
  resource_group_name = azurerm_resource_group.main.name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "blob" {
  name                 = "link-${local.vnet_name}"
  private_dns_zone_id  = azurerm_private_dns_zone.blob.id
  virtual_network_id   = azurerm_virtual_network.main.id
  registration_enabled = false
  tags                 = var.tags
}

resource "azurerm_private_endpoint" "blob" {
  name                = "pe-${local.sa_name}"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  subnet_id           = azurerm_subnet.pe.id
  tags                = var.tags

  private_service_connection {
    name                           = "pec-${local.sa_name}"
    private_connection_resource_id = azurerm_storage_account.main.id
    subresource_names              = ["blob"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "default"
    private_dns_zone_ids = [azurerm_private_dns_zone.blob.id]
  }
}

# ------------------------------------------------------------------------------------------------ registry + identity
resource "azurerm_container_registry" "main" {
  name                = local.acr_name
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "Basic"
  admin_enabled       = false
  tags                = var.tags
}

resource "azurerm_user_assigned_identity" "main" {
  name                = local.identity_name
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = var.tags
}

resource "azurerm_role_assignment" "acr_pull" {
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.main.principal_id
}

resource "azurerm_role_assignment" "blob_contributor" {
  scope                = azurerm_storage_account.main.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.main.principal_id
}

# Role assignments take a moment to propagate; jobs pull their image with this identity as soon as they run.
resource "time_sleep" "rbac_propagation" {
  create_duration = "60s"
  depends_on      = [azurerm_role_assignment.acr_pull, azurerm_role_assignment.blob_contributor]
}

# ------------------------------------------------------------------------------------------------ Container Apps environment
resource "azurerm_log_analytics_workspace" "main" {
  name                = local.log_name
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = var.tags
}

# Workload profiles must be declared when the environment is created (they cannot be added later).
resource "azurerm_container_app_environment" "main" {
  name                           = local.env_name
  location                       = azurerm_resource_group.main.location
  resource_group_name            = azurerm_resource_group.main.name
  logs_destination               = "log-analytics"
  log_analytics_workspace_id     = azurerm_log_analytics_workspace.main.id
  infrastructure_subnet_id       = azurerm_subnet.cae.id
  internal_load_balancer_enabled = true # no public endpoint: the jobs are only reached through the Azure control plane
  tags                           = var.tags

  workload_profile {
    name                  = "Consumption"
    workload_profile_type = "Consumption"
  }

  workload_profile {
    name                  = local.gpu_profile
    workload_profile_type = "Consumption-GPU-NC8as-T4"
  }
}

# ------------------------------------------------------------------------------------------------ jobs
# GPU song generator. songcli starts it with per-run environment variables (caption, lyrics, duration ...).
resource "azurerm_container_app_job" "gen" {
  name                         = local.gen_job_name
  location                     = azurerm_resource_group.main.location
  resource_group_name          = azurerm_resource_group.main.name
  container_app_environment_id = azurerm_container_app_environment.main.id
  workload_profile_name        = local.gpu_profile
  replica_timeout_in_seconds   = var.generation_timeout_seconds
  replica_retry_limit          = 0
  tags                         = var.tags

  manual_trigger_config {
    parallelism              = 1
    replica_completion_count = 1
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.main.id]
  }

  registry {
    server   = azurerm_container_registry.main.login_server
    identity = azurerm_user_assigned_identity.main.id
  }

  template {
    container {
      name   = "generator"
      image  = "${azurerm_container_registry.main.login_server}/${local.v15_image}"
      cpu    = var.gpu_cpu
      memory = var.gpu_memory

      env {
        name  = "STORAGE_ACCOUNT"
        value = azurerm_storage_account.main.name
      }
      env {
        name  = "CONTAINER"
        value = azurerm_storage_container.songs.name
      }
      env {
        name  = "AZURE_CLIENT_ID"
        value = azurerm_user_assigned_identity.main.client_id
      }
    }
  }

  depends_on = [terraform_data.build_v15, time_sleep.rbac_propagation, azurerm_private_endpoint.blob]
}

# Download helper (CPU): reads a blob through the private endpoint and prints it to the log (the only way out of a private
# storage account without a public endpoint). songcli starts it with `--args fetch.py <blob>`.
resource "azurerm_container_app_job" "fetch" {
  name                         = local.fetch_job
  location                     = azurerm_resource_group.main.location
  resource_group_name          = azurerm_resource_group.main.name
  container_app_environment_id = azurerm_container_app_environment.main.id
  workload_profile_name        = "Consumption"
  replica_timeout_in_seconds   = 900
  replica_retry_limit          = 0
  tags                         = var.tags

  manual_trigger_config {
    parallelism              = 1
    replica_completion_count = 1
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.main.id]
  }

  registry {
    server   = azurerm_container_registry.main.login_server
    identity = azurerm_user_assigned_identity.main.id
  }

  template {
    container {
      name    = "fetch"
      image   = "${azurerm_container_registry.main.login_server}/${local.fetch_image}"
      cpu     = 1
      memory  = "2Gi"
      command = ["python"]
      args    = ["fetch.py", "none"]

      env {
        name  = "STORAGE_ACCOUNT"
        value = azurerm_storage_account.main.name
      }
      env {
        name  = "CONTAINER"
        value = azurerm_storage_container.songs.name
      }
      env {
        name  = "AZURE_CLIENT_ID"
        value = azurerm_user_assigned_identity.main.client_id
      }
    }
  }

  depends_on = [terraform_data.build_fetch, time_sleep.rbac_propagation, azurerm_private_endpoint.blob]
}
