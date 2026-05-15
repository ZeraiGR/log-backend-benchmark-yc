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

resource "yandex_mdb_clickhouse_cluster" "bench" {
  name        = "bench-clickhouse"
  environment = "PRODUCTION"
  network_id  = var.network_id
  version     = "26.3"

  clickhouse {
    resources {
      resource_preset_id = var.preset
      disk_type_id       = var.disk_type
      disk_size          = var.disk_size_gb
    }
    config {
      log_level                       = "WARNING"
      max_connections                 = 128
      max_concurrent_queries          = 128
      background_pool_size            = 16

      merge_tree {
        max_bytes_to_merge_at_max_space_in_pool = 161061273600
      }
    }
  }

  host {
    type      = "CLICKHOUSE"
    zone      = var.zone
    subnet_id = var.subnet_id
  }

  labels = var.labels

  # Database/user inline blocks were deprecated in provider 0.13x in
  # favour of dedicated resources (yandex_mdb_clickhouse_database/user).
  # Inline ones still work but trigger maintenance churn on every plan;
  # keeping them here would have us re-creating the user every apply.
  lifecycle {
    ignore_changes = [database, user]
  }
}

resource "yandex_mdb_clickhouse_database" "bench" {
  cluster_id = yandex_mdb_clickhouse_cluster.bench.id
  name       = "bench"
}

resource "yandex_mdb_clickhouse_user" "bench" {
  cluster_id = yandex_mdb_clickhouse_cluster.bench.id
  name       = "bench"
  password   = var.admin_password
  permission {
    database_name = yandex_mdb_clickhouse_database.bench.name
  }
}

output "host" {
  value = yandex_mdb_clickhouse_cluster.bench.host[0].fqdn
}
output "cluster_id" {
  value = yandex_mdb_clickhouse_cluster.bench.id
}
output "database" {
  value = yandex_mdb_clickhouse_database.bench.name
}
output "user" {
  value = yandex_mdb_clickhouse_user.bench.name
}
