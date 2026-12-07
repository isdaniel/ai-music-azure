output "resource_group_name" {
  value = azurerm_resource_group.main.name
}

output "acr_name" {
  value = azurerm_container_registry.main.name
}

output "storage_account_name" {
  value = azurerm_storage_account.main.name
}

output "container_app_environment" {
  value = azurerm_container_app_environment.main.name
}

output "identity_name" {
  value = azurerm_user_assigned_identity.main.name
}

output "gen_job_name" {
  value = azurerm_container_app_job.gen.name
}

output "fetch_job_name" {
  value = azurerm_container_app_job.fetch.name
}

output "log_analytics_workspace_id" {
  description = "Workspace (customer) ID that song.* reads the job results from."
  value       = azurerm_log_analytics_workspace.main.workspace_id
}

output "images" {
  value = {
    generator = local.v15_image
    fetch     = local.fetch_image
  }
}

output "api_url" {
  description = "Base URL of the web API (put it into web/config.js)."
  value       = "https://${azurerm_function_app_flex_consumption.api.default_hostname}"
}
