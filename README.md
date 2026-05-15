# hot-logs-bench

Reference implementation accompanying Chapter 4 of the diploma
*"Benchmarking hot-log storage backends on Yandex Cloud"*. Provisions a
controlled experimental stand on Yandex Cloud and measures four log
storage systems against an identical workload:

| Class | System            | Schema variants                      |
| ----- | ----------------- | ------------------------------------- |
| A     | OpenSearch 3.5    | `hot-logs-*` index template + ISM     |
| B     | Loki 3.6 / chart 7.0 | TSDB index + S3 chunks               |
| C     | ClickHouse 26.3   | `hot_logs_base`, `hot_logs_bloom`     |
| D     | YDB 25.3 dedicated| `hot_logs` + secondary indices        |

All version pins live in `terraform/environments/bench/versions.yaml`.

## Repository layout

```
generator/      # Go: parameterised log generator (OTLP/gRPC, JSONL/gz)
ydb-adapter/    # Go: OTLP/HTTP -> YDB BulkUpsert bridge
driver/         # Go: benchmarking client (LogBackend, Q1-Q4, runner)
otelcol/        # OpenTelemetry Collector config + systemd unit
loki/           # Helm values for distributed Loki on MK8S
schemas/        # ClickHouse SQL, YDB YQL, OpenSearch JSON
profiles/       # YAML profiles per factor level (F1-F4 from §3 of the thesis)
terraform/      # Yandex Cloud infrastructure
scripts/        # orchestration scripts (Mac side and bench-driver side)
analysis/       # Jupyter notebooks for post-processing (placeholders)
```

## Topology

Seven logical groups in one VPC, one availability zone:

```
                       ┌────────────────────────────────────┐
                       │  Yandex Cloud / VPC bench-vpc      │
                       │  zone: ru-central1-a               │
                       │                                    │
  laptop ─SSH:22──▶ bench-driver (public IP)                │
                       │                                    │
                       │  bench-load-gen ──OTLP/gRPC──▶ bench-otelcol
                       │       (private)                  (private)
                       │                                    │
                       │              ┌─────────────────────┼──┐
                       │              ▼                     ▼  │
                       │  Managed OpenSearch      Managed ClickHouse
                       │  Managed YDB ◀── bench-ydb-adapter (HTTP)
                       │                                    │
                       │  Loki on MK8S (3 nodes) ◀──────────┘
                       │                                    │
                       │  Object Storage  (Loki chunks + datasets)
                       │  Egress NAT gateway (outbound for private VMs)
                       └────────────────────────────────────┘
```

**Operator access modes.** The stand supports two:

- **Serial-console mode (default)** — `driver_public_ip = false`. Zero
  public IPs are allocated anywhere. The
  `vpc.externalAddressesCreation.rate` quota is not consumed. The
  operator logs in to `bench-driver` via the YC web console's serial
  console, using a Linux password set through `driver_console_password`
  in tfvars. File staging Mac → driver goes through Object Storage with
  a public-read tarball; file staging driver → Mac uses the same bucket
  with static keys. Use this mode when rate-quota budget is tight.

- **SSH-bastion mode** — `driver_public_ip = true`. One ephemeral
  (dynamic, not static) public IP is allocated on `bench-driver`. Mac
  ↔ driver uses regular `ssh` / `rsync`. Costs one unit of the rate
  quota on first creation. Switch back to this mode any time by
  flipping the flag and `terraform apply -replace=module.vms.yandex_compute_instance.driver`.

Either way, the three peer VMs (`load-gen`, `otelcol`, `ydb-adapter`)
are private. They reach the internet through the egress NAT gateway
for `apt install` and similar; inbound is VPC-internal only. From
`bench-driver` the operator reaches peers via internal SSH using the
keypair `setup_internal_ssh.sh` generates.

## Runbook

The canonical workflow is fully automated by one Mac-side script.
Read the short prerequisites section, fill in `terraform.tfvars`,
then run **`./scripts/provision.sh`**. The fallback for when the
hourly rate-quota is exhausted is described at the end.

### Prerequisites (Mac, one-time)

```sh
# 1. Yandex Cloud CLI authenticated to your folder
yc init

# 2. Terraform 1.5+ with the YC mirror configured
brew install terraform
cat > ~/.terraformrc <<'EOF'
provider_installation {
  network_mirror { url = "https://terraform-mirror.yandexcloud.net/" }
  direct         { exclude = ["registry.terraform.io/*/*"] }
}
EOF

# 3. Helpers used by the orchestrator and the sync/fetch scripts
brew install rsync jq python3
```

Copy the tfvars example and fill in the placeholders:

```sh
cd terraform
cp environments/bench/terraform.tfvars.example environments/bench/terraform.tfvars
# Edit: cloud_id, folder_id, iam_token, ssh_pubkey (your laptop key),
# clickhouse_admin_password, opensearch_admin_password.
# Leave driver_public_ip = true and the placeholder console password.
cd ..
```

### Canonical path — SSH-bastion mode (one command)

```sh
./scripts/provision.sh
```

That's the whole runbook. The orchestrator performs:

1. `terraform init` + `terraform apply` (~25 min the first time, mostly
   waiting on managed clusters)
2. Reads the resulting `driver_external_ip` and waits for SSH on port 22
3. `dump_env.sh` writes `.env.bench` locally
4. `sync_to_driver.sh` rsyncs the project to `bench-driver:~/hot-logs-bench`
5. `bootstrap_driver.sh` installs Go 1.25, jq, ydb CLI, YC CA bundle
6. `apply_schemas.sh` applies ClickHouse + OpenSearch + YDB DDL using a
   freshly issued IAM token
7. `setup_internal_ssh.sh` generates a keypair on `bench-driver`
8. Splices the new public key into `terraform.tfvars` and re-applies
   with `-replace=` on the three peer VMs (cloud-init re-seeds
   `authorized_keys`; no public IPs touched)
9. `build_binaries.sh` compiles `generator`, `driver`, `ydb-adapter` on
   the driver
10. `deploy_peers.sh` ships binaries / configs / systemd units to the
    three peers and starts them
11. Runs `scripts/run_distributed_experiment.sh` with the configured
    profile (defaults to `profiles/base.yaml`, 5-minute ingest)
12. `fetch_results.sh` rsyncs `results/*.jsonl` back to your Mac

Inspect the latest run with:

```sh
ls -la results/
head -1 results/*.jsonl | jq .
```

Re-runnable: every step is idempotent. If `provision.sh` is interrupted
or fails, re-run it — the parts that already finished short-circuit and
it picks up from the failure point.

Knobs (all env vars):

```sh
PROFILE=profiles/burst.yaml INGEST_DURATION=10m ./scripts/provision.sh
RUN_EXPERIMENT=0 ./scripts/provision.sh        # provision only, no run
```

### Skipping or running individual phases

Each step has its own script if you want to run them by hand:

| Step | Mac-side command |
|---|---|
| Provision infra | `cd terraform && terraform apply -var-file=environments/bench/terraform.tfvars` |
| Refresh env file | `./scripts/dump_env.sh` |
| Sync project to driver | `./scripts/sync_to_driver.sh` |
| Open an interactive shell on driver | `./scripts/ssh_driver.sh` |
| Run something specific on driver | `./scripts/ssh_driver.sh "cd hot-logs-bench && bash scripts/X.sh"` |
| Pull results | `./scripts/fetch_results.sh` |

### Loki on MK8S (optional, for full 4-system runs)

The default provision step deploys ClickHouse + OpenSearch + YDB.
Loki distributed mode lives on the MK8S cluster and is opt-in:

```sh
yc managed-kubernetes cluster get-credentials --name bench-k8s --external
kubectl create namespace bench
helm repo add grafana https://grafana.github.io/helm-charts
helm upgrade --install loki grafana/loki --version 7.0.0 -n bench \
    -f loki/values.yaml \
    --set loki.storage.s3.access_key_id="$(cd terraform && terraform output -raw loki_access_key)" \
    --set loki.storage.s3.secret_access_key="$(cd terraform && terraform output -raw loki_secret_key)"
kubectl -n bench get pods -w   # wait for everything Ready
```

Add the gateway URL to `.env.bench` (`LOKI_URL=http://<gateway-host>:80`)
and re-run `sync_to_driver.sh` so the driver picks up the new endpoint.

### Fallback — Serial-console mode

Use this **only** when `terraform apply` keeps failing with
`vpc.externalAddressesCreation.rate exceeded` and you can't wait or
request a quota increase. Switching to this mode allocates zero public
IPs, so the rate quota is not consumed.

1. **Flip the mode in tfvars** and set a console password:

   ```hcl
   driver_public_ip        = false
   driver_console_password = "<some-strong-string>"
   ```

2. **Apply**:

   ```sh
   cd terraform && terraform apply -var-file=environments/bench/terraform.tfvars
   cd ..
   ```

3. **Generate `.env.bench` + stage the project for the serial console**:

   ```sh
   ./scripts/dump_env.sh
   ./scripts/serial_console_upload.sh
   ```

   The second script uploads a public-read tarball of the non-secret
   project files and prints a paste block. **Open the YC web console**
   → Compute → `bench-driver` → Serial console, log in as `ubuntu` with
   the password from step 1, and paste the block. It downloads the
   tarball, reconstructs `.env.bench` from the heredoc (passwords never
   leave your machine through Object Storage), installs prerequisites,
   and applies all schemas.

4. **Continue inside the serial console** to build, deploy, and run:

   ```sh
   # still inside the serial console session on bench-driver
   bash scripts/setup_internal_ssh.sh   # prints a pubkey, copy it
   ```

   On your Mac, splice the printed key into `ssh_pubkey` in tfvars
   (multi-line `<<-EOT ... EOT`) and:

   ```sh
   cd terraform
   terraform apply -var-file=environments/bench/terraform.tfvars \
       -replace=module.vms.yandex_compute_instance.load_gen \
       -replace=module.vms.yandex_compute_instance.otelcol \
       -replace=module.vms.yandex_compute_instance.ydb_adapter
   cd ..
   ```

   Back in the serial console:

   ```sh
   bash scripts/build_binaries.sh
   bash scripts/deploy_peers.sh
   INGEST_DURATION=5m PROFILE=profiles/base.yaml \
       bash scripts/run_distributed_experiment.sh
   ```

5. **Fetch results to Mac via Object Storage** (no SSH):

   On your **Mac**, copy the static keys from terraform:

   ```sh
   AKID=$(cd terraform && terraform output -raw loki_access_key)
   ASEC=$(cd terraform && terraform output -raw loki_secret_key)
   echo "AKID=$AKID"; echo "ASEC=$ASEC"
   ```

   Paste them into the serial console session and upload:

   ```sh
   export AWS_ACCESS_KEY_ID='<paste>'
   export AWS_SECRET_ACCESS_KEY='<paste>'
   bash scripts/upload_results_to_s3.sh
   ```

   Back on Mac:

   ```sh
   ./scripts/fetch_results_via_s3.sh
   ls results/
   ```

Once the rate quota recovers, flip `driver_public_ip` back to `true`,
`terraform apply -replace=module.vms.yandex_compute_instance.driver`,
and resume the canonical SSH-bastion path with `provision.sh`.

## Determinism

Every random choice — generator, ID-pool selection in the driver,
system rotation in the runner — derives from a single `seed` value
(default 42). Re-running the experiment with the same `versions.yaml`,
tfvars, profile and seed produces statistically equivalent measurements.

The dataset is volume-bounded by `target_records` in each profile, not
by wall-clock duration. `volume-1gb` produces ~2.5M records;
`volume-10gb` produces ~25M.

## Building locally

The repository uses a `go.work` file. From the project root:

```sh
go build ./generator/... ./ydb-adapter/... ./driver/...
```

A `replace` directive pins `google.golang.org/genproto` to a post-split
version; without it the build fails with an ambiguous-import error
through a transitive `ydb-go-genproto` chain.

## Reproducibility checklist

- All managed-service versions pinned in `terraform/environments/bench/versions.yaml`.
- All Go modules pin direct dependencies; `go.work` ties the three modules together.
- Generator profiles in `profiles/` are version-controlled; `target_records`
  fixes dataset volume independent of clock.
- Datasets can be uploaded to `s3://bench-datasets` and re-downloaded
  for offline replay (see `scripts/generate_datasets.sh`).
- Every JSONL measurement carries a `factor_set` record so analysis
  notebooks can group by factor level.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `terraform init` → "host registry.terraform.io does not offer a registry" | YC mirror not configured | Phase 0, step 2 |
| `terraform apply` → `vpc.externalAddressesCreation.rate exceeded` | hourly rate quota exhausted | Run `scripts/check_rate_quota.sh` to confirm. Either wait 30–60 min, switch to `driver_public_ip = false` (serial-console mode allocates zero public IPs), or request a quota increase |
| `terraform apply` → `network-ssd disks total size exceeded` | folder disk quota | Request increase, or shrink disks in `terraform/main.tf` |
| `apply_schemas.sh` ClickHouse → `Authentication failed` | tfvars password drift vs cluster | `terraform apply -replace=module.clickhouse.yandex_mdb_clickhouse_user.bench` |
| `apply_schemas.sh` YDB → `CLIENT_UNAUTHENTICATED` | bench-driver SA missing or token expired | Re-run Phase 1; or pass `IAM_TOKEN` from `yc iam create-token` |
| `deploy_peers.sh` → `ssh: ... Permission denied` | bench-driver pubkey not on peers | Phase 5 incomplete; re-run with `-replace=` flags |
| `run_distributed_experiment.sh` → driver hangs on ingest | otelcol or ydb-adapter not active | `ssh ubuntu@bench-otelcol journalctl -u otelcol --no-pager -n 50` |

## Cost note

The default stand costs roughly 50–80 USD/day on Yandex Cloud
(managed clusters are the bulk of the bill). Tear it down between
experiments:

```sh
cd terraform && terraform destroy -var-file=environments/bench/terraform.tfvars
```

Object Storage buckets (datasets, Loki chunks) are kept across destroys
unless `force_destroy = true` is set; remove them manually if needed.

## License

The code is published as part of the diploma's scientific results.
Use as you wish for academic and benchmarking purposes.
