#!/usr/bin/env bash
# Run on bench-driver. Creates an ed25519 keypair under ~/.ssh/bench
# (idempotent) and prints the public key. Add that pubkey to your
# tfvars `ssh_pubkey` (multi-line) and re-apply Terraform so cloud-init
# distributes it to bench-load-gen, bench-otelcol and bench-ydb-adapter.
set -euo pipefail

KEY="$HOME/.ssh/bench"
mkdir -p "$HOME/.ssh"
chmod 0700 "$HOME/.ssh"

if [[ ! -f "$KEY" ]]; then
    ssh-keygen -t ed25519 -f "$KEY" -N '' -C "ubuntu@bench-driver"
fi

cat <<EOF

==================================================================
Add the line below to ssh_pubkey in your tfvars (alongside your
laptop key, one per line):

$(cat "$KEY.pub")

Then on your Mac:

  cd terraform
  terraform apply -var-file=environments/bench/terraform.tfvars \\
      -replace=module.vms.yandex_compute_instance.load_gen \\
      -replace=module.vms.yandex_compute_instance.otelcol \\
      -replace=module.vms.yandex_compute_instance.ydb_adapter
==================================================================
EOF
