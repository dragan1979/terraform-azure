output "key_vault_name" {
  value = module.keyvault.key_vault_name
}

output "uami_client_id" {
  value = module.kv_seeder_identity.client_id
}

output "uami_principal_id" {
  value = module.kv_seeder_identity.principal_id
}

# Reader managed identity outputs

output "uami_reader_client_id" {
  value = module.kv_seeder_identity_reader.client_id
}

output "uami_reader_principal_id" {
  value = module.kv_seeder_identity_reader.principal_id
}


output "k8s_namespace" {
  value       = "${var.environment}-retail-store"
  description = "Target Kubernetes namespace for the environment"
}

output "k8s_service_account_name" {
  value       = "${var.environment}-sa-retail-store-app"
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