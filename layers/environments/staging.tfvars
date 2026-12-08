environment             = "staging"
aks_cluster_name        = "staging-retail-store-aks"
aks_resource_group_name = "aks-resource-group"
region                  = "italynorth"

extra_tags = {
  Criticality = "tier-3"
  Compliance  = "pci-dss"
}