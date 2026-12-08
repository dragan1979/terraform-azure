# Retail Store Infrastructure (`terraform-azure`)

Terraform and Azure DevOps CI/CD repository for provisioning the Azure networking, private AKS cluster, private Azure Key Vault, Workload Identity bindings, and initial Key Vault secret seeding for the Retail Store platform.

---

## Architecture & Repository Structure

```text
.
├── azure-pipelines.yml                 # Multi-stage CI/CD pipeline (dev / staging / main)
├── environments/                       # Environment-specific .tfvars (dev, staging, prod)
├── layers/                             # Independent Terraform state layers (applied in order)
│   ├── 01-network/                     # Resource groups & VNet (10.100.0.0/16)
│   ├── 02-aks/                         # Private AKS cluster & node pool
│   └── 03-vault/                       # Private Key Vault + Workload Identity UAMIs
├── modules/                            # Reusable Terraform modules
│   ├── vnet/
│   ├── aks/
│   ├── keyvault/
│   └── workload-identity/              # UAMI + Federated Identity Credential + Key Vault RBAC
└── templates/
    ├── terraform-deploy.yaml           # Plan + environment-gated Apply template
    └── seed-keyvault-secrets.yaml      # Seeds Key Vault secrets via AKS Workload Identity Job
```

### Layer Breakdown

1. **`layers/01-network`** (`<env>-network.tfstate`)
   - Creates `vnet-rg` and `rg-security-hub`, plus the `infra-vnet` (`10.100.0.0/16`) and subnets via `modules/vnet`.
2. **`layers/02-aks`** (`<env>-aks.tfstate`)
   - Creates the AKS resource group (`var.aks_resource_group_name`) and private AKS cluster (`var.aks_cluster_name`) with OIDC issuer & Workload Identity enabled via `modules/aks`.
3. **`layers/03-vault`** (`<env>-vault.tfstate`)
   - Creates the Key Vault resource group, private Azure Key Vault + Private Endpoint via `modules/keyvault`.
   - Creates two least-privilege User-Assigned Managed Identities via `modules/workload-identity`:
     - **`kv_seeder_identity`** (`<env>-uami-retail-store-app`): `Key Vault Secrets Officer`, bound to `<env>-retail-store:<env>-sa-retail-store-app` for seeding secrets.
     - **`kv_seeder_identity_reader`** (`<env>-uami-retail-store-app-reader`): `Key Vault Secrets User`, bound to `<env>-retail-store:<env>-sa-retail-store-app-reader` for read-only cluster consumption (e.g., External Secrets Operator).

---

## Prerequisites

- **Terraform:** `1.9.8`
- **Azure CLI** (with `jq` for pipeline output parsing)
- **Azure Storage Backend:** Resource group, storage account, and blob container (`tfstate`) for remote state files (`<envName>-<layer>.tfstate`)
- **Azure DevOps Service Connection:** Configured with **Workload Identity Federation (OIDC)** (`ARM_USE_OIDC=true`) and permissions to manage the target subscription and remote state storage
- **Azure DevOps Environments:** Approval gates matching `development`, `staging`, and `production`

---

## CI/CD Pipeline (`azure-pipelines.yml`)

Triggered on changes to `layers/**`, `modules/**`, `environments/**`, `templates/**`, or `azure-pipelines.yml` across `dev`, `staging`, and `main`:

1. **`Validate` (all branches):** Runs `terraform fmt -check -recursive` and `terraform init -backend=false && terraform validate` across all three layers.
2. **`SecurityScan` (Pull Requests only):** Runs `aquasec/trivy:latest config` (`HIGH,CRITICAL`) and publishes `trivy-terraform.sarif` as a pipeline artifact.
3. **Environment Deployment (`dev` → `development`, `staging` → `staging`, `main` → `production`):**
   - `Deploy*_Network` → `Deploy*_AKS` → `Deploy*_KeyVault` (using `templates/terraform-deploy.yaml`: deterministic `tfplan` artifact + environment-gated `apply`)
   - `Deploy*_KeyVaultSecrets` (using `templates/seed-keyvault-secrets.yaml`)

---

## Secret Seeding Flow (`templates/seed-keyvault-secrets.yaml`)

Because both the AKS API server and Key Vault are private, Microsoft-hosted `ubuntu-24.04` agents cannot reach them directly over the VNet. `seed-keyvault-secrets.yaml` bridges this cleanly:

1. Reads `key_vault_name`, `uami_client_id`, `k8s_namespace`, `k8s_service_account_name`, `aks_cluster_name`, and `aks_resource_group_name` from `03-vault` Terraform outputs.
2. Renders a Kubernetes manifest (`Namespace`, annotated `ServiceAccount`, and `batch/v1` `Job` `kv-secret-seeder`).
3. Submits and monitors the Job via `az aks command invoke` over Azure's control-plane channel.
4. Inside AKS, the pod exchanges its projected Workload Identity token (`$AZURE_FEDERATED_TOKEN_FILE`) for an Entra ID access token and **idempotently** creates any missing environment-prefixed 24-character alphanumeric secrets:
   - `<env>-catalog-db-root-password`
   - `<env>-catalog-db-app-password`
   - `<env>-catalog-db-repl-password`
   - `<env>-orders-db-app-password`
   - `<env>-orders-db-superuser-password`
   - `<env>-rabbitmq-password`

---

## Running Locally (Validation & Manual Plan)

```bash
# Check formatting across the repo
terraform fmt -check -recursive

# Validate a layer without touching remote state
cd layers/03-vault
terraform init -backend=false
terraform validate
```

To run `plan` locally against remote state, ensure you are logged in with `az login` and pass your backend config and environment `.tfvars`:

```bash
cd layers/03-vault
terraform init \
  -backend-config="resource_group_name=<state-rg>" \
  -backend-config="storage_account_name=<state-sa>" \
  -backend-config="container_name=tfstate" \
  -backend-config="key=prod-vault.tfstate"

terraform plan -var-file="../../environments/prod.tfvars"
```
