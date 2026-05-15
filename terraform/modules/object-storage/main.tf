variable "folder_id" { type = string }
variable "labels"    { type = map(string) }

# Static credentials are required for the Loki S3 backend; create a
# service account, grant storage.editor and issue an access key.
resource "yandex_iam_service_account" "loki" {
  name      = "bench-loki-s3"
  folder_id = var.folder_id
}

resource "yandex_resourcemanager_folder_iam_member" "loki_storage" {
  folder_id = var.folder_id
  role      = "storage.editor"
  member    = "serviceAccount:${yandex_iam_service_account.loki.id}"
}

resource "yandex_iam_service_account_static_access_key" "loki" {
  service_account_id = yandex_iam_service_account.loki.id
  description        = "Loki S3 access key"
}

resource "yandex_storage_bucket" "loki_chunks" {
  # IAM grant has eventual consistency; without an explicit dependency
  # the bucket-create call lands before the role is enforced and
  # subsequent versioning/lifecycle calls hit a 403.
  depends_on = [yandex_resourcemanager_folder_iam_member.loki_storage]

  bucket     = "bench-loki-chunks"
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

resource "yandex_storage_bucket" "datasets" {
  depends_on = [yandex_resourcemanager_folder_iam_member.loki_storage]

  bucket     = "bench-datasets"
  access_key = yandex_iam_service_account_static_access_key.loki.access_key
  secret_key = yandex_iam_service_account_static_access_key.loki.secret_key
  anonymous_access_flags {
    read        = false
    list        = false
    config_read = false
  }
}

output "loki_chunks_bucket"     { value = yandex_storage_bucket.loki_chunks.bucket }
output "datasets_bucket"        { value = yandex_storage_bucket.datasets.bucket }
output "loki_access_key" {
  value     = yandex_iam_service_account_static_access_key.loki.access_key
  sensitive = true
}
output "loki_secret_key" {
  value     = yandex_iam_service_account_static_access_key.loki.secret_key
  sensitive = true
}
