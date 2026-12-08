variable "resource_group_name" {
  default = ""
  type    = string

}

variable "oidc_issuer_url" {
  default = ""
  type    = string

}

variable "namespace" {
  description = "AKS namespace where resources will be deployed"
  default     = "retail-store"
  type        = string
}

variable "service_account_name" {
  description = "AKS service account who represents AKS cluster in front of Entra ID"
  default     = "sa-retail-store"
  type        = string
}

variable "key_vault_id" {
  default = ""
  type    = string
}

variable "role_definition_name" {
  default = "Key Vault Secrets Officer"
  type    = string
}

variable "tags" {
  type        = map(string)
  description = "A mapping of tags to assign to the resources"
  default     = {}
}

variable "name" {
  type        = string
  description = "The name of the User Assigned Managed Identity"
}

variable "location" {
  type        = string
  description = "The Azure region where the resources will be created"
}