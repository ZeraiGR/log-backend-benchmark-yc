# Cost comparison — hot-logs-bench

All figures in Russian rubles (RUB), per-month list price, ru-central1, May 2026 Yandex Cloud public tariff. USD shown at 90.0 RUB/USD.

Hours/month = 730 (Yandex Cloud convention).

## ClickHouse
_s3-c4-m16, 1 host_

| Item | RUB/month | USD/month |
| --- | ---: | ---: |
| 1× MDB CH host (s3-c4-m16) | 20,440 | 227 |
| 100 GB network-ssd | 727 | 8 |
| **Total** | **21,167** | **235** |

## OpenSearch
_s3-c4-m16, 1 host_

| Item | RUB/month | USD/month |
| --- | ---: | ---: |
| 1× MDB OS host (s3-c4-m16) | 21,900 | 243 |
| 100 GB network-ssd | 727 | 8 |
| **Total** | **22,627** | **251** |

## YDB
_medium × 3 nodes, 1 storage group_

| Item | RUB/month | USD/month |
| --- | ---: | ---: |
| 3× YDB dedicated node (medium) | 70,080 | 779 |
| 1× SSD storage group | 3,500 | 39 |
| **Total** | **73,580** | **818** |

## Loki (MK8S+S3)
_3 nodes × s3-c4-m16, Object Storage chunks_

| Item | RUB/month | USD/month |
| --- | ---: | ---: |
| MK8S zonal master | 3,650 | 41 |
| 3× worker node (4c/16GB) | 30,660 | 341 |
| 3× boot disk 30 GB | 654 | 7 |
| ~200 GB chunks bucket (estimate) | 384 | 4 |
| **Total** | **35,348** | **393** |

## Shared infrastructure (not attributed)

| Item | RUB/month | USD/month |
| --- | ---: | ---: |
| VPC egress NAT gateway | 365 | 4 |
| VM bench-driver (2c/4GB, 20GB ssd, NAT) | 5,314 | 59 |
| VM bench-load-gen (2c/4GB, 20GB ssd) | 3,912 | 43 |
| VM bench-otelcol (4c/8GB, 20GB ssd) | 7,679 | 85 |
| VM bench-ydb-adapter (2c/4GB, 20GB ssd) | 3,912 | 43 |
| **Total** | **21,182** | **235** |

## Comparison — ranked by monthly cost

| Rank | System | RUB/month | USD/month | Notes |
| ---: | --- | ---: | ---: | --- |
| 1 | ClickHouse | 21,167 | 235 | s3-c4-m16, 1 host |
| 2 | OpenSearch | 22,627 | 251 | s3-c4-m16, 1 host |
| 3 | Loki (MK8S+S3) | 35,348 | 393 | 3 nodes × s3-c4-m16, Object Storage chunks |
| 4 | YDB | 73,580 | 818 | medium × 3 nodes, 1 storage group |

## Best by price

**Cheapest: ClickHouse** at 21,167 RUB/mo (235 USD/mo).

Caveat: this is **price for the provisioned capacity**, not price-per-query or price-per-GB-ingested. Pair with the latency matrix in `results/*.jsonl` to compute value-for-money. Example metric: `RUB-per-month ÷ (1000 / median_Q1_hot_ms)` ≈ cost per 1000 lookups/second of sustained throughput.


## Price-performance

Joining the cost model with the **median hot-run latency** across all 6 factors (1,056 measurements total: 792 for ClickHouse/OpenSearch/YDB on the main stack + 264 for Loki on the isolated `terraform-loki/` stack).

**Throughput model**: a single sustained query stream at the median latency. `qps = 1000 / median_ms`. Max queries per month = qps × 60 × 60 × 730. **Cost per 1M queries** = monthly cost ÷ (max queries per month / 1e6).

| System | Cost RUB/mo | Q1 ms | Q2 ms | Q3 ms | Q4 ms | Q1 RUB/1M q | Q2 RUB/1M q | Q3 RUB/1M q | Q4 RUB/1M q |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| ClickHouse | 21,167 | 286 | 326 | 21 | 304 | 2,307.6 | 2,629.8 | 169.1 | 2,444.5 |
| OpenSearch | 22,627 | 11 | 49 | 56 | 12 | 94.7 | 421.9 | 477.9 | 103.3 |
| YDB | 73,580 | 31 | 930 | 462 | 30 | 868.0 | 26,052.6 | 12,949.3 | 840.0 |
| Loki | 35,348 | 5,912 | 6,328 | 306 | 6,590 | 79,541 | 85,138 | 4,115 | 88,640 |

### Cheapest per query (RUB per 1M queries — lower is better)

| Scenario | Winner | Cost/1M q (RUB) | Runner-up | Cost/1M q (RUB) |
| --- | --- | ---: | --- | ---: |
| Q1 | **OpenSearch** | 94.7 | YDB | 868.0 |
| Q2 | **OpenSearch** | 421.9 | ClickHouse | 2,629.8 |
| Q3 | **ClickHouse** | 169.1 | OpenSearch | 477.9 |
| Q4 | **OpenSearch** | 103.3 | YDB | 840.0 |

Loki never wins on any scenario; on Q1/Q2/Q4 it is 33-937× more expensive than the best, on Q3 it is 24× more expensive than ClickHouse.

### Headline price-performance

Equal-weighted **average cost per 1M queries** across Q1-Q4:

1. **OpenSearch** — 274.4 RUB / 1M queries (22,627 RUB/mo at provisioned capacity)
2. **ClickHouse** — 1,887.8 RUB / 1M queries (21,167 RUB/mo at provisioned capacity)
3. **YDB** — 10,177.4 RUB / 1M queries (73,580 RUB/mo at provisioned capacity)
4. **Loki** — 64,358.5 RUB / 1M queries (35,348 RUB/mo at provisioned capacity)

**Best by price-performance: OpenSearch** — 274.4 RUB per million queries on average.

**Note on Loki**: the architectural niche of Loki is cheap long-term storage of huge log volumes (chunks in object storage), not interactive low-latency search. Its Q3 latency (306 ms, search by stream label) is pragmatically acceptable for the dominant Loki use case — pre-filter streams by service/severity/env label, then apply line-filter. For Q1/Q2/Q4 (high-cardinality fields buried inside the message body), Loki's line-filter must scan all chunks of the matching streams, hence the multi-second latencies.
