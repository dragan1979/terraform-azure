# Kubernetes pods are not native Microsoft Entra ID / Azure RBAC principals.
# The UAMI gives your workload a real Azure identity (principal_id and client_id) that lives outside
# the cluster and can be granted specific Azure RBAC roles—like Key Vault Secrets Officer (for seeding secrets) or Key Vault Secrets User (for ESO / read-only workloads)—scoped to your Key Vault.
# Using a user-assigned identity (rather than baking credentials into a container) also lets you reuse or separate permissions cleanly
# across workloads and manage its lifecycle in Terraform.
# uami-kv-seeder has the Azure permissions to read and manage secrets in Key Vault, and its federated
# credential is wired to AKS OIDC issuer and retail-store service account.
# However, Azure RBAC on Key Vault does not by itself write secrets into Kubernetes—External Secrets
# Operator (ESO) still has to be configured in the cluster to pull those secrets and create Kubernetes Secret objects

resource "azurerm_user_assigned_identity" "this" {
  name                = var.name
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

# Having an Azure identity alone doesn't automatically let a Kubernetes pod log into it without a secret.
# Because AKS cluster has OIDC issuer and Workload Identity enabled, Kubernetes can issue a short-lived
# OIDC token for a specific ServiceAccount (system:serviceaccount:<namespace>:<service-account-name>).
# The federated identity credential tells Microsoft Entra ID: "Trust tokens issued by this AKS cluster's
# OIDC issuer (issuer) for this specific Kubernetes ServiceAccount (subject) and audience (api://AzureADTokenExchange), and exchange them for an Azure token for this UAMI."

# A pod runs with a Kubernetes ServiceAccount annotated with the UAMI's client_id and labeled for
# workload identity.
# AKS Workload Identity projects a short-lived token into the pod and sets the workload identity 
# environment variables (AZURE_CLIENT_ID, AZURE_TENANT_ID, AZURE_FEDERATED_TOKEN_FILE).
# When script or operator calls Azure (az login --federated-token ... or Azure SDK / ESO), 
# Entra ID validates the token against the azurerm_federated_identity_credential and issues an Azure
# access token for the azurerm_user_assigned_identity.
# Azure Key Vault checks the UAMI's RBAC role assignment and allows or denies the secret read/write
# over your Private Endpoint.

resource "azurerm_federated_identity_credential" "this" {
  name                = var.name
  resource_group_name = var.resource_group_name
  parent_id           = azurerm_user_assigned_identity.this.id
  audience            = ["api://AzureADTokenExchange"]
  issuer              = var.oidc_issuer_url
  subject             = "system:serviceaccount:${var.namespace}:${var.service_account_name}"
}

resource "azurerm_role_assignment" "kv_role" {
  scope                = var.key_vault_id
  role_definition_name = var.role_definition_name
  principal_id         = azurerm_user_assigned_identity.this.principal_id
}