variable "folder_id" { type = string }
variable "labels"    { type = map(string) }

# SA + static access key for Loki S3 backend (chunks).
resource "yandex_iam_service_account" "loki" {
  name      = "bench-loki-s3-v2"
  folder_id = var.folder_id
}

resource "yandex_resourcemanager_folder_iam_member" "loki_storage" {
  folder_id = var.folder_id
  role      = "storage.editor"
  member    = "serviceAccount:${yandex_iam_service_account.loki.id}"
}

resource "yandex_iam_service_account_static_access_key" "loki" {
  service_account_id = yandex_iam_service_account.loki.id
  description        = "Loki S3 access key (bench-v2)"
}

resource "yandex_storage_bucket" "loki_chunks" {
  depends_on = [yandex_resourcemanager_folder_iam_member.loki_storage]
  bucket     = "bench-loki-chunks-v2"
  access_key = yandex_iam_service_account_static_access_key.loki.access_key
  secret_key = yandex_iam_service_account_static_access_key.loki.secret_key
  anonymous_access_flags {
    read        = false
    list        = false
    config_read = false
  }
  lifecycle_rule {
    id      = "expire-7d"
    enabled = true
    expiration {
      days = 8
    }
  }
}

output "loki_chunks_bucket" { value = yandex_storage_bucket.loki_chunks.bucket }
output "loki_access_key" {
  value     = yandex_iam_service_account_static_access_key.loki.access_key
  sensitive = true
}
output "loki_secret_key" {
  value     = yandex_iam_service_account_static_access_key.loki.secret_key
  sensitive = true
}
