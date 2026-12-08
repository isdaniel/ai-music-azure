# Web API (Azure Functions, Flex Consumption) that the GitHub Pages site calls.
# It is the only public entry point: it validates invite codes, writes lyrics (Azure OpenAI), starts the GPU job and streams the
# finished MP3 out of the private storage account. VNet integration lets it reach that storage through the private endpoint.

data "azurerm_cognitive_account" "openai" {
  name                = var.openai_account_name
  resource_group_name = var.openai_resource_group
}

resource "azurerm_subnet" "func" {
  name                 = "snet-func"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.main.name
  address_prefixes     = ["10.0.3.0/27"]

  delegation {
    name = "Microsoft.App.environments"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_user_assigned_identity" "api" {
  name                = "id-${var.name_prefix}-api"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  tags                = var.tags
}

# storage: function package container + songs + quota counters (all in the existing private account)
resource "azurerm_storage_container" "deploy" {
  name                  = "func-deploy"
  storage_account_id    = azurerm_storage_account.main.id
  container_access_type = "private"
}

resource "azurerm_role_assignment" "api_storage" {
  scope                = azurerm_storage_account.main.id
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = azurerm_user_assigned_identity.api.principal_id
}

resource "azurerm_role_assignment" "api_jobs" {
  scope                = azurerm_container_app_job.gen.id
  role_definition_name = "Container Apps Jobs Operator"
  principal_id         = azurerm_user_assigned_identity.api.principal_id
}

resource "azurerm_role_assignment" "api_openai" {
  scope                = data.azurerm_cognitive_account.openai.id
  role_definition_name = "Cognitive Services OpenAI User"
  principal_id         = azurerm_user_assigned_identity.api.principal_id
}

resource "azurerm_application_insights" "api" {
  name                = "appi-${var.name_prefix}"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  workspace_id        = azurerm_log_analytics_workspace.main.id
  application_type    = "web"
  tags                = var.tags
}

resource "azurerm_service_plan" "api" {
  name                = "plan-${var.name_prefix}-api"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  os_type             = "Linux"
  sku_name            = "FC1"
  tags                = var.tags
}

resource "azurerm_function_app_flex_consumption" "api" {
  name                = "func-${var.name_prefix}-${local.suffix}"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  service_plan_id     = azurerm_service_plan.api.id

  storage_container_type            = "blobContainer"
  storage_container_endpoint        = "${azurerm_storage_account.main.primary_blob_endpoint}${azurerm_storage_container.deploy.name}"
  storage_authentication_type       = "UserAssignedIdentity"
  storage_user_assigned_identity_id = azurerm_user_assigned_identity.api.id

  https_only                                     = true  # plain HTTP would send the invite code unencrypted
  webdeploy_publish_basic_authentication_enabled = false # no shared publishing password; deployments use Entra credentials
  runtime_name                                   = "python"
  runtime_version                                = "3.11"
  maximum_instance_count                         = var.api_max_instances
  instance_memory_in_mb                          = 2048
  virtual_network_subnet_id                      = azurerm_subnet.func.id
  tags                                           = var.tags

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.api.id]
  }

  site_config {
    application_insights_connection_string = azurerm_application_insights.api.connection_string

    cors {
      allowed_origins = var.allowed_origins
    }
  }

  app_settings = {
    AZURE_CLIENT_ID                  = azurerm_user_assigned_identity.api.client_id
    AzureWebJobsStorage__accountName = azurerm_storage_account.main.name
    AzureWebJobsStorage__credential  = "managedidentity"
    AzureWebJobsStorage__clientId    = azurerm_user_assigned_identity.api.client_id
    SUBSCRIPTION_ID                  = data.azurerm_client_config.current.subscription_id
    RESOURCE_GROUP                   = azurerm_resource_group.main.name
    GEN_JOB                          = azurerm_container_app_job.gen.name
    STORAGE_ACCOUNT                  = azurerm_storage_account.main.name
    CONTAINER                        = azurerm_storage_container.songs.name
    AI_ENDPOINT                      = data.azurerm_cognitive_account.openai.endpoint
    AI_MODEL                         = var.openai_model
    MAX_CONCURRENT                   = tostring(var.max_concurrent_songs)
    LOCKOUT_MAX_FAILS                = tostring(var.lockout_max_fails)
    LOCKOUT_RESET                    = var.lockout_reset
    INVITE_CODES                     = join(",", [for c, n in var.invite_codes : "${c}:${n}"])
  }

  depends_on = [azurerm_role_assignment.api_storage, azurerm_private_endpoint.blob, time_sleep.rbac_propagation]
}

# Code deployment: bundle api/ + Linux wheels and push it with the Azure CLI. Re-runs only when the code changes.
resource "terraform_data" "deploy_api" {
  triggers_replace = [
    sha256(join("", [for f in ["function_app.py", "brief.py", "host.json", "requirements.txt"] : filesha256("${path.module}/../../api/${f}")])),
    azurerm_function_app_flex_consumption.api.id,
  ]

  provisioner "local-exec" {
    working_dir = "${path.module}/.."
    command     = "${var.python_command} deploy_api.py --resource-group ${azurerm_resource_group.main.name} --app ${azurerm_function_app_flex_consumption.api.name} --source ../api"
  }

  depends_on = [azurerm_role_assignment.api_jobs, azurerm_role_assignment.api_openai]
}
