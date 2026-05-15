variable "zone"   { type = string }
variable "labels" { type = map(string) }

resource "yandex_vpc_network" "bench" {
  name   = "bench-vpc"
  labels = var.labels
}

# Primary subnet in the experiment's zone. All single-zone resources
# (managed clusters, VMs) attach here.
resource "yandex_vpc_subnet" "bench" {
  name           = "bench-subnet-a"
  zone           = "ru-central1-a"
  network_id     = yandex_vpc_network.bench.id
  v4_cidr_blocks = ["10.10.0.0/24"]
  route_table_id = yandex_vpc_route_table.egress.id
  labels         = var.labels
}

# YDB dedicated databases require subnets in every zone of the region
# even when the actual workload is single-zone. Provide thin /24
# subnets in b and d to satisfy the API.
resource "yandex_vpc_subnet" "bench_b" {
  name           = "bench-subnet-b"
  zone           = "ru-central1-b"
  network_id     = yandex_vpc_network.bench.id
  v4_cidr_blocks = ["10.10.1.0/24"]
  route_table_id = yandex_vpc_route_table.egress.id
  labels         = var.labels
}

resource "yandex_vpc_subnet" "bench_d" {
  name           = "bench-subnet-d"
  zone           = "ru-central1-d"
  network_id     = yandex_vpc_network.bench.id
  v4_cidr_blocks = ["10.10.2.0/24"]
  route_table_id = yandex_vpc_route_table.egress.id
  labels         = var.labels
}

# Egress-only NAT gateway. Lets VMs without external IPs reach the
# internet (apt install, Go module downloads, otelcol-contrib release
# tarball, etc.). With this in place we can keep every VM behind NAT
# and avoid the vpc.externalAddressesCreation.rate quota completely.
resource "yandex_vpc_gateway" "egress_nat" {
  name = "bench-egress-nat"
  shared_egress_gateway {}
  labels = var.labels
}

resource "yandex_vpc_route_table" "egress" {
  name       = "bench-egress-rt"
  network_id = yandex_vpc_network.bench.id

  static_route {
    destination_prefix = "0.0.0.0/0"
    gateway_id         = yandex_vpc_gateway.egress_nat.id
  }

  labels = var.labels
}

resource "yandex_vpc_security_group" "bench" {
  name        = "bench-sg"
  description = "Permissive intra-VPC traffic, SSH from anywhere"
  network_id  = yandex_vpc_network.bench.id

  ingress {
    description    = "SSH"
    protocol       = "TCP"
    port           = 22
    v4_cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description    = "Intra-VPC"
    protocol       = "ANY"
    v4_cidr_blocks = ["10.10.0.0/16"]
  }

  egress {
    description    = "All egress"
    protocol       = "ANY"
    v4_cidr_blocks = ["0.0.0.0/0"]
  }

  labels = var.labels
}

output "vpc_id"            { value = yandex_vpc_network.bench.id }
output "subnet_id"         { value = yandex_vpc_subnet.bench.id }
output "subnet_id_b"       { value = yandex_vpc_subnet.bench_b.id }
output "subnet_id_d"       { value = yandex_vpc_subnet.bench_d.id }
output "all_subnet_ids" {
  value = [
    yandex_vpc_subnet.bench.id,
    yandex_vpc_subnet.bench_b.id,
    yandex_vpc_subnet.bench_d.id,
  ]
}
output "security_group_id" { value = yandex_vpc_security_group.bench.id }
