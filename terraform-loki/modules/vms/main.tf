variable "subnet_id"  { type = string }
variable "zone"       { type = string }
variable "ssh_pubkey" { type = string }
variable "folder_id"  { type = string }
variable "labels"     { type = map(string) }

# Driver SA — storage.viewer is enough; Loki experiment doesn't need
# YDB or anything else from YC IAM at query time.
resource "yandex_iam_service_account" "driver" {
  name = "bench-loki-driver-sa"
}
resource "yandex_resourcemanager_folder_iam_member" "driver_storage" {
  folder_id = var.folder_id
  role      = "storage.viewer"
  member    = "serviceAccount:${yandex_iam_service_account.driver.id}"
}
resource "yandex_resourcemanager_folder_iam_member" "driver_k8s" {
  folder_id = var.folder_id
  role      = "k8s.viewer"
  member    = "serviceAccount:${yandex_iam_service_account.driver.id}"
}

data "yandex_compute_image" "ubuntu" {
  family = "ubuntu-2204-lts"
}

locals {
  ssh_keys = [
    for k in split("\n", var.ssh_pubkey) :
    trimspace(k)
    if trimspace(k) != "" && !startswith(trimspace(k), "#")
  ]
  ssh_keys_yaml = join("\n", [for k in local.ssh_keys : "      - ${k}"])
  user_data = <<-EOT
    #cloud-config
    users:
      - name: ubuntu
        sudo: ALL=(ALL) NOPASSWD:ALL
        shell: /bin/bash
        ssh_authorized_keys:
    ${local.ssh_keys_yaml}
  EOT
}

# Load generator + OTel Collector co-located. Per §3.1.2 isolation
# principle, generator must not share CPU with the query path: driver
# is on a separate VM.
resource "yandex_compute_instance" "loadgen" {
  name        = "bench-loki-loadgen"
  zone        = var.zone
  hostname    = "loki-loadgen"
  platform_id = "standard-v3"
  resources {
    cores  = 4
    memory = 8
  }
  boot_disk {
    initialize_params {
      image_id = data.yandex_compute_image.ubuntu.id
      size     = 20
      type     = "network-ssd"
    }
  }
  network_interface {
    subnet_id = var.subnet_id
    nat       = false
  }
  metadata = {
    user-data = local.user_data
  }
  labels = var.labels
}

# Driver: runs Q1-Q4 against Loki. Public IP for operator SSH access.
resource "yandex_compute_instance" "driver" {
  name               = "bench-loki-driver"
  zone               = var.zone
  hostname           = "loki-driver"
  platform_id        = "standard-v3"
  service_account_id = yandex_iam_service_account.driver.id
  resources {
    cores  = 2
    memory = 4
  }
  boot_disk {
    initialize_params {
      image_id = data.yandex_compute_image.ubuntu.id
      size     = 20
      type     = "network-ssd"
    }
  }
  network_interface {
    subnet_id = var.subnet_id
    nat       = true
  }
  metadata = {
    user-data = local.user_data
  }
  labels = var.labels
}

output "loadgen_internal_ip" { value = yandex_compute_instance.loadgen.network_interface[0].ip_address }
output "driver_internal_ip"  { value = yandex_compute_instance.driver.network_interface[0].ip_address }
output "driver_external_ip"  { value = yandex_compute_instance.driver.network_interface[0].nat_ip_address }
