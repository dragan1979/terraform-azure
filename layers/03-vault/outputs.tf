output "key_vault_name" {
  value = module.keyvault.key_vault_name
}


output "key_vault_uri" {
  value = module.keyvault.key_vault_uri
}


# User assigned managed identity (UAMI) with Key Vault Secrets Officer role, which the Kubernetes Job uses to authenticate to Key Vault and create secrets.

output "uami_client_id" {
  value = module.kv_seeder_identity.client_id
}


# User assigned managed identity (UAMI) with Key Vault Secrets Reader role, which the Kubernetes Job uses to authenticate to Key Vault and read secrets.

output "uami_client_reader_id" {
  value = module.kv_seeder_identity_reader.client_id
}


output "k8s_namespace" {
  value       = "${var.environment}-retail-store"
  description = "Target Kubernetes namespace for the environment"
}

output "k8s_service_account_name" {
  value       = "${var.environment}-sa-retail-store-app"
  description = "Kubernetes ServiceAccount name bound to the workload identity"
}

output "k8s_service_account_name_reader" {
  value       = "${var.environment}-sa-retail-store-app-reader"
  description = "Kubernetes ServiceAccount name bound to the workload identity"
}



output "aks_cluster_name" {
  value       = data.azurerm_kubernetes_cluster.aks.name
  description = "The name of the AKS cluster"
}

output "aks_resource_group_name" {
  value       = data.azurerm_kubernetes_cluster.aks.resource_group_name
  description = "The name of the resource group where the AKS cluster is deployed"
}