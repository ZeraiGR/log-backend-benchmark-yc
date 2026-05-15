variable "network_id" { type = string }
variable "subnet_id"  { type = string }
variable "zone"       { type = string }
variable "folder_id"  { type = string }
variable "labels"     { type = map(string) }

resource "yandex_iam_service_account" "k8s" {
  name = "bench-loki-k8s-sa"
}

resource "yandex_resourcemanager_folder_iam_member" "k8s_clusters_agent" {
  folder_id = var.folder_id
  role      = "k8s.clusters.agent"
  member    = "serviceAccount:${yandex_iam_service_account.k8s.id}"
}

resource "yandex_resourcemanager_folder_iam_member" "k8s_vpc_admin" {
  folder_id = var.folder_id
  role      = "vpc.publicAdmin"
  member    = "serviceAccount:${yandex_iam_service_account.k8s.id}"
}

resource "yandex_resourcemanager_folder_iam_member" "k8s_images_puller" {
  folder_id = var.folder_id
  role      = "container-registry.images.puller"
  member    = "serviceAccount:${yandex_iam_service_account.k8s.id}"
}

resource "yandex_kubernetes_cluster" "bench" {
  depends_on = [
    yandex_resourcemanager_folder_iam_member.k8s_clusters_agent,
    yandex_resourcemanager_folder_iam_member.k8s_vpc_admin,
    yandex_resourcemanager_folder_iam_member.k8s_images_puller,
  ]
  name       = "bench-loki-k8s"
  network_id = var.network_id

  master {
    version = "1.33"
    zonal {
      zone      = var.zone
      subnet_id = var.subnet_id
    }
    public_ip = true
  }
  service_account_id      = yandex_iam_service_account.k8s.id
  node_service_account_id = yandex_iam_service_account.k8s.id
  release_channel         = "STABLE"
  labels                  = var.labels
}

resource "yandex_kubernetes_node_group" "loki" {
  cluster_id = yandex_kubernetes_cluster.bench.id
  name       = "loki-nodes"
  version    = "1.33"

  instance_template {
    resources {
      cores         = 4
      memory        = 16
      core_fraction = 100
    }
    boot_disk {
      type = "network-ssd"
      size = 30
    }
    network_interface {
      subnet_ids = [var.subnet_id]
      nat        = false
    }
  }
  scale_policy {
    fixed_scale { size = 3 }
  }
  allocation_policy {
    location { zone = var.zone }
  }
}

output "cluster_id"       { value = yandex_kubernetes_cluster.bench.id }
output "cluster_endpoint" { value = yandex_kubernetes_cluster.bench.master[0].external_v4_endpoint }
output "node_group_id"    { value = yandex_kubernetes_node_group.loki.id }
