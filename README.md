# terraform-azure

Use case for **decoupled Terraform state files**: infrastructure on Azure is split into independent *layers* (network → AKS → Key Vault), each with its own state file, deployed in order by an Azure DevOps multi-stage pipeline to `dev`, `staging` and `prod`.

Splitting state per layer keeps plans fast, limits blast radius (a change to Key Vault can never touch the network), and lets each layer be owned, reviewed and deployed on its own.

---

## Table of contents

- [Architecture](#architecture)
- [Repository structure](#repository-structure)
- [Prerequisites](#prerequisites)
- [Remote state backend](#remote-state-backend)
- [CI/CD pipeline](#cicd-pipeline)
  - [Triggers](#triggers)
  - [Pipeline variables](#pipeline-variables)
  - [Stages](#stages)
  - [Branch → environment mapping](#branch--environment-mapping)
- [Deploy template: `templates/terraform-deploy.yaml`](#deploy-template-templatesterraform-deployyaml)
  - [Parameters](#parameters)
  - [What the template does](#what-the-template-does)
  - [Usage example](#usage-example)
- [Secrets seeding and identities](#secrets-seeding-and-identities)
- [Running locally](#running-locally)
- [Adding a new layer](#adding-a-new-layer)
- [Design decisions](#design-decisions)
- [Known gotchas](#known-gotchas)
- [Further reading](#further-reading)

---

## Architecture

```
            ┌──────────────┐
            │   Validate   │  fmt + init -backend=false + validate (all layers)
            └──────┬───────┘
                   │
      ┌────────────┴────────────┐
      │ PR builds only          │ branch builds (dev / staging / main)
      ▼                         ▼
┌──────────────┐     ┌────────────────────────────────────────────┐
│ Trivy IaC    │     │ 01-network → 02-aks → 03-vault → KV secrets │
│ scan (SARIF) │     └────────────────────────────────────────────┘
└──────────────┘          one state file per layer, per environment
```

| Layer | Path | Purpose |
|-------|------|---------|
| 1 | `layers/01-network` | Networking foundation |
| 2 | `layers/02-aks` | Private AKS cluster: OIDC issuer, workload identity, Key Vault CSI add-on, NAT gateway egress |
| 3 | `layers/03-vault` | Azure Key Vault |
| – | `templates/seed-keyvault-secrets.yaml` | Post-deploy step that seeds Key Vault secrets for the cluster |

Each layer is deployed only after the previous one succeeded. Layers do **not** share state or read each other's state files: each layer looks up what it needs (e.g. the subnet) directly from the Azure Resource Manager API with `data` sources.

---

## Repository structure

```
.
├── azure-pipelines.yml        # Entry-point pipeline (validate, scan, per-env deploy chain)
├── templates/
│   ├── terraform-deploy.yaml  # Reusable Terraform deploy jobs (init/plan/apply)
│   └── seed-keyvault-secrets.yaml
├── layers/
│   ├── 01-network/            # Root module: network
│   ├── 02-aks/                # Root module: AKS
│   └── 03-vault/              # Root module: Key Vault
├── modules/                   # Reusable child modules consumed by the layers
├── environments/              # dev.tfvars, staging.tfvars, prod.tfvars
├── provider.tf
├── root.tf
├── variables.tf
└── .gitignore
```

---

## Prerequisites

- **Terraform** `1.9.8` (pinned in the pipeline via `terraformVersion`)
- **Azure subscription** and permission to create resources and role assignments
- **Azure DevOps** project with:
  - an **Azure Resource Manager service connection** (ideally workload identity federation / OIDC)
  - three **Environments** (`development`, `staging`, `production`); add approvals/checks on the ones you want gated
- **Storage account + container** for remote state (see below)
- Azure CLI (only for local runs)

---

## Remote state backend

State is stored in an Azure Storage Account using the `azurerm` backend. The pipeline passes backend settings at `terraform init` time, so no backend credentials or names are committed.

| Setting | Pipeline variable |
|---------|-------------------|
| Resource group | `storageAccountResourceGroup` |
| Storage account | `storageAccountName` |
| Container | `containerName` (`tfstate`) |

Every layer/environment combination gets its own state blob, which is what keeps the layers decoupled:

```
dev-network.tfstate    dev-aks.tfstate    dev-vault.tfstate
staging-network.tfstate  ...
prod-network.tfstate     ...
```

> Create the storage account and container once, outside of this repo's pipeline (chicken-and-egg: the pipeline needs the backend to exist before the first `init`).

---

## CI/CD pipeline

Defined in [`azure-pipelines.yml`](./azure-pipelines.yml). Runs on `ubuntu-24.04` Microsoft-hosted agents.

### Triggers

The pipeline runs on pushes to `dev`, `staging` and `main`, but only when something relevant changed:

```yaml
trigger:
  branches:
    include: [dev, main, staging]
  paths:
    include:
      - layers/**
      - modules/**
      - environments/**
      - templates/**
      - azure-pipelines.yml
```

### Pipeline variables

| Variable | Example | Description |
|----------|---------|-------------|
| `azureServiceConnectionName` | `azure` | Name of the Azure DevOps service connection |
| `storageAccountResourceGroup` | `sa` | Resource group holding the state storage account |
| `storageAccountName` | `<storage-account>` | State storage account |
| `containerName` | `tfstate` | Blob container for state files |
| `terraformVersion` | `1.9.8` | Terraform version installed on the agent |

Update these to match your own subscription before the first run.

### Stages

**1. `Validate`** – runs on every branch.
Installs the pinned Terraform version, then:
- `terraform fmt -check -recursive` (fails on unformatted code)
- `terraform init -backend=false` + `terraform validate` for `01-network`, `02-aks` and `03-vault`

**2. `SecurityScan`** – runs on **pull request** builds only (after `Validate`).
Runs [Trivy](https://trivy.dev) in config (IaC misconfiguration) mode against the repo for `HIGH` and `CRITICAL` findings, writes a SARIF report and publishes it as the `trivy-terraform-reports` artifact. Findings are raised as pipeline **warnings** and do not fail the build; flip the final `exit 0` to make it a hard gate.

**3. Deploy chain** – one chain per environment; only the chain matching the source branch runs.

| Order | Stage | Template | Layer |
|-------|-------|----------|-------|
| 1 | `Deploy<Env>_Network` | `terraform-deploy.yaml` | `layers/01-network` |
| 2 | `Deploy<Env>_AKS` | `terraform-deploy.yaml` | `layers/02-aks` |
| 3 | `Deploy<Env>_KeyVault` | `terraform-deploy.yaml` | `layers/03-vault` |
| 4 | `Deploy<Env>_KeyVaultSecrets` | `seed-keyvault-secrets.yaml` | `layers/03-vault` |

Each stage `dependsOn` the previous one with `condition: succeeded()`, so a failure in an earlier layer stops everything after it.

### Branch → environment mapping

| Branch | `environment` (Azure DevOps) | `envName` (Terraform) |
|--------|------------------------------|-----------------------|
| `dev` | `development` | `dev` |
| `staging` | `staging` | `staging` |
| `main` | `production` | `prod` |

The gate is `eq(variables['Build.SourceBranch'], 'refs/heads/<branch>')` on the first stage of each chain.

---

## Deploy template: `templates/terraform-deploy.yaml`

A reusable jobs template that runs Terraform for **one layer in one environment**. The entry pipeline calls it once per layer instead of repeating the Terraform steps.

### Parameters

| Parameter | Description |
|-----------|-------------|
| `layer` | Short layer name (`network`, `aks`, `vault`), used for naming jobs and state |
| `environment` | Azure DevOps **Environment** (`development`, `staging`, `production`); where approvals/checks are attached |
| `envName` | Short environment name (`dev`, `staging`, `prod`); selects the environment's variables and state key |
| `workingDir` | Directory of the layer to run Terraform in, e.g. `layers/01-network` |
| `azureServiceConnection` | Azure DevOps service connection used for authentication |
| `storageAccountResourceGroup` | Resource group of the state storage account |
| `storageAccountName` | State storage account name |
| `containerName` | State container name |
| `terraformVersion` | Terraform version to install |

### What the template does

Each call creates two jobs for the layer, so what gets applied is exactly what was planned.

**Plan job: `Plan_<layer>_<env>`**
1. Install Terraform at the pinned `terraformVersion`.
2. Scan the code with Trivy (security gate).
3. Authenticate with OIDC (see below).
4. `terraform init` against the `azurerm` backend, key `<env>-<layer>.tfstate`.
5. `terraform plan -input=false -out=<layer>.tfplan`; the full diff is printed to the console for review.
6. Publish the plan as the artifact `tfplan-<layer>-<env>`.

**Deploy job: `Deploy_<layer>_<env>`** (deployment job on the Azure DevOps `environment`)
1. Download `tfplan-<layer>-<env>`.
2. `terraform apply -input=false <layer>.tfplan`. No `-var-file` or `-var` flags are passed, so Terraform executes only the graph that was compiled and reviewed during plan.

**Approvals**

| Environment | Behaviour |
|-------------|-----------|
| `development`, `staging` | Plan artifact is applied automatically once validation and scans pass |
| `production` | **Manual approval check** on the Azure DevOps Environment pauses the run between Plan and Apply so a reviewer can audit the exact diff |

**Zero-secret authentication (OIDC / workload identity federation)**

No client secrets or certificates are stored anywhere; the service connection exchanges a short-lived federated token with Microsoft Entra ID on each run:

```bash
export ARM_CLIENT_ID=$servicePrincipalId
export ARM_OIDC_TOKEN=$idToken
export ARM_TENANT_ID=$tenantId
export ARM_USE_OIDC=true
export ARM_SUBSCRIPTION_ID=$(az account show --query id -o tsv)
```

`ARM_SUBSCRIPTION_ID` must be set explicitly, otherwise `init`, `plan` and `apply` fail.

### Usage example

```yaml
- stage: DeployDev_Network
  displayName: 'Deploy: Network (Dev)'
  dependsOn: Validate
  condition: and(succeeded(), eq(variables['Build.SourceBranch'], 'refs/heads/dev'))
  jobs:
    - template: templates/terraform-deploy.yaml
      parameters:
        layer: 'network'
        environment: 'development'
        envName: 'dev'
        workingDir: '$(System.DefaultWorkingDirectory)/layers/01-network'
        azureServiceConnection: '$(azureServiceConnectionName)'
        storageAccountResourceGroup: '$(storageAccountResourceGroup)'
        storageAccountName: '$(storageAccountName)'
        containerName: '$(containerName)'
        terraformVersion: '$(terraformVersion)'
```

---

## Secrets seeding and identities

Application secrets (database and RabbitMQ passwords) are generated **inside the cluster** and written straight to Key Vault. The values never pass through pipeline variables, logs or Terraform state.

### Identities

| Identity | Type | Used by | Access |
|----------|------|---------|--------|
| Pipeline service connection | Entra app with workload identity federation (OIDC) | Azure DevOps | Deploys the layers, reads state, runs `az aks command invoke` |
| `kv_seeder_identity` | User-assigned managed identity (UAMI) | `kv-secret-seeder` Job (ServiceAccount `sa-retail-store`, namespace `retail-store`) | Key Vault Secrets Officer on the vault (write) |
| `kv_seeder_identity_reader` | User-assigned managed identity (UAMI) | Read-only workloads (secrets reach pods through the AKS Key Vault CSI add-on) | Key Vault Secrets User on the vault (read) |
| AKS cluster identity | System-assigned managed identity | AKS control plane / cloud controller manager | Network Contributor on the AKS subnet (NAT gateway, load balancer and NSG rules for Traefik) |

Both UAMIs are created by the **workload-identity module**, which creates three resources:

- `azurerm_user_assigned_identity`: the Azure identity of the workload (outputs `client_id`, `principal_id`, `identity_id`)
- `azurerm_federated_identity_credential`: trusts tokens from the AKS OIDC issuer for one ServiceAccount (`subject = system:serviceaccount:<namespace>:<service_account_name>`, `audience = api://AzureADTokenExchange`)
- `azurerm_role_assignment`: grants the role given in `role_definition_name`, scoped to the Key Vault (`key_vault_id`)

Layer `03-vault` exposes `key_vault_name`, `uami_client_id`, `uami_principal_id`, `uami_reader_client_id` and `uami_reader_principal_id`. The seeding stage reads `key_vault_name` and `uami_client_id` from state.

Layer `03-vault` finds its inputs with ARM `data` sources: the VNet and the private-endpoint subnet (`snet-private-endpoints`) from layer 01, and the AKS cluster from layer 02.

### How seeding works (`templates/seed-keyvault-secrets.yaml`)

The Key Vault is reached over a private endpoint and the AKS API server is private, so a Microsoft-hosted agent can reach neither directly. The template works around this with `az aks command invoke`, which sends the commands through Azure Resource Manager instead of opening a network path to the cluster.

1. Install Terraform, authenticate with OIDC and run `terraform init` against the layer's state.
2. Read `key_vault_name` and `uami_client_id` from the outputs.
3. Render a manifest with `envsubst` containing a Namespace, a ServiceAccount annotated with `azure.workload.identity/client-id`, and the Job `kv-secret-seeder`.
4. `az aks command invoke` uploads the manifest, applies it, polls the Job for up to 180 seconds and prints pod diagnostics on failure.
5. The AKS Workload Identity webhook injects `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` and `AZURE_FEDERATED_TOKEN_FILE` into the pod. The pod runs `az login --federated-token`, then for each name in `secretNames` skips the secret if it exists (`[SKIP]`) or creates a random 24-character alphanumeric value from `/dev/urandom` (`[CREATE]`).
6. The step reads the remote `exitCode` from the JSON response and fails the stage if it is not 0 (`az aks command invoke` itself succeeds even when the Job fails).

Reruns are safe because existing secrets are never overwritten.

| Parameter | Default | Description |
|-----------|---------|-------------|
| `layer` | `vault` | Layer being deployed |
| `environment`, `envName` | – | Azure DevOps environment / short name |
| `workingDir` | – | Directory of the vault layer |
| `aksResourceGroup`, `aksClusterName` | – | Cluster the Job runs in |
| `namespace` | `retail-store` | Namespace for the Job and ServiceAccount |
| `serviceAccountName` | `sa-retail-store` | Must match the federated credential subject |
| `secretNames` | `catalog-db-root-password catalog-db-app-password catalog-db-repl-password orders-db-app-password orders-db-superuser-password rabbitmq-password` | Secrets to create (space or comma separated) |
| `azureServiceConnection`, `storageAccountResourceGroup`, `storageAccountName`, `containerName`, `terraformVersion` | – | Same as the deploy template |

---

## Running locally

```bash
az login
az account set --subscription <subscription-id>

cd layers/01-network
terraform init \
  -backend-config="resource_group_name=<state-rg>" \
  -backend-config="storage_account_name=<state-storage-account>" \
  -backend-config="container_name=tfstate" \
  -backend-config="key=<env>-<layer>.tfstate"

terraform plan
```

Validate everything the way CI does:

```bash
terraform fmt -check -recursive
for layer in layers/*/; do
  (cd "$layer" && terraform init -backend=false && terraform validate)
done
```

## Design decisions

**Layered state instead of a monolith.** One state file for VNet, AKS and Key Vault means a failed node pool change can lock or corrupt the networking foundation. Per-layer state keeps the blast radius to one layer.

**ARM lookups instead of `terraform_remote_state`.** Layer 2 needs the subnet from layer 1, but reading layer 1's state would require access to the state storage account and couples the layers. Instead:

```hcl
# layers/02-aks/main.tf
data "azurerm_subnet" "aks_nodes" {
  name                 = "snet-aks-nodes"
  virtual_network_name = "infra-vnet"
  resource_group_name  = "vnet-rg"
}
```

The identity running the layer only needs Azure RBAC `Reader` on the network resource group and no access to the raw state blob, so layers can even live in different repos or teams.

**Ordering lives in the pipeline.** Terraform's `depends_on` cannot cross state boundaries, so ordering is done with stage `dependsOn`/`condition: succeeded()`. If the network stage fails, the AKS stage never starts.

**Plan once, apply that plan.** A saved `.tfplan` is published as an artifact and applied unchanged, so infrastructure changing between review and apply cannot sneak extra changes in.

**AKS layer configuration.** `layers/02-aks` builds a private cluster with:

- `private_cluster_enabled = true`: the API server is only reachable inside the VNet (the reason the seeding stage uses `az aks command invoke`)
- `oidc_issuer_enabled` and `workload_identity_enabled`: pods get Azure identities through federated tokens, with no stored credentials
- `key_vault_secrets_provider` with `secret_rotation_enabled` (checked every 2 minutes): the built-in Key Vault CSI add-on mounts secrets into pods and can sync them into native Kubernetes Secrets, so no third-party operator such as External Secrets Operator is needed
- `outbound_type = "userAssignedNATGateway"` with the Azure CNI plugin, and service CIDR `172.16.0.0/16` kept separate from the VNet range
- a system-assigned cluster identity with **Network Contributor** on the AKS subnet, so the cloud controller manager can attach the NAT gateway and create the NSG rules for the Traefik load balancer
- a plain `default` node pool sized by `node_count` and `vm_size`. Node Auto-Provisioning and Karpenter are not configured in this repo.

**Quota cold start.** New subscriptions often have zero quota for common VM families. List what is available before choosing a region/SKU:

```powershell
$usage = az vm list-usage --location <region> -o json | ConvertFrom-Json
$usage | Where-Object { [int]$_.limit -gt 0 -and $_.name.value -like "*Family*" }
```

## Further reading

- [Part 1: Architecting Production Terraform on Azure: Decoupled Layers, Zero-Secret CI/CD](https://adminjournal.substack.com/p/architecting-production-terraform)
- [Part 2: Zero idle compute on private AKS](https://adminjournal.substack.com/p/part-2-zero-idle-compute-on-private)
