output "k8s_cluster_id" {
  value = module.kubernetes.cluster_id
}
output "k8s_node_group_id" {
  value = module.kubernetes.node_group_id
}
output "driver_internal_ip" {
  value = module.vms.driver_internal_ip
}
output "driver_external_ip" {
  description = "Public IP of bench-loki-driver — SSH bastion"
  value       = module.vms.driver_external_ip
}
output "loadgen_internal_ip" {
  value = module.vms.loadgen_internal_ip
}
output "loki_chunks_bucket" {
  value = module.object_storage.loki_chunks_bucket
}
output "loki_access_key" {
  value     = module.object_storage.loki_access_key
  sensitive = true
}
output "loki_secret_key" {
  value     = module.object_storage.loki_secret_key
  sensitive = true
}
