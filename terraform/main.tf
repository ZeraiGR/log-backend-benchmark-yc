# Root module — wires the seven groups of resources defined in §4.1.

locals {
  bench_zone   = "ru-central1-a"
  bench_preset = "s3-c4-m16"
  disk_type    = "network-ssd"
  # Reduced from the thesis spec (200 GB) to fit a default ~400 GB
  # network-ssd quota. Sufficient for the F2=10 GB volume factor with
  # comfortable headroom; F2=100 GB would not fit and must either skip
  # this stand or use a quota increase.
  disk_size_gb = 100
  labels = {
    project    = "hot-logs-bench"
    managed_by = "terraform"
  }
}

module "network" {
  source = "./modules/network"
  zone   = local.bench_zone
  labels = local.labels
}

module "object_storage" {
  source    = "./modules/object-storage"
  folder_id = var.folder_id
  labels    = local.labels
}

module "opensearch" {
  source         = "./modules/opensearch"
  network_id     = module.network.vpc_id
  subnet_id      = module.network.subnet_id
  zone           = local.bench_zone
  preset         = local.bench_preset
  disk_type      = local.disk_type
  disk_size_gb   = local.disk_size_gb
  admin_password = var.opensearch_admin_password
  labels         = local.labels
}

module "clickhouse" {
  source         = "./modules/clickhouse"
  network_id     = module.network.vpc_id
  subnet_id      = module.network.subnet_id
  zone           = local.bench_zone
  preset         = local.bench_preset
  disk_type      = local.disk_type
  disk_size_gb   = local.disk_size_gb
  admin_password = var.clickhouse_admin_password
  labels         = local.labels
}

module "ydb" {
  source     = "./modules/ydb"
  network_id = module.network.vpc_id
  subnet_ids = module.network.all_subnet_ids
  labels     = local.labels
}

module "kubernetes" {
  source     = "./modules/kubernetes"
  network_id = module.network.vpc_id
  subnet_id  = module.network.subnet_id
  zone       = local.bench_zone
  folder_id  = var.folder_id
  labels     = local.labels
}

module "vms" {
  source                  = "./modules/vms"
  subnet_id               = module.network.subnet_id
  zone                    = local.bench_zone
  ssh_pubkey              = var.ssh_pubkey
  folder_id               = var.folder_id
  driver_public_ip        = var.driver_public_ip
  driver_console_password = var.driver_console_password
  labels                  = local.labels
}
