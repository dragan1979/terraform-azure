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
- [Secrets seeding template](#secrets-seeding-template)
- [Running locally](#running-locally)
- [Adding a new layer](#adding-a-new-layer)
- [Known gotchas](#known-gotchas)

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
| 2 | `layers/02-aks` | AKS cluster |
| 3 | `layers/03-vault` | Azure Key Vault |
| – | `templates/seed-keyvault-secrets.yaml` | Post-deploy step that seeds Key Vault secrets for the cluster |

Each layer is deployed only after the previous one succeeded. Layers read each other's outputs via remote state / data sources instead of sharing a single state file.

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
├── environments/              # Per-environment configuration (dev / staging / prod)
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

Every layer/environment combination gets its own state blob, which is what keeps the layers decoupled.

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

<!-- Review this section against templates/terraform-deploy.yaml and adjust step names/details to match. -->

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

1. **Install Terraform** at the pinned `terraformVersion`.
2. **Authenticate to Azure** through the service connection (OIDC / federated token). The subscription is set explicitly (`ARM_SUBSCRIPTION_ID`) so `init`, `plan` and `apply` do not fail with a missing-subscription error.
3. **`terraform init`** with the `azurerm` backend configured from the storage parameters.
4. **`terraform plan`** for the selected environment, saved to a plan file.
5. **Publish the plan** as a pipeline artifact so what gets applied is exactly what was reviewed.
6. **Approval gate**: the apply runs as a *deployment job* against the Azure DevOps `environment`, so approvals/checks configured on that environment pause the run.
7. **`terraform apply`** of the saved plan.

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

## Secrets seeding template

`templates/seed-keyvault-secrets.yaml` runs after the Key Vault layer is deployed and populates the vault for the AKS workload. It takes the same parameters as the deploy template plus:

| Parameter | Description |
|-----------|-------------|
| `aksResourceGroup` | Resource group of the AKS cluster |
| `aksClusterName` | AKS cluster name, e.g. `prod-retail-store-aks` |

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
  -backend-config="key=<layer>-<env>.tfstate"

terraform plan
```

Validate everything the way CI does:

```bash
terraform fmt -check -recursive
for layer in layers/*/; do
  (cd "$layer" && terraform init -backend=false && terraform validate)
done
```
