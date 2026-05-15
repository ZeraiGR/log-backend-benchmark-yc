variable "zone"   { type = string }
variable "labels" { type = map(string) }

resource "yandex_vpc_network" "bench" {
  name   = "bench-loki-vpc"
  labels = var.labels
}

resource "yandex_vpc_gateway" "egress_nat" {
  name = "bench-loki-egress-nat"
  shared_egress_gateway {}
  labels = var.labels
}

resource "yandex_vpc_route_table" "egress" {
  name       = "bench-loki-egress-rt"
  network_id = yandex_vpc_network.bench.id

  static_route {
    destination_prefix = "0.0.0.0/0"
    gateway_id         = yandex_vpc_gateway.egress_nat.id
  }
  labels = var.labels
}

resource "yandex_vpc_subnet" "bench" {
  name           = "bench-loki-subnet-a"
  zone           = var.zone
  network_id     = yandex_vpc_network.bench.id
  v4_cidr_blocks = ["10.20.0.0/24"]
  route_table_id = yandex_vpc_route_table.egress.id
  labels         = var.labels
}

resource "yandex_vpc_security_group" "bench" {
  name        = "bench-loki-sg"
  description = "Loki experiment — permissive intra-VPC + SSH from anywhere"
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
    v4_cidr_blocks = ["10.20.0.0/24"]
  }
  egress {
    description    = "All egress"
    protocol       = "ANY"
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
  labels = var.labels
}

output "vpc_id"    { value = yandex_vpc_network.bench.id }
output "subnet_id" { value = yandex_vpc_subnet.bench.id }
