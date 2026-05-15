variable "network_id"     { type = string }
variable "subnet_id"      { type = string }
variable "zone"           { type = string }
variable "preset"         { type = string }
variable "disk_type"      { type = string }
variable "disk_size_gb"   { type = number }
variable "admin_password" {
  type      = string
  sensitive = true
}
variable "labels"         { type = map(string) }

resource "yandex_mdb_opensearch_cluster" "bench" {
  name        = "bench-opensearch"
  environment = "PRODUCTION"
  network_id  = var.network_id

  config {
    version        = "3.5"
    admin_password = var.admin_password

    opensearch {
      node_groups {
        name             = "hot"
        assign_public_ip = false
        hosts_count      = 1
        zone_ids         = [var.zone]
        subnet_ids       = [var.subnet_id]
        roles            = ["DATA", "MANAGER"]
        resources {
          resource_preset_id = var.preset
          disk_type_id       = var.disk_type
          disk_size          = var.disk_size_gb * 1024 * 1024 * 1024
        }
      }
    }
  }

  maintenance_window {
    type = "ANYTIME"
  }

  labels = var.labels
}

output "host" {
  value = yandex_mdb_opensearch_cluster.bench.hosts[0].fqdn
}
output "cluster_id" {
  value = yandex_mdb_opensearch_cluster.bench.id
}
