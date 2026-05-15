locals {
  bench_zone   = "ru-central1-a"
  bench_preset = "s3-c4-m16"
  labels = {
    project    = "hot-logs-bench-loki"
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

module "kubernetes" {
  source     = "./modules/kubernetes"
  network_id = module.network.vpc_id
  subnet_id  = module.network.subnet_id
  zone       = local.bench_zone
  folder_id  = var.folder_id
  labels     = local.labels
}

module "vms" {
  source     = "./modules/vms"
  subnet_id  = module.network.subnet_id
  zone       = local.bench_zone
  ssh_pubkey = var.ssh_pubkey
  folder_id  = var.folder_id
  labels     = local.labels
}
