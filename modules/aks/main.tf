resource "azurerm_kubernetes_cluster" "aks" {
  name                = var.cluster_name
  location            = var.location
  resource_group_name = var.resource_group_name
  dns_prefix          = var.dns_prefix
  # Gives AKS cluster a cryptographic ID card so Azure Entra ID knows cluster is legitimate.
  oidc_issuer_enabled = true
  # Allows individual pods  to securely injects the secure Azure tokens into pods.
  workload_identity_enabled = true
  private_cluster_enabled   = true

  # If you set default_node_pools = "Auto", AKS creates a single catch-all default NodePool
  # that allows aggressive bin-packing (WhenEmptyOrUnderutilized) and has no taints.
  # Because 4 database pods (orders-db, catalog-db, carts-redis, checkout-redis, rabbitmq) 
  # and 5 stateless microservices share that pool, Karpenter could evict and consolidate a VM
  # holding an active PostgreSQL pod and its attached Azure Managed Disk just to save memory.
  # Setting default_node_pools = "None" gives Argo CD a clean slate to sync two tailored NodePool
  # YAML files from Git:
  # stateful-pool: Tainted (workload=stateful:NoSchedule), restricted to On-Demand VMs, with
  # consolidationPolicy: WhenEmpty so Karpenter never disrupts running database pods.
  # stateless-pool: Untainted, with consolidationPolicy: WhenEmptyOrUnderutilized so Karpenter packs
  # 5 microservices onto the smallest, cheapest VMs automatically.
  # default_node_pools = "None" stops Azure from creating pre-baked node pools, Terraform never sets
  # vm_size for microservices or databases.
  # Instead, put a NodePool YAML manifest in Argo CD GitOps repository, and Argo CD syncs it into AKS so
  # Karpenter knows which VM sizes it is allowed to spin up
  # Enables AKS Node Auto-Provisioning (managed Karpenter)

  # Setting default_node_pools = "None" lets you manage custom NodePools via GitOps
  node_provisioning_profile {
    mode               = "Auto"
    default_node_pools = "None"
  }
  # Instead of using a third-party tool like ESO, Azure has a built-in add-on for AKS that mounts Key Vault secrets directly
  # into pods as a volume.
  # When retail app pod boots up, the CSI driver uses its built-in feature to automatically sync the Key Vault secret into a native Kubernetes Secret right before the pod starts.
  # The CSI driver has a built-in feature to automatically sync the Key Vault secret into a native Kubernetes Secret right before the pod starts.
  key_vault_secrets_provider {
    secret_rotation_enabled  = true
    secret_rotation_interval = "2m" # Automatically checks KV for new values every 2 mins
  }

  # System pool dedicated to CoreDNS, Cilium, and cluster controllers

  default_node_pool {
    name           = "system"
    node_count     = var.node_count
    vm_size        = var.vm_size
    vnet_subnet_id = var.subnet_id
    # Blocks regular workloads from landing on the system node: Any pod without a matching 
    # CriticalAddonsOnly=true toleration is rejected by the Kubernetes scheduler. 
    # None of 5 microservices, databases, or message brokers can accidentally schedule onto system
    # node—forcing them to stay Pending so Karpenter provisions dedicated worker VMs for them instead.
    # Core cluster components managed by Azure—such as CoreDNS, metrics-server, Cilium networking agents, 
    # and the Azure Key Vault Secrets Provider CSI driver—already include the CriticalAddonsOnly=true toleration by default, so they run undisturbed on the system pool.
    # Isolating DNS, networking, and Argo CD onto a dedicated system node ensures that a memory spike or runaway pod in your microservices or databases cannot starve critical cluster controllers.
    only_critical_addons_enabled = true
    # Because Karpenter manages all of worker nodes via NodePool CRDs, this Terraform upgrade_settings block
    # applies only to fixed system node, pool—worker node upgrades and replacements are governed by the disruption settings in Karpenter manifests.)
    upgrade_settings {
      # Sets how many minutes AKS waits for pods to gracefully exit after cordoning an old node before forcing termination. 
      # Leaving it at 0 uses AKS's default rapid drain behavior, which works well for system pool because CoreDNS, Cilium, and Argo CD are stateless controllers that restart cleanly on the surge node.
      drain_timeout_in_minutes = 0
      # Sets how many extra "surge" VMs AKS can spin up above configured node_count before draining and 
      # deleting an old node. AKS always rounds percentages up to the nearest whole node (minimum 1)—so even on a 1-node system pool, 10% rounds up to 1 temporary surge node. During an upgrade, AKS provisions 1 new VM first, shifts CoreDNS, Cilium, and Argo CD onto it, and only then deletes the old VM (ensuring zero downtime, provided you have enough Azure vCPU quota for +1 temporary node).
      max_surge = "10%"
      # Sets a cool-down wait time after one node finishes upgrading before AKS starts upgrading the next node in the pool. At 0, AKS moves immediately from one node to the next for the fastest possible upgrade, rather than pausing to observe metrics between
      node_soak_duration_in_minutes = 0
    }
  }

  identity {
    type = "SystemAssigned"
  }
  # Use the NAT Gateway.Azure CNI Overlay + Cilium is required for AKS Node Auto-Provisioning (Karpenter)
  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_data_plane  = "cilium"
    network_policy      = "cilium"
    outbound_type       = "userAssignedNATGateway"
    # This puts internal K8s services on a totally different range than VNET,used for internal cluster communication and service discovery
    service_cidr   = "172.16.0.0/16"
    dns_service_ip = "172.16.0.10"
  }
  tags = var.tags
}

# To attach Traefik Load Balancer and to edit AKS security group, the AKS identity must have Network Contributor role on the subnet.
# This allows AKS to assign NAT gateway to the cluster for outbound traffic. 
# This is needed so Azure CCM can create the necessary NSG rules to allow traffic to the Traefik Load Balancer.
resource "azurerm_role_assignment" "aks_subnet_network_contributor" {
  scope                = var.subnet_id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_kubernetes_cluster.aks.identity[0].principal_id
}