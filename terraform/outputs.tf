output "opensearch_host" {
  value = module.opensearch.host
}

output "clickhouse_host" {
  value = module.clickhouse.host
}

output "ydb_endpoint" {
  value = module.ydb.endpoint
}

output "ydb_database" {
  value = module.ydb.database_path
}

output "k8s_cluster_id" {
  value = module.kubernetes.cluster_id
}

output "loki_chunks_bucket" {
  value = module.object_storage.loki_chunks_bucket
}

output "load_gen_ip" {
  value = module.vms.load_gen_internal_ip
}

output "otelcol_ip" {
  value = module.vms.otelcol_internal_ip
}

output "ydb_adapter_ip" {
  value = module.vms.ydb_adapter_internal_ip
}

output "driver_internal_ip" {
  value = module.vms.driver_internal_ip
}

output "driver_external_ip" {
  description = "Public IP of bench-driver — SSH bastion for the entire stand"
  value       = module.vms.driver_external_ip
}
