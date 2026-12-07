environment             = "prod"
aks_cluster_name        = "prod-retail-store-aks"
aks_resource_group_name = "aks-resource-group"
region                  = "italynorth"
extra_tags = {
  CostCenter  = "core-retail-prod"
  Criticality = "tier-1"
  Compliance  = "pci-dss"
}