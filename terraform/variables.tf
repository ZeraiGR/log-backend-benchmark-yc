variable "cloud_id" {
  type        = string
  description = "Yandex Cloud ID"
}

variable "folder_id" {
  type        = string
  description = "Folder where the bench is provisioned"
}

variable "iam_token" {
  type        = string
  description = "Short-lived IAM token; obtain via `yc iam create-token`"
  sensitive   = true
}

variable "ssh_pubkey" {
  type        = string
  description = "SSH public key for VM access (load-gen, otelcol, driver)"
}

variable "opensearch_admin_password" {
  type        = string
  description = "Password for OpenSearch admin user"
  sensitive   = true
}

variable "clickhouse_admin_password" {
  type        = string
  description = "Password for ClickHouse default user"
  sensitive   = true
}

variable "driver_public_ip" {
  type        = bool
  description = "Allocate a one-to-one NAT (dynamic, not static) public IP on bench-driver. Default is true: enables fully-scripted SSH-bastion provisioning. Costs one unit of vpc.externalAddressesCreation.rate on first VM creation. Flip to false if the rate quota is exhausted; operator then reaches bench-driver via YC serial console using driver_console_password."
  default     = true
}

variable "driver_console_password" {
  type        = string
  description = "Linux password for ubuntu@bench-driver used to log in via the YC serial console. Required when driver_public_ip = false."
  default     = ""
  sensitive   = true
}

