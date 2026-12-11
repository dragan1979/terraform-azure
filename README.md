# Retail Store Infrastructure (`retail-store-infra`)

Terraform and Azure DevOps CI/CD repository for provisioning the Azure networking, private AKS cluster (with managed Karpenter / Node Auto-Provisioning), private Azure Key Vault, Workload Identity bindings, and the `vault-handoff` artifact consumed by the GitOps bootstrap pipeline (`retail-gitops`).

---

## Architecture & Repository Structure

```text
.
├── azure-pipelines.yml                 # Multi-stage CI/CD pipeline (dev / staging / main)
├── environments/                       # Environment-specific .tfvars (dev, staging, prod)
├── layers/                             # Independent Terraform state layers (applied in order)
│   ├── 01-network/                     # Resource groups & VNet (10.100.0.0/16)
│   ├── 02-aks/                         # Private AKS cluster (NAP/Karpenter + Cilium + OIDC)
│   └── 03-vault/                       # Private Key Vault + Workload Identity UAMIs
├── modules/                            # Reusable Terraform modules
│   ├── vnet/
│   ├── aks/
│   ├── keyvault/
│   └── workload-identity/              # UAMI + Federated Identity Credential + Key Vault RBAC
└── templates/
    ├── terraform-deploy.yaml           # Plan + environment-gated Apply template
    └── seed-keyvault-secrets.yaml      # Exports 03-vault outputs & secret names as vault-handoff
```

### Layer Breakdown

1. **`layers/01-network`** (`<env>-network.tfstate`)
   - Provisions `vnet-rg`, `rg-security-hub`, and `infra-vnet` (`10.100.0.0/16`) via `modules/vnet`.
2. **`layers/02-aks`** (`<env>-aks.tfstate`, `azurerm ~> 4.0`)
   - Provisions the AKS resource group (`var.aks_resource_group_name`) and private AKS cluster (`var.aks_cluster_name`) via `modules/aks` with:
     - `oidc_issuer_enabled = true` and `workload_identity_enabled = true`
     - `node_provisioning_profile` (`mode = "Auto"`, `default_node_pools = "None"`) for AKS Node Auto-Provisioning (managed Karpenter)
     - Azure CNI Overlay + Cilium (`network_plugin = "azure"`, `network_plugin_mode = "overlay"`, `network_data_plane = "cilium"`, `outbound_type = "userAssignedNATGateway"`)
     - Dedicated `system` node pool with `only_critical_addons_enabled = true` (`CriticalAddonsOnly=true:NoSchedule`)
     - `key_vault_secrets_provider` enabled
3. **`layers/03-vault`** (`<env>-vault.tfstate`)
   - Provisions `rg-vault`, private Azure Key Vault + Private Endpoint via `modules/keyvault`, and two least-privilege User-Assigned Managed Identities via `modules/workload-identity`:
     - **`kv_seeder_identity`** (`<env>-uami-retail-store-app`): `Key Vault Secrets Officer`, bound to `<env>-retail-store:<env>-sa-retail-store-app`
     - **`kv_seeder_identity_reader`** (`<env>-uami-retail-store-app-reader`): `Key Vault Secrets User`, bound to `<env>-retail-store:<env>-sa-retail-store-app-reader` (used by External Secrets Operator)

---

## Prerequisites

- **Terraform:** `>= 1.9.0` (pipeline uses `1.9.8`)
- **Azure CLI**
- **Azure Storage Backend:** Resource group, storage account, and blob container (`tfstate`) storing `<envName>-<layer>.tfstate`
- **Azure DevOps Service Connection:** Configured with **Workload Identity Federation (OIDC)** (`ARM_USE_OIDC=true`)
- **Azure DevOps Environments:** Approval gates matching `development`, `staging`, and `production`

---

## CI/CD Pipeline (`azure-pipelines.yml`)

Triggered on changes to `layers/**`, `modules/**`, `environments/**`, `templates/**`, or `azure-pipelines.yml` across `dev`, `staging`, and `main`:

1. **`Validate` (all branches):** Runs `terraform fmt -check -recursive` and `terraform init -backend=false && terraform validate` across all three layers.
2. **`SecurityScan` (Pull Requests only):** Runs `aquasec/trivy:latest config` (`HIGH,CRITICAL`) and publishes `trivy-terraform.sarif` as a pipeline artifact.
3. **Environment Deployment (`dev` → `development`, `staging` → `staging`, `main` → `production`):**
   - `Deploy*_Network` → `Deploy*_AKS` → `Deploy*_KeyVault` (via `templates/terraform-deploy.yaml`: deterministic `.tfplan` artifact + environment-gated `apply`)
   - `Deploy*_KeyVaultSecrets` (via `templates/seed-keyvault-secrets.yaml`)

---

## Handoff to `retail-gitops` (`templates/seed-keyvault-secrets.yaml`)

Rather than spinning up a separate temporary node pool in this repository, `templates/seed-keyvault-secrets.yaml` prepares the environment handoff for `retail-gitops/bootstrap-pipeline.yml`:

1. Initializes `03-vault` remote state via OIDC and reads `key_vault_name`, `key_vault_uri`, `uami_client_id`, `uami_client_reader_id`, `k8s_service_account_name`, `k8s_service_account_name_reader`, `k8s_namespace`, `aks_cluster_name`, and `aks_resource_group_name`.
2. Sanitizes all values, validates non-empty required variables, and prefixes `secretNames` with `<envName>-` (e.g., `prod-catalog-db-root-password`).
3. Writes `vault-handoff.env` (containing only identifiers and secret **names**, never secret values) and publishes it as the **`vault-handoff`** pipeline artifact.

`retail-gitops/bootstrap-pipeline.yml` then downloads `vault-handoff`, creates a single temporary untainted `tmpboot` node pool, seeds missing Key Vault passwords via Workload Identity, installs Argo CD + External Secrets Operator `SecretStore`, and deletes `tmpboot`.

---

## Running Locally (Validation & Manual Plan)

```bash
# Check formatting across the repo
terraform fmt -check -recursive

# Validate a layer without touching remote state
cd layers/02-aks
terraform init -backend=false
terraform validate
```

To run `plan` locally against remote state, log in with `az login` and supply the backend config and `.tfvars`:

```bash
cd layers/03-vault
terraform init \
  -backend-config="resource_group_name=<state-rg>" \
  -backend-config="storage_account_name=<state-sa>" \
  -backend-config="container_name=tfstate" \
  -backend-config="key=prod-vault.tfstate"

terraform plan -var-file="../../environments/prod.tfvars"
```