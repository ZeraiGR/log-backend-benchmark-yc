variable "network_id" { type = string }
variable "subnet_ids" { type = list(string) }
variable "labels"     { type = map(string) }

resource "yandex_ydb_database_dedicated" "bench" {
  name               = "bench-ydb"
  network_id         = var.network_id
  subnet_ids         = var.subnet_ids
  resource_preset_id = "medium"

  scale_policy {
    fixed_scale {
      size = 3
    }
  }

  storage_config {
    group_count     = 1
    storage_type_id = "ssd"
  }

  location {
    region {
      id = "ru-central1"
    }
  }

  labels = var.labels
}

output "endpoint" {
  value = yandex_ydb_database_dedicated.bench.ydb_full_endpoint
}

output "database_path" {
  value = yandex_ydb_database_dedicated.bench.database_path
}
