# Notes for Claude Code agents working on hot-logs-bench

## What this repo is
Reference implementation of a hot-log benchmarking stand for Chapter 4
of the diploma. Four backends, one Go generator, one Go driver, one Go
adapter, infra in Terraform.

## Layout (one-line each)
- `generator/` — produces synthetic OTel logs from a YAML profile.
- `ydb-adapter/` — OTLP/HTTP → YDB bridge; called only by the OTel Collector.
- `driver/` — runs Q1–Q4 against every backend; emits JSONL.
- `otelcol/` — Collector config; fans out to all four exporters.
- `loki/` — Helm values for distributed-mode Loki on MK8S.
- `schemas/` — DDL: ClickHouse SQL, YDB YQL, OpenSearch JSON + apply scripts.
- `profiles/` — generator profiles per factor level (see §3 of the thesis).
- `terraform/` — root + modules + bench environment.
- `scripts/` — orchestration shell scripts.

## Building
```sh
go build ./generator/... ./ydb-adapter/... ./driver/...
```
A `replace` directive in driver/ydb-adapter pins `google.golang.org/genproto`
to a post-split version (`v0.0.0-20240814...`). Without it the build fails
with an ambiguous-import error from a transitive ydb-go-genproto chain.

## Quick smoke
```sh
cd generator
go run ./cmd/generator --mode noop --duration 2s
```
Should print ~50K rps in noop mode on a recent laptop.

## Conventions
- `LogBackend.Execute` MUST iterate the entire result before stopping
  the timer. Cold runs depend on this; lazy iteration would bias
  measurements toward systems that stream lazily.
- The same `seed` is used by generator and driver to keep ID pools
  aligned (driver's IDPool reproduces the generator's CardinalityPool).
- Hot/cold protocol implemented in `driver/runner/runner.go`; do not
  inline it elsewhere.

## Things to know
- `go.work` lists three modules; they share the same genproto replace.
- ClickHouse v2.30.0 client `Rows` interface does NOT expose query stats.
  Server-side metrics come from `system.query_log` post-hoc; don't add
  another dependency to recover them.
- Loki's `DropCache` is approximate — the chunks cache lives in
  memcached/Redis, restarted out-of-band before each cold campaign.
- YDB has no operator-facing cache flush. Cold runs on YDB rely on the
  OS page cache drop only.

## Not implemented yet
- Jupyter notebooks under `analysis/` are placeholders.
- Yandex Monitoring custom-metric reporter (§4.6.2 of the thesis) is
  sketched but not wired into `metrics/`. JSONL is canonical.
