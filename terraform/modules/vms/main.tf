variable "subnet_id"  { type = string }
variable "zone"       { type = string }
variable "ssh_pubkey" {
  # Accepts either a single SSH pubkey line or a multi-line value
  # (one key per line, blank lines and `#`-comments allowed). Used to
  # add the operator's laptop key plus any internal keys (e.g. the one
  # bench-driver generates so it can scp/ssh to peer VMs).
  type = string
}
variable "folder_id" { type = string }
variable "driver_public_ip" {
  type    = bool
  default = true
}
variable "driver_console_password" {
  type      = string
  default   = ""
  sensitive = true
}
variable "labels" { type = map(string) }

# Service account used by bench-driver to talk to YDB (and any other
# YC service that requires authentication). Granted ydb.editor and
# storage.viewer on the parent folder.
resource "yandex_iam_service_account" "driver" {
  name = "bench-driver-sa"
}

resource "yandex_resourcemanager_folder_iam_member" "driver_ydb" {
  folder_id = var.folder_id
  role      = "ydb.editor"
  member    = "serviceAccount:${yandex_iam_service_account.driver.id}"
}

resource "yandex_resourcemanager_folder_iam_member" "driver_storage" {
  folder_id = var.folder_id
  role      = "storage.viewer"
  member    = "serviceAccount:${yandex_iam_service_account.driver.id}"
}

# Service account used by bench-ydb-adapter to BulkUpsert into YDB
# via instance-metadata credentials.
resource "yandex_iam_service_account" "ydb_adapter" {
  name = "bench-ydb-adapter-sa"
}

resource "yandex_resourcemanager_folder_iam_member" "ydb_adapter_ydb" {
  folder_id = var.folder_id
  role      = "ydb.editor"
  member    = "serviceAccount:${yandex_iam_service_account.ydb_adapter.id}"
}

# Ubuntu 22.04 LTS Yandex image family. Pin if a specific build is needed.
data "yandex_compute_image" "ubuntu" {
  family = "ubuntu-2204-lts"
}

locals {
  # Split var.ssh_pubkey into individual keys, dropping blank/comment lines.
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

  # Driver gets the console-password block too when one is provided so
  # the operator can log in over the YC serial console without
  # allocating a public IP.
  driver_user_data = var.driver_console_password == "" ? local.user_data : <<-EOT
    #cloud-config
    users:
      - name: ubuntu
        sudo: ALL=(ALL) NOPASSWD:ALL
        shell: /bin/bash
        ssh_authorized_keys:
    ${local.ssh_keys_yaml}
    chpasswd:
      expire: false
      list: |
        ubuntu:${var.driver_console_password}
    ssh_pwauth: false
  EOT
}

resource "yandex_compute_instance" "load_gen" {
  name        = "bench-load-gen"
  zone        = var.zone
  hostname    = "load-gen"
  platform_id = "standard-v3"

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
    nat       = false
  }

  metadata = {
    user-data = local.user_data
  }

  labels = var.labels
}

resource "yandex_compute_instance" "otelcol" {
  name        = "bench-otelcol"
  zone        = var.zone
  hostname    = "otelcol"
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

resource "yandex_compute_instance" "driver" {
  name               = "bench-driver"
  zone               = var.zone
  hostname           = "driver"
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

  # Driver public IP is OPTIONAL. When driver_public_ip = false (the
  # default), no external IP is allocated anywhere — zero units of the
  # vpc.externalAddressesCreation.rate quota are consumed. Operator
  # then logs in via YC serial console using driver_console_password.
  # When true, an ephemeral one-to-one NAT is allocated so the laptop
  # can ssh in directly.
  network_interface {
    subnet_id = var.subnet_id
    nat       = var.driver_public_ip
  }

  metadata = {
    user-data          = local.driver_user_data
    serial-port-enable = "1"
  }

  labels = var.labels
}

resource "yandex_compute_instance" "ydb_adapter" {
  name               = "bench-ydb-adapter"
  zone               = var.zone
  hostname           = "ydb-adapter"
  platform_id        = "standard-v3"
  service_account_id = yandex_iam_service_account.ydb_adapter.id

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
    nat       = false
  }

  metadata = {
    user-data = local.user_data
  }

  labels = var.labels
}

output "load_gen_internal_ip"    { value = yandex_compute_instance.load_gen.network_interface[0].ip_address }
output "otelcol_internal_ip"     { value = yandex_compute_instance.otelcol.network_interface[0].ip_address }
output "driver_internal_ip"      { value = yandex_compute_instance.driver.network_interface[0].ip_address }
output "driver_external_ip"      { value = yandex_compute_instance.driver.network_interface[0].nat_ip_address }
output "ydb_adapter_internal_ip" { value = yandex_compute_instance.ydb_adapter.network_interface[0].ip_address }
