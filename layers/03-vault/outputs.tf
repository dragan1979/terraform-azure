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


