variable "cloud_id" {
  type = string
}
variable "folder_id" {
  type = string
}
variable "iam_token" {
  type      = string
  sensitive = true
}
variable "ssh_pubkey" {
  description = "SSH pubkey(s), one per line. Driver-side scripts append a second key after setup."
  type        = string
}
