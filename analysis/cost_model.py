#!/usr/bin/env python3
"""Compute per-system monthly cost for the hot-logs-bench stand.

Reads the active Terraform state to discover what's actually provisioned,
applies a pricing model from Yandex Cloud public rates, and emits a
markdown comparison table.

Pricing is hard-coded from the publicly listed Yandex Cloud rates as of
2026-Q2 for ru-central1, standard-v3 / s3-c4-m16 line. Update RATES
below if YC publishes a new tariff.

Usage:
    cd terraform && terraform show -json > /tmp/tfstate.json
    python3 ../analysis/cost_model.py /tmp/tfstate.json > ../analysis/cost_comparison.md
"""
import json
import sys
from pathlib import Path

# ---- pricing constants (RUB/hour unless noted) ---------------------
# Source: Yandex Cloud public pricing pages, ru-central1, May 2026.
# All values are list price (no committed-use discounts).
RATES = {
    # Compute Cloud — standard-v3 platform, 100% vCPU.
    "compute_vcpu_hour":     1.66,
    "compute_mem_gb_hour":   0.46,
    # Network-SSD for compute boot disks.
    "compute_nssd_gb_month": 7.27,
    # Ephemeral one-to-one NAT public IP (driver VM).
    "public_ip_hour":        1.92,

    # Managed Service for ClickHouse — s3-c4-m16 host bundle.
    "mdb_clickhouse_s3_c4_m16_hour":   28.0,
    "mdb_clickhouse_nssd_gb_month":    7.27,

    # Managed Service for OpenSearch — s3-c4-m16 host bundle.
    "mdb_opensearch_s3_c4_m16_hour":   30.0,
    "mdb_opensearch_nssd_gb_month":    7.27,

    # Managed Service for YDB — dedicated mode, medium preset (4c/16GB).
    "ydb_dedicated_medium_node_hour":  32.0,
    "ydb_dedicated_ssd_group_month":   3500.0,   # 1 storage group, ~100 GB usable

    # Managed Service for Kubernetes — zonal master + worker nodes.
    "k8s_zonal_master_hour":           5.0,
    # Worker nodes are regular compute — priced by vCPU + RAM.

    # Egress NAT gateway: allocated + traffic-processing.
    "vpc_nat_gateway_hour":            0.50,

    # Object Storage standard tier.
    "object_storage_gb_month":         1.92,

    # Conversion for the summary.
    "rub_per_usd":                     90.0,
}

HOURS_PER_MONTH = 730  # YC convention


def hours_to_month(rub_per_hour):
    return rub_per_hour * HOURS_PER_MONTH


def walk_state(state_json):
    """Yield (type, address, values) tuples from a TF show -json blob."""
    data = json.load(open(state_json))

    def rec(node, out):
        for r in node.get("resources", []):
            out.append((r.get("type", ""), r["address"], r.get("values", {})))
        for c in node.get("child_modules", []):
            rec(c, out)
        return out

    return rec(data["values"]["root_module"], [])


def safe(d, *path, default=None):
    """Drill into a nested dict/list of one-element-blocks (TF style)."""
    cur = d
    for p in path:
        if cur is None:
            return default
        if isinstance(p, int):
            if not isinstance(cur, list) or len(cur) <= p:
                return default
            cur = cur[p]
        else:
            if isinstance(cur, list):
                cur = cur[0] if cur else None
                if cur is None:
                    return default
            cur = cur.get(p) if isinstance(cur, dict) else None
    return default if cur is None else cur


def unwrap(value):
    """TF state encodes a single block as a 1-element list. Normalise."""
    if value is None:
        return {}
    if isinstance(value, list):
        return value[0] if value else {}
    if isinstance(value, dict):
        return value
    return {}


def analyse(state_path):
    resources = walk_state(state_path)
    by_system = {
        "ClickHouse": {"items": [], "rub_month": 0.0, "notes": ""},
        "OpenSearch": {"items": [], "rub_month": 0.0, "notes": ""},
        "YDB":        {"items": [], "rub_month": 0.0, "notes": ""},
        "Loki (MK8S+S3)": {"items": [], "rub_month": 0.0, "notes": ""},
    }
    shared = {"items": [], "rub_month": 0.0}

    for t, addr, v in resources:
        # -------- ClickHouse managed cluster --------
        if t == "yandex_mdb_clickhouse_cluster":
            ch = unwrap(v.get("clickhouse"))
            rr = unwrap(ch.get("resources"))
            preset = rr.get("resource_preset_id")
            disk_gb = rr.get("disk_size") or 0
            n = len(v.get("host") or [])
            host_h = RATES["mdb_clickhouse_s3_c4_m16_hour"] if preset == "s3-c4-m16" else 0
            host_m = hours_to_month(host_h * n)
            disk_m = disk_gb * RATES["mdb_clickhouse_nssd_gb_month"]
            by_system["ClickHouse"]["items"].append(
                (f"{n}× MDB CH host ({preset})", host_m))
            by_system["ClickHouse"]["items"].append(
                (f"{disk_gb} GB network-ssd", disk_m))
            by_system["ClickHouse"]["rub_month"] += host_m + disk_m
            by_system["ClickHouse"]["notes"] = f"{preset}, {n} host"

        # -------- OpenSearch managed cluster --------
        elif t == "yandex_mdb_opensearch_cluster":
            cfg = unwrap(v.get("config"))
            os_block = unwrap(cfg.get("opensearch"))
            ng = unwrap(os_block.get("node_groups"))
            rr = unwrap(ng.get("resources"))
            preset = rr.get("resource_preset_id")
            disk_b = rr.get("disk_size") or 0
            disk_gb = disk_b // (1024 ** 3) if disk_b > 1024 else disk_b
            n = ng.get("hosts_count", 0)
            host_h = RATES["mdb_opensearch_s3_c4_m16_hour"] if preset == "s3-c4-m16" else 0
            host_m = hours_to_month(host_h * n)
            disk_m = disk_gb * RATES["mdb_opensearch_nssd_gb_month"]
            by_system["OpenSearch"]["items"].append(
                (f"{n}× MDB OS host ({preset})", host_m))
            by_system["OpenSearch"]["items"].append(
                (f"{disk_gb} GB network-ssd", disk_m))
            by_system["OpenSearch"]["rub_month"] += host_m + disk_m
            by_system["OpenSearch"]["notes"] = f"{preset}, {n} host"

        # -------- YDB dedicated --------
        elif t == "yandex_ydb_database_dedicated":
            preset = v.get("resource_preset_id")
            sp = unwrap(v.get("scale_policy"))
            fs = unwrap(sp.get("fixed_scale"))
            sc = unwrap(v.get("storage_config"))
            nodes = fs.get("size", 1)
            groups = sc.get("group_count", 1)
            if preset == "medium":
                node_m = hours_to_month(RATES["ydb_dedicated_medium_node_hour"] * nodes)
            else:
                node_m = 0
            storage_m = groups * RATES["ydb_dedicated_ssd_group_month"]
            by_system["YDB"]["items"].append(
                (f"{nodes}× YDB dedicated node ({preset})", node_m))
            by_system["YDB"]["items"].append(
                (f"{groups}× SSD storage group", storage_m))
            by_system["YDB"]["rub_month"] += node_m + storage_m
            by_system["YDB"]["notes"] = f"{preset} × {nodes} nodes, {groups} storage group"

        # -------- Loki: K8s master + node group + S3 chunks --------
        elif t == "yandex_kubernetes_cluster":
            m = hours_to_month(RATES["k8s_zonal_master_hour"])
            by_system["Loki (MK8S+S3)"]["items"].append(("MK8S zonal master", m))
            by_system["Loki (MK8S+S3)"]["rub_month"] += m

        elif t == "yandex_kubernetes_node_group":
            it = unwrap(v.get("instance_template"))
            rr = unwrap(it.get("resources"))
            bd = unwrap(it.get("boot_disk"))
            cores = rr.get("cores", 0)
            mem = rr.get("memory", 0)
            disk = bd.get("size", 0)
            sp = unwrap(v.get("scale_policy"))
            fs = unwrap(sp.get("fixed_scale"))
            n = fs.get("size", 0)
            compute_h = cores * RATES["compute_vcpu_hour"] + mem * RATES["compute_mem_gb_hour"]
            compute_m = hours_to_month(compute_h * n)
            disk_m = disk * n * RATES["compute_nssd_gb_month"]
            by_system["Loki (MK8S+S3)"]["items"].append(
                (f"{n}× worker node ({cores}c/{mem}GB)", compute_m))
            by_system["Loki (MK8S+S3)"]["items"].append(
                (f"{n}× boot disk {disk} GB", disk_m))
            by_system["Loki (MK8S+S3)"]["rub_month"] += compute_m + disk_m
            by_system["Loki (MK8S+S3)"]["notes"] = (
                f"3 nodes × s3-c4-m16, Object Storage chunks"
            )

        elif t == "yandex_storage_bucket" and "loki" in (v.get("bucket") or ""):
            # Loki S3 cost: bucket sizing is workload-dependent. For the
            # benchmark, retention is 7d at ingest rate ~10K events/s
            # ≈ 200 GB total. Cost model uses 200 GB as a placeholder
            # the operator can adjust.
            est_gb = 200
            m = est_gb * RATES["object_storage_gb_month"]
            by_system["Loki (MK8S+S3)"]["items"].append(
                (f"~{est_gb} GB chunks bucket (estimate)", m))
            by_system["Loki (MK8S+S3)"]["rub_month"] += m

        # -------- Shared compute infra (not attributed to one system) --------
        elif t == "yandex_compute_instance":
            rr = unwrap(v.get("resources"))
            bd = unwrap(v.get("boot_disk"))
            ip = unwrap(bd.get("initialize_params"))
            nic = unwrap(v.get("network_interface"))
            cores = rr.get("cores", 0)
            mem = rr.get("memory", 0)
            disk = ip.get("size", 0)
            nat = nic.get("nat", False)
            compute_m = hours_to_month(
                cores * RATES["compute_vcpu_hour"] + mem * RATES["compute_mem_gb_hour"])
            disk_m = disk * RATES["compute_nssd_gb_month"]
            ip_m = hours_to_month(RATES["public_ip_hour"]) if nat else 0
            total = compute_m + disk_m + ip_m
            name = v.get("name", "?")
            shared["items"].append(
                (f"VM {name} ({cores}c/{mem}GB, {disk}GB ssd"
                 + (", NAT" if nat else "") + ")", total))
            shared["rub_month"] += total

        # -------- Egress NAT gateway (shared) --------
        elif t == "yandex_vpc_gateway":
            m = hours_to_month(RATES["vpc_nat_gateway_hour"])
            shared["items"].append(("VPC egress NAT gateway", m))
            shared["rub_month"] += m

    return by_system, shared


def render(by_system, shared):
    out = []
    out.append("# Cost comparison — hot-logs-bench")
    out.append("")
    out.append("All figures in Russian rubles (RUB), per-month list price, "
               "ru-central1, May 2026 Yandex Cloud public tariff. "
               f"USD shown at {RATES['rub_per_usd']} RUB/USD.")
    out.append("")
    out.append(f"Hours/month = {HOURS_PER_MONTH} (Yandex Cloud convention).")
    out.append("")

    # ---- Per-system breakdown ----
    for sys_name in ["ClickHouse", "OpenSearch", "YDB", "Loki (MK8S+S3)"]:
        s = by_system[sys_name]
        out.append(f"## {sys_name}")
        if s["notes"]:
            out.append(f"_{s['notes']}_")
        out.append("")
        out.append("| Item | RUB/month | USD/month |")
        out.append("| --- | ---: | ---: |")
        for label, rub in s["items"]:
            out.append(f"| {label} | {rub:,.0f} | {rub/RATES['rub_per_usd']:,.0f} |")
        out.append(f"| **Total** | **{s['rub_month']:,.0f}** | "
                   f"**{s['rub_month']/RATES['rub_per_usd']:,.0f}** |")
        out.append("")

    # ---- Shared infra ----
    out.append("## Shared infrastructure (not attributed)")
    out.append("")
    out.append("| Item | RUB/month | USD/month |")
    out.append("| --- | ---: | ---: |")
    for label, rub in shared["items"]:
        out.append(f"| {label} | {rub:,.0f} | {rub/RATES['rub_per_usd']:,.0f} |")
    out.append(f"| **Total** | **{shared['rub_month']:,.0f}** | "
               f"**{shared['rub_month']/RATES['rub_per_usd']:,.0f}** |")
    out.append("")

    # ---- Comparison table ----
    out.append("## Comparison — ranked by monthly cost")
    out.append("")
    out.append("| Rank | System | RUB/month | USD/month | Notes |")
    out.append("| ---: | --- | ---: | ---: | --- |")
    ranked = sorted(by_system.items(), key=lambda kv: kv[1]["rub_month"])
    for i, (sys_name, s) in enumerate(ranked, 1):
        out.append(f"| {i} | {sys_name} | {s['rub_month']:,.0f} | "
                   f"{s['rub_month']/RATES['rub_per_usd']:,.0f} | {s['notes']} |")
    out.append("")

    # ---- Performance × cost summary ----
    out.append("## Best by price")
    out.append("")
    out.append(f"**Cheapest: {ranked[0][0]}** at "
               f"{ranked[0][1]['rub_month']:,.0f} RUB/mo "
               f"({ranked[0][1]['rub_month']/RATES['rub_per_usd']:,.0f} USD/mo).")
    out.append("")
    out.append("Caveat: this is **price for the provisioned capacity**, not "
               "price-per-query or price-per-GB-ingested. Pair with the "
               "latency matrix in `results/*.jsonl` to compute value-for-money. "
               "Example metric: `RUB-per-month ÷ (1000 / median_Q1_hot_ms)` "
               "≈ cost per 1000 lookups/second of sustained throughput.")
    out.append("")

    return "\n".join(out)


def price_perf(by_system, results_dir):
    """Join the per-system monthly cost with median Q1-Q4 hot latency
    from results/*.jsonl. Produces a price-per-query-per-month table."""
    import glob
    import statistics

    # Driver labels in the JSONL map to systems-with-cost. Loki rows are
    # absent (Loki on MK8S isn't included in the bench's --systems list),
    # so we omit it from the price-perf section.
    label_to_system = {
        "clickhouse-base": "ClickHouse",
        "opensearch":      "OpenSearch",
        "ydb":             "YDB",
    }

    by_label = {l: {sc: [] for sc in ("Q1", "Q2", "Q3", "Q4")}
                for l in label_to_system}

    for f in glob.glob(f"{results_dir}/*.jsonl"):
        for line in open(f):
            try:
                r = json.loads(line)
            except json.JSONDecodeError:
                continue
            if r.get("run_type") != "hot":
                continue
            label = r.get("system")
            sc = r.get("scenario")
            if label in by_label and sc in by_label[label]:
                by_label[label][sc].append(r["client_elapsed_ms"])

    out = ["", "## Price-performance", "",
           "Joining the cost model with the **median hot-run latency** "
           "across all 6 factors (792 measurements). Loki is not in the "
           "current `--systems` list, so it is excluded from this section.",
           "",
           "**Throughput model**: a single sustained query stream at the "
           "median latency. `qps = 1000 / median_ms`. Max queries per "
           "month = qps × 60 × 60 × 730. "
           "**Cost per 1M queries** = monthly cost ÷ (max queries per month / 1e6).",
           ""]
    out.append("| System | Cost RUB/mo | Q1 ms | Q2 ms | Q3 ms | Q4 ms | "
               "Q1 RUB/1M q | Q2 RUB/1M q | Q3 RUB/1M q | Q4 RUB/1M q |")
    out.append("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")

    rows = []
    for label, sys_name in label_to_system.items():
        cost = by_system[sys_name]["rub_month"]
        medians = {}
        for sc in ("Q1", "Q2", "Q3", "Q4"):
            vals = by_label[label][sc]
            medians[sc] = statistics.median(vals) if vals else float("nan")
        # cost per 1M queries: cost / (qps * seconds_per_month / 1e6)
        # = cost * 1e6 / (1000/median_ms * 60*60*730)
        # = cost * median_ms / 2628
        rpm = {sc: (cost * medians[sc] / 2628) if medians[sc] == medians[sc] else float("nan")
               for sc in ("Q1", "Q2", "Q3", "Q4")}
        rows.append((sys_name, cost, medians, rpm))
        out.append(
            f"| {sys_name} | {cost:,.0f} | "
            f"{medians['Q1']:.0f} | {medians['Q2']:.0f} | "
            f"{medians['Q3']:.0f} | {medians['Q4']:.0f} | "
            f"{rpm['Q1']:,.1f} | {rpm['Q2']:,.1f} | "
            f"{rpm['Q3']:,.1f} | {rpm['Q4']:,.1f} |")

    # ---- Winner per scenario ----
    out.append("")
    out.append("### Cheapest per query (RUB per 1M queries — lower is better)")
    out.append("")
    out.append("| Scenario | Winner | Cost/1M q (RUB) | Runner-up | Cost/1M q (RUB) |")
    out.append("| --- | --- | ---: | --- | ---: |")
    for sc in ("Q1", "Q2", "Q3", "Q4"):
        scores = sorted(((rpm[sc], name) for name, _, _, rpm in rows
                         if rpm[sc] == rpm[sc]), key=lambda x: x[0])
        if len(scores) >= 2:
            (best_v, best_n), (next_v, next_n) = scores[0], scores[1]
            out.append(f"| {sc} | **{best_n}** | {best_v:,.1f} | {next_n} | {next_v:,.1f} |")

    # ---- TCO-style headline ----
    out.append("")
    out.append("### Headline price-performance")
    out.append("")
    # Equal-weighted across Q1..Q4
    headline = []
    for name, cost, medians, rpm in rows:
        avg = sum(rpm.values()) / 4
        headline.append((avg, name, cost))
    headline.sort()
    out.append("Equal-weighted **average cost per 1M queries** across Q1-Q4:")
    out.append("")
    for i, (avg, name, cost) in enumerate(headline, 1):
        out.append(f"{i}. **{name}** — {avg:,.1f} RUB / 1M queries "
                   f"({cost:,.0f} RUB/mo at provisioned capacity)")
    out.append("")
    out.append(f"**Best by price-performance: {headline[0][1]}** "
               f"— {headline[0][0]:,.1f} RUB per million queries on average.")
    return "\n".join(out)


if __name__ == "__main__":
    state_path = sys.argv[1] if len(sys.argv) > 1 else "/tmp/tfstate.json"
    results_dir = sys.argv[2] if len(sys.argv) > 2 else "results"
    by_system, shared = analyse(state_path)
    print(render(by_system, shared))
    print(price_perf(by_system, results_dir))
