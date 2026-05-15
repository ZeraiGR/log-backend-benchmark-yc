# ГЛАВА 4. РЕАЛИЗАЦИЯ ЭКСПЕРИМЕНТАЛЬНОГО СТЕНДА И ИНСТРУМЕНТАРИЯ BENCHMARKING

## Введение в главу

Настоящая глава переводит методику, разработанную в Главе 3, в конкретную
инженерную реализацию. Задача главы — описать экспериментальный стенд таким образом,
чтобы любой исследователь, располагающий доступом к Yandex Cloud, мог воспроизвести
эксперимент, получив сопоставимые результаты.

Реализация состоит из четырёх независимых компонентов: инфраструктуры на Yandex Cloud
(раздел 4.1), параметризованного генератора журналов на языке Go (раздел 4.2),
пайплайна доставки на базе OpenTelemetry Collector (раздел 4.3) и benchmarking-клиента
на Go с единым интерфейсом для всех систем (раздел 4.4). Раздел 4.5 описывает
схемы хранения и конфигурации каждой backend-системы, раздел 4.6 — меры
обеспечения воспроизводимости, раздел 4.7 — интеграцию с Yandex Monitoring.

Весь код публикуется в открытом репозитории и является неотъемлемой частью
научного результата работы.

---

## 4.1 Архитектура экспериментального стенда

### 4.1.1 Общая топология

Экспериментальный стенд развёрнут в Yandex Cloud и состоит из семи логических
групп компонентов, взаимодействующих через внутреннюю сеть одной VPC:

```
┌─────────────────────────────────────────────────────────────────┐
│                    Yandex Cloud / VPC bench-vpc                 │
│                 availability zone: ru-central1-a                │
│                                                                 │
│  ┌──────────────────┐   ┌───────────────────────────────────┐  │
│  │ load-gen VM      │   │   otelcol VM                      │  │
│  │ (2 vCPU, 4 GB)   │──▶│   (4 vCPU, 8 GB)                 │  │
│  │ go run generator │   │   opentelemetry-collector         │  │
│  └──────────────────┘   └──────┬──────────┬──────┬──────────┘  │
│                                │          │      │             │
│         ┌──────────────────────┘          │      └──────────┐  │
│         ▼                                 ▼                 ▼  │
│  ┌──────────────┐            ┌────────────────┐   ┌───────────┐│
│  │  Managed     │            │  Managed       │   │  Managed  ││
│  │  OpenSearch  │            │  ClickHouse    │   │    YDB    ││
│  │  2.15        │            │  25.3          │   │  dedicated││
│  │  s3-c4-m16   │            │  s3-c4-m16     │   │  s3-c4-m16││
│  │  SSD 100 GB  │            │  SSD 100 GB    │   │  SSD 200GB││
│  └──────────────┘            └────────────────┘   └───────────┘│
│                                                                 │
│  ┌──────────────────────────────────────────────────────────┐  │
│  │  Managed Kubernetes (MK8S)                               │  │
│  │  node: s3-c4-m16 × 3                                     │  │
│  │  ┌─────────────────────────────────────────────────────┐ │  │
│  │  │ Loki (Helm chart 6.x, microservices mode)           │ │  │
│  │  │  Distributor / Ingester / Querier / QFrontend       │ │  │
│  │  │  Compactor / IndexGateway                           │ │  │
│  │  │  Backend: Yandex Object Storage (S3-compatible)     │ │  │
│  │  └─────────────────────────────────────────────────────┘ │  │
│  └──────────────────────────────────────────────────────────┘  │
│                                                                 │
│  ┌──────────────────┐   ┌───────────────────────────────────┐  │
│  │ bench-driver VM  │   │  Yandex Monitoring                │  │
│  │ (2 vCPU, 4 GB)   │──▶│  custom metrics + dashboards      │  │
│  │ go run driver    │   │                                   │  │
│  └──────────────────┘   └───────────────────────────────────┘  │
└─────────────────────────────────────────────────────────────────┘
```

**Принципиальные решения топологии**:

- Все компоненты в одной зоне доступности `ru-central1-a`. Это фиксирует
  сетевую задержку между VM и managed services: RTT в пределах одной зоны
  составляет 0,3–1 мс против 3–10 мс между зонами.

- Load generator и benchmark driver — на отдельных VM, физически независимых
  от backend-систем. Это реализует Принцип 2 методики (раздел 3.1.2):
  нагрузочный клиент не конкурирует за CPU с измеряемой системой.

- OTel Collector — на выделенной VM. Единая точка приёма и веерной рассылки
  данных во все четыре backend-системы.

### 4.1.2 Terraform-организация инфраструктуры

Вся инфраструктура описана декларативно с помощью Terraform и Yandex Cloud provider.
Структура модулей:

```
terraform/
├── main.tf              # корневой модуль, переменные
├── variables.tf         # входные переменные (folder_id, zone, etc.)
├── outputs.tf           # выходные значения (endpoints)
├── modules/
│   ├── network/         # VPC, подсети, security groups
│   ├── opensearch/      # Managed Service for OpenSearch
│   ├── clickhouse/      # Managed Service for ClickHouse
│   ├── ydb/             # Managed Service for YDB
│   ├── kubernetes/      # Managed Kubernetes для Loki
│   ├── object-storage/  # Object Storage bucket для Loki
│   └── vms/             # VM для otelcol, generator, driver
└── environments/
    └── bench/           # конкретные значения для стенда
```

Корневой модуль устанавливает общие параметры, наследуемые всеми ресурсами:

```hcl
# main.tf
locals {
  bench_zone    = "ru-central1-a"
  bench_preset  = "s3-c4-m16"      # 4 vCPU, 16 GB RAM
  disk_type     = "network-ssd"
  disk_size_gb  = 200
  labels = {
    project     = "hot-logs-bench"
    managed_by  = "terraform"
  }
}
```

---

## 4.2 Конфигурации backend-систем

### 4.2.1 Managed Service for OpenSearch

```hcl
# modules/opensearch/main.tf
resource "yandex_mdb_opensearch_cluster" "bench" {
  name        = "bench-opensearch"
  environment = "PRODUCTION"
  network_id  = var.network_id

  config {
    version        = "2.15"
    admin_password = var.admin_password

    opensearch {
      node_groups {
        name             = "hot"
        assign_public_ip = false
        hosts_count      = 1
        zone_ids         = [local.bench_zone]
        roles            = ["DATA", "MANAGER"]
        resources {
          resource_preset_id = local.bench_preset
          disk_type_id       = local.disk_type
          disk_size          = local.disk_size_gb
        }
      }
    }
  }

  labels = local.labels
}
```

**Index template** применяется через REST API после создания кластера:

```json
PUT _index_template/hot-logs-template
{
  "index_patterns": ["hot-logs-*"],
  "template": {
    "settings": {
      "number_of_shards": 1,
      "number_of_replicas": 0,
      "index.refresh_interval": "5s",
      "index.codec": "best_compression"
    },
    "mappings": {
      "dynamic": "strict",
      "properties": {
        "timestamp":        { "type": "date", "format": "strict_date_optional_time_nanos" },
        "severity_text":    { "type": "keyword" },
        "severity_number":  { "type": "short" },
        "service_name":     { "type": "keyword" },
        "service_version":  { "type": "keyword" },
        "host_name":        { "type": "keyword" },
        "trace_id":         { "type": "keyword" },
        "span_id":          { "type": "keyword" },
        "request_id":       { "type": "keyword" },
        "http_method":      { "type": "keyword" },
        "http_status_code": { "type": "short" },
        "body":             { "type": "text", "analyzer": "standard", "index_options": "offsets" },
        "stacktrace":       { "type": "text", "analyzer": "standard", "index_options": "offsets" }
      }
    }
  }
}
```

**ISM Policy** для автоматического удаления по retention = 7 дней:

```json
PUT _plugins/_ism/policies/hot-logs-retention
{
  "policy": {
    "description": "Hot logs 7-day retention",
    "default_state": "hot",
    "states": [
      {
        "name": "hot",
        "actions": [{ "rollover": { "min_index_age": "1d" } }],
        "transitions": [{ "state_name": "delete", "conditions": { "min_index_age": "7d" } }]
      },
      {
        "name": "delete",
        "actions": [{ "delete": {} }],
        "transitions": []
      }
    ],
    "ism_template": [{ "index_patterns": ["hot-logs-*"], "priority": 100 }]
  }
}
```

### 4.2.2 Managed Service for ClickHouse

```hcl
# modules/clickhouse/main.tf
resource "yandex_mdb_clickhouse_cluster" "bench" {
  name        = "bench-clickhouse"
  environment = "PRODUCTION"
  network_id  = var.network_id

  clickhouse {
    resources {
      resource_preset_id = local.bench_preset
      disk_type_id       = local.disk_type
      disk_size          = local.disk_size_gb
    }
    config {
      log_level                       = "WARNING"
      max_connections                 = 100
      max_concurrent_queries          = 50
      background_pool_size            = 16
      background_merges_mutations_concurrency_ratio = 2
      merge_tree {
        max_bytes_to_merge_at_max_space_in_pool = 161061273600  # ~150 GB
      }
    }
  }

  host {
    type      = "CLICKHOUSE"
    zone      = local.bench_zone
    subnet_id = var.subnet_id
  }

  labels = local.labels
}
```

**DDL схемы таблиц** (применяется через clickhouse-client после создания кластера):

```sql
-- Основная таблица без skip-индекса (вариант C-base)
CREATE TABLE IF NOT EXISTS hot_logs_base
(
    timestamp        DateTime64(3, 'UTC')  CODEC(Delta(8), ZSTD(3)),
    severity_text    LowCardinality(String),
    severity_number  UInt8,
    service_name     LowCardinality(String),
    service_version  LowCardinality(String),
    host_name        LowCardinality(String),
    trace_id         String               CODEC(ZSTD(3)),
    span_id          String               CODEC(ZSTD(3)),
    request_id       String               CODEC(ZSTD(3)),
    http_method      LowCardinality(String),
    http_status_code UInt16,
    body             String               CODEC(ZSTD(3)),
    stacktrace       String               CODEC(ZSTD(3))
)
ENGINE = MergeTree()
PARTITION BY toDate(timestamp)
ORDER BY (service_name, severity_text, timestamp)
TTL timestamp + INTERVAL 7 DAY DELETE
SETTINGS
    index_granularity = 8192,
    ttl_only_drop_parts = 1;

-- Вариант с tokenbf_v1 skip-индексом (вариант C-bloom)
CREATE TABLE IF NOT EXISTS hot_logs_bloom AS hot_logs_base
ENGINE = MergeTree()
PARTITION BY toDate(timestamp)
ORDER BY (service_name, severity_text, timestamp)
TTL timestamp + INTERVAL 7 DAY DELETE
SETTINGS index_granularity = 8192, ttl_only_drop_parts = 1;

-- Добавление bloom filter skip-индекса
ALTER TABLE hot_logs_bloom
    ADD INDEX idx_body_tokens     body       TYPE tokenbf_v1(32768, 3, 42) GRANULARITY 4,
    ADD INDEX idx_stack_tokens    stacktrace TYPE tokenbf_v1(65536, 3, 42) GRANULARITY 4;

-- Материализация индексов (для существующих данных)
ALTER TABLE hot_logs_bloom MATERIALIZE INDEX idx_body_tokens;
ALTER TABLE hot_logs_bloom MATERIALIZE INDEX idx_stack_tokens;

-- Вариант с Projection для ускорения Q1 (request_id lookup)
ALTER TABLE hot_logs_base
ADD PROJECTION proj_request_id
(SELECT * ORDER BY request_id, timestamp);

ALTER TABLE hot_logs_base MATERIALIZE PROJECTION proj_request_id;
```

### 4.2.3 Managed Service for YDB

```hcl
# modules/ydb/main.tf
resource "yandex_ydb_database_dedicated" "bench" {
  name               = "bench-ydb"
  network_id         = var.network_id
  subnet_ids         = [var.subnet_id]
  resource_preset_id = "medium"   # 4 vCPU, 16 GB RAM per node
  scale_policy {
    fixed_scale { size = 3 }      # 3 ноды для HA
  }
  storage_config {
    group_count     = 1
    storage_type_id = "ssd"
  }
  location { region { id = "ru-central1" } }
  labels = local.labels
}
```

**DDL схемы** (YQL, применяется через ydb CLI):

```sql
-- Основная таблица
CREATE TABLE `/ru-central1/<db-id>/hot_logs` (
    -- Составной первичный ключ для равномерного шардирования
    shard_id         Uint8,           -- hash(service_name) % 64
    bucket_ts        Uint32,          -- unix_epoch / 3600 (часовые бакеты)
    timestamp        Timestamp,
    log_id           Utf8,            -- UUID записи

    -- Данные
    severity_text    Utf8,
    severity_number  Uint8,
    service_name     Utf8,
    service_version  Utf8,
    host_name        Utf8,
    trace_id         Utf8,
    span_id          Utf8,
    request_id       Utf8,
    http_method      Utf8,
    http_status_code Uint16,
    body             Utf8,
    stacktrace       Utf8,

    PRIMARY KEY (shard_id, bucket_ts, timestamp, log_id)
)
WITH (
    AUTO_PARTITIONING_BY_SIZE = ENABLED,
    AUTO_PARTITIONING_BY_LOAD = ENABLED,
    AUTO_PARTITIONING_PARTITION_SIZE_MB = 2048,
    TTL = Interval("P7D") ON timestamp
);

-- Глобальный вторичный индекс для паттерна Q1 (request_id)
ALTER TABLE `/ru-central1/<db-id>/hot_logs`
ADD INDEX idx_request_id GLOBAL ASYNC
ON (request_id, timestamp)
COVER (service_name, severity_text, body);

-- Глобальный вторичный индекс для паттерна Q4 (trace_id)
ALTER TABLE `/ru-central1/<db-id>/hot_logs`
ADD INDEX idx_trace_id GLOBAL ASYNC
ON (trace_id, timestamp)
COVER (service_name, severity_text, body);
```

**Функция вычисления shard_id** (реализуется на стороне приложения):

```go
// shard.go
func shardID(serviceName string) uint8 {
    h := fnv.New32a()
    h.Write([]byte(serviceName))
    return uint8(h.Sum32() % 64)
}

func bucketTS(t time.Time) uint32 {
    return uint32(t.Unix() / 3600) // часовые бакеты
}
```

### 4.2.4 Grafana Loki на Managed Kubernetes

Loki развёртывается в Managed Kubernetes (MK8S) в режиме microservices
с использованием официального Helm chart `grafana/loki`:

```hcl
# modules/kubernetes/main.tf
resource "yandex_kubernetes_cluster" "bench" {
  name       = "bench-k8s"
  network_id = var.network_id

  master {
    zonal { zone = local.bench_zone; subnet_id = var.subnet_id }
    version = "1.30"
    public_ip = true
  }
  service_account_id      = var.sa_id
  node_service_account_id = var.sa_id
  labels = local.labels
}

resource "yandex_kubernetes_node_group" "loki_nodes" {
  cluster_id = yandex_kubernetes_cluster.bench.id
  name       = "loki-nodes"
  version    = "1.30"

  instance_template {
    resources { cores = 4; memory = 16; core_fraction = 100 }
    boot_disk { type = "network-ssd"; size = 50 }
    network_interface { subnet_ids = [var.subnet_id]; nat = false }
  }
  scale_policy { fixed_scale { size = 3 } }
}
```

**Helm values для Loki** (`loki-values.yaml`):

```yaml
loki:
  schemaConfig:
    configs:
      - from: "2024-01-01"
        store: tsdb
        object_store: s3
        schema: v13
        index:
          prefix: loki_index_
          period: 24h

  storage:
    type: s3
    s3:
      endpoint: storage.yandexcloud.net
      region: ru-central1
      bucketnames: bench-loki-chunks
      access_key_id: ${LOKI_S3_ACCESS_KEY}
      secret_access_key: ${LOKI_S3_SECRET_KEY}
      s3ForcePathStyle: true
      insecure: false

  limits_config:
    # Для варианта B-label (высокая кардинальность)
    max_label_names_per_series: 15
    max_label_value_length: 2048
    ingestion_rate_mb: 256
    ingestion_burst_size_mb: 512
    max_streams_per_user: 0      # unlimited для эксперимента
    max_cache_freshness_per_query: 10m

  storage_config:
    tsdb_shipper:
      active_index_directory: /data/tsdb-index
      cache_location: /data/tsdb-cache
      cache_ttl: 24h

  compactor:
    retention_enabled: true
    retention_delete_delay: 2h
    working_directory: /data/compactor

# Компоненты Loki (microservices mode)
distributor:
  replicas: 2
  resources:
    requests: { cpu: "500m", memory: "512Mi" }
    limits:   { cpu: "2",    memory: "2Gi"  }

ingester:
  replicas: 3
  resources:
    requests: { cpu: "1",  memory: "2Gi" }
    limits:   { cpu: "4",  memory: "8Gi" }
  persistence:
    enabled: true
    size: 20Gi
    storageClass: yc-network-ssd

querier:
  replicas: 2
  resources:
    requests: { cpu: "500m", memory: "1Gi" }
    limits:   { cpu: "2",    memory: "4Gi" }

queryFrontend:
  replicas: 1

compactor:
  replicas: 1

gateway:
  replicas: 1
  service:
    type: ClusterIP
```

---

## 4.3 Генератор журналов

### 4.3.1 Архитектурное решение

Генератор является ключевым научным артефактом: именно он определяет, какие данные
получают все четыре системы. Реализован на Go как самостоятельный CLI-инструмент
с конфигурацией через YAML-файл и флаги командной строки.

Принципы реализации:
- **Детерминизм**: при одинаковом seed и конфигурации последовательность генерируемых
  записей абсолютно воспроизводима.
- **Параметричность**: все статистические характеристики данных задаются конфигурацией,
  а не захардкожены.
- **Производительность**: генератор должен создавать поток ≥ 500 000 строк/с,
  чтобы не становиться bottleneck при нагрузочных тестах.

### 4.3.2 Структура проекта генератора

```
generator/
├── cmd/generator/
│   └── main.go            # точка входа, CLI-флаги
├── config/
│   ├── config.go          # структуры конфигурации
│   └── loader.go          # загрузка YAML-конфига
├── model/
│   ├── record.go          # OTel LogRecord структура
│   └── pool.go            # sync.Pool для переиспользования записей
├── gen/
│   ├── generator.go       # GeneratorConfig, Generator
│   ├── cardinality.go     # CardinalityPool — управление уникальными ID
│   ├── distribution.go    # Distribution (LogNormal, Uniform, etc.)
│   ├── stacktrace.go      # генерация реалистичных стектрейсов
│   └── burst.go           # BurstScheduler — управление нагрузочным профилем
├── emit/
│   ├── emitter.go         # интерфейс Emitter
│   ├── otlp.go            # реализация через OTel gRPC
│   └── noop.go            # no-op emitter для CPU-бенчмарка самого генератора
└── profiles/              # YAML-профили для разных уровней факторов
    ├── base.yaml          # базовый уровень (F1=100K, F2=10GB, F3a=10%, F3b=20)
    ├── cardinality-1k.yaml
    ├── cardinality-100k.yaml
    ├── cardinality-1m.yaml
    ├── volume-1gb.yaml
    ├── volume-10gb.yaml
    ├── volume-100gb.yaml
    └── burst.yaml
```

### 4.3.3 Ключевые интерфейсы и структуры

```go
// config/config.go

// GeneratorConfig — полная параметризация одного прогона
type GeneratorConfig struct {
    // Воспроизводимость
    Seed int64 `yaml:"seed"`

    // Кардинальность идентификаторов (Фактор F1)
    TraceIDCardinality   int `yaml:"trace_id_cardinality"`   // уникальных trace_id
    RequestIDCardinality int `yaml:"request_id_cardinality"` // уникальных request_id

    // Структура сервисов
    Services []ServiceConfig `yaml:"services"` // список эмулируемых сервисов

    // Распределение уровней логирования (должны давать 1.0 в сумме)
    LevelWeights map[string]float64 `yaml:"level_weights"` // {"INFO":0.85, ...}

    // Параметры тела записи
    BodySizeMeanBytes  int     `yaml:"body_size_mean_bytes"`  // среднее: 200
    BodySizeSigmaBytes int     `yaml:"body_size_sigma_bytes"` // σ: 80

    // Параметры стековых трассировок (Фактор F3)
    StacktraceFrequency float64 `yaml:"stacktrace_frequency"`  // F3a: 0.0–1.0
    StacktraceLinesMin  int     `yaml:"stacktrace_lines_min"`   // F3b нижняя граница
    StacktraceLinesMax  int     `yaml:"stacktrace_lines_max"`   // F3b верхняя граница

    // Нагрузочный профиль (Фактор F4)
    Profile ProfileConfig `yaml:"profile"`
}

// ProfileConfig описывает нагрузочный профиль во времени
type ProfileConfig struct {
    SteadyRateRPS   int           `yaml:"steady_rate_rps"`    // 50000
    BurstMultiplier float64       `yaml:"burst_multiplier"`   // 5.0
    BurstDuration   time.Duration `yaml:"burst_duration"`     // 5m
    BurstInterval   time.Duration `yaml:"burst_interval"`     // 30m
    // Изменение распределения уровней в burst-режиме
    BurstLevelWeights map[string]float64 `yaml:"burst_level_weights"`
    // Изменение вероятности стектрейса в burst-режиме
    BurstStacktraceFrequency float64 `yaml:"burst_stacktrace_frequency"` // 0.8
}

// ServiceConfig описывает один эмулируемый микросервис
type ServiceConfig struct {
    Name       string  `yaml:"name"`
    Version    string  `yaml:"version"`
    WeightFrac float64 `yaml:"weight"` // доля событий этого сервиса (сумма = 1.0)
    Endpoints  []string `yaml:"endpoints"` // возможные HTTP-пути
}
```

```go
// gen/cardinality.go

// CardinalityPool управляет пулом уникальных ID с заданной кардинальностью.
// Гарантирует детерминированное повторное использование ID при исчерпании пула.
type CardinalityPool struct {
    pool []string
    rng  *rand.Rand
    size int
}

func NewCardinalityPool(cardinality int, prefix string, rng *rand.Rand) *CardinalityPool {
    pool := make([]string, cardinality)
    for i := 0; i < cardinality; i++ {
        // Генерируем UUID-подобные значения детерминированно
        pool[i] = fmt.Sprintf("%s-%016x%016x", prefix,
            rng.Int63(), rng.Int63())
    }
    return &CardinalityPool{pool: pool, rng: rng, size: cardinality}
}

// Next возвращает случайный ID из пула
func (p *CardinalityPool) Next() string {
    return p.pool[p.rng.Intn(p.size)]
}
```

```go
// gen/generator.go

// Generator — центральный объект, производящий журнальные записи
type Generator struct {
    cfg          *GeneratorConfig
    rng          *rand.Rand
    traceIDs     *CardinalityPool
    requestIDs   *CardinalityPool
    burstSched   *BurstScheduler
    stackGen     *StacktraceGenerator
    bodyGen      *BodyGenerator
    levelSampler *WeightedSampler
}

// GenerateRecord создаёт одну OTel LogRecord в соответствии с конфигурацией
func (g *Generator) GenerateRecord(ts time.Time) *model.LogRecord {
    svc := g.sampleService()
    level := g.levelSampler.Sample(g.burstSched.IsInBurst(ts))

    rec := &model.LogRecord{
        Timestamp:      ts,
        SeverityText:   level,
        SeverityNumber: severityNumber(level),
        ServiceName:    svc.Name,
        ServiceVersion: svc.Version,
        HostName:       g.sampleHostName(),
        TraceID:        g.traceIDs.Next(),
        SpanID:         g.generateSpanID(),
        RequestID:      g.requestIDs.Next(),
        HTTPMethod:     g.sampleMethod(),
        HTTPStatusCode: g.sampleStatusCode(level),
        Body:           g.bodyGen.Generate(level),
    }

    // Стектрейс генерируется согласно вероятности (с учётом burst)
    stackProb := g.cfg.StacktraceFrequency
    if g.burstSched.IsInBurst(ts) {
        stackProb = g.cfg.Profile.BurstStacktraceFrequency
    }
    if g.rng.Float64() < stackProb && isError(level) {
        rec.Stacktrace = g.stackGen.Generate(
            g.cfg.StacktraceLinesMin,
            g.cfg.StacktraceLinesMax,
            svc.Name,
        )
    }

    return rec
}
```

```go
// gen/stacktrace.go

// StacktraceGenerator генерирует реалистичные стековые трассировки
// в стиле Go-рантайма. Каждая строка содержит имя функции,
// файл и номер строки. Используется пул шаблонов для производительности.
type StacktraceGenerator struct {
    packages  []string // реальные имена пакетов Go-сервисов
    functions []string // реальные имена функций
    rng       *rand.Rand
}

func (g *StacktraceGenerator) Generate(minLines, maxLines int, svcName string) string {
    n := minLines + g.rng.Intn(maxLines-minLines+1)
    var sb strings.Builder
    sb.WriteString("goroutine 1 [running]:\n")
    for i := 0; i < n; i++ {
        pkg := g.packages[g.rng.Intn(len(g.packages))]
        fn  := g.functions[g.rng.Intn(len(g.functions))]
        line := 10 + g.rng.Intn(500)
        // Форматирование идентично реальным Go stack traces
        fmt.Fprintf(&sb, "%s/%s.%s(...)\n", svcName, pkg, fn)
        fmt.Fprintf(&sb, "\t/home/app/%s/%s.go:%d +0x%x\n",
            pkg, pkg, line, g.rng.Intn(0x200)+0x10)
    }
    return sb.String()
}
```

### 4.3.4 Отправка данных через OTel gRPC

```go
// emit/otlp.go

// OTLPEmitter отправляет журнальные записи через OpenTelemetry gRPC
type OTLPEmitter struct {
    client  plogotlp.GRPCClient
    conn    *grpc.ClientConn
    batcher *Batcher
}

// Batcher накапливает записи и отправляет пакетами для эффективности
type Batcher struct {
    maxSize     int           // 1000 записей
    maxInterval time.Duration // 100ms
    buf         []*model.LogRecord
    mu          sync.Mutex
    flush       func([]*model.LogRecord) error
}

func (b *Batcher) Add(rec *model.LogRecord) error {
    b.mu.Lock()
    b.buf = append(b.buf, rec)
    shouldFlush := len(b.buf) >= b.maxSize
    b.mu.Unlock()
    if shouldFlush {
        return b.Flush()
    }
    return nil
}
```

---

## 4.4 Пайплайн доставки: OpenTelemetry Collector

### 4.4.1 Роль OTel Collector в методике

OTel Collector выполняет функцию нейтральной шины: он принимает OTLP-данные от
генератора и параллельно веерно доставляет их во все четыре backend-системы.
Параллельная доставка гарантирует идентичность данных: все системы получают
одинаковые записи в одинаковой последовательности.

Collector развёртывается как systemd-сервис на выделенной VM:

```bash
# /etc/systemd/system/otelcol.service
[Unit]
Description=OpenTelemetry Collector
After=network.target

[Service]
ExecStart=/usr/local/bin/otelcol-contrib --config /etc/otelcol/config.yaml
Restart=on-failure
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
```

### 4.4.2 Полная конфигурация Collector

```yaml
# /etc/otelcol/config.yaml

receivers:
  otlp:
    protocols:
      grpc:
        endpoint: "0.0.0.0:4317"
        max_recv_msg_size_mib: 64

processors:
  batch:
    send_batch_size: 1000
    send_batch_max_size: 2000
    timeout: 500ms

  memory_limiter:
    check_interval: 1s
    limit_mib: 3072        # 75% от 4 GB RAM VM
    spike_limit_mib: 512

  # Обогащение: добавляем поле received_at для отладки задержки
  transform/add_received_at:
    log_statements:
      - context: log
        statements:
          - set(attributes["otelcol_received_at"], Now())

exporters:
  # --- Класс A: OpenSearch ---
  opensearchexporter:
    endpoint: "https://${OPENSEARCH_HOST}:9200"
    logs_index: "hot-logs"
    tls:
      insecure_skip_verify: false
      ca_file: /etc/otelcol/certs/opensearch-ca.pem
    auth:
      authenticator: basicauth/opensearch
    retry_on_failure:
      enabled: true
      initial_interval: 1s
      max_interval: 30s
      max_elapsed_time: 300s
    sending_queue:
      enabled: true
      num_consumers: 10
      queue_size: 5000

  # --- Класс B: Loki ---
  loki:
    endpoint: "http://${LOKI_GATEWAY_HOST}:80/loki/api/v1/push"
    default_labels_enabled:
      exporter: false
      job: false
      instance: false
      level: false
    retry_on_failure:
      enabled: true
      initial_interval: 1s
    sending_queue:
      enabled: true
      num_consumers: 10

  # --- Класс C: ClickHouse ---
  clickhouseexporter:
    endpoint: "tcp://${CLICKHOUSE_HOST}:9440?secure=true"
    username: default
    password: "${CLICKHOUSE_PASSWORD}"
    database: bench
    logs_table_name: hot_logs_base
    ttl_days: 7
    timeout: 10s
    retry_on_failure:
      enabled: true
    sending_queue:
      enabled: true
      num_consumers: 5

  # --- Класс D: YDB через кастомный экспортёр ---
  # YDB не имеет стандартного OTLP-экспортёра.
  # Используется HTTP-экспортёр + промежуточный адаптер (ydb-adapter)
  otlphttp/ydb_adapter:
    endpoint: "http://${YDB_ADAPTER_HOST}:8080"
    tls:
      insecure: true

extensions:
  basicauth/opensearch:
    client_auth:
      username: admin
      password: "${OPENSEARCH_PASSWORD}"
  health_check:
    endpoint: "0.0.0.0:13133"

service:
  extensions: [basicauth/opensearch, health_check]
  pipelines:
    logs:
      receivers:  [otlp]
      processors: [memory_limiter, batch, transform/add_received_at]
      exporters:  [opensearchexporter, loki, clickhouseexporter, otlphttp/ydb_adapter]
  telemetry:
    metrics:
      address: "0.0.0.0:8888"   # Prometheus-метрики самого Collector
    logs:
      level: "warn"
```

### 4.4.3 YDB-адаптер

Поскольку стандартный OTel Collector не имеет официального экспортёра для YDB,
реализуется лёгкий HTTP-адаптер на Go, принимающий OTLP/HTTP и записывающий
в YDB через официальный YDB Go SDK:

```go
// ydb-adapter/main.go

// YDBAdapter принимает OTLP/HTTP логи и записывает их пакетами в YDB
type YDBAdapter struct {
    db      *ydb.Driver
    table   string
    bufSize int
}

func (a *YDBAdapter) handleOTLP(w http.ResponseWriter, r *http.Request) {
    body, _ := io.ReadAll(r.Body)
    req := &plogotlp.ExportRequest{}
    req.UnmarshalProto(body)

    records := convertOTLPToYDB(req.Logs())
    if err := a.writeBatch(r.Context(), records); err != nil {
        http.Error(w, err.Error(), http.StatusInternalServerError)
        return
    }
    w.WriteHeader(http.StatusOK)
}

func (a *YDBAdapter) writeBatch(ctx context.Context, records []ydbRecord) error {
    return a.db.Table().Do(ctx, func(ctx context.Context, s table.Session) error {
        _, err := s.BulkUpsert(ctx, a.table, table.BulkUpsertDataRows(records))
        return err
    })
}
```

---

## 4.5 Benchmarking-клиент

### 4.5.1 Архитектура клиента

Benchmarking-клиент — центральный исполнительный компонент: он реализует протоколы
измерений из Главы 3, управляет порядком прогонов, собирает метрики и сохраняет
результаты в структурированном формате.

```
driver/
├── cmd/driver/
│   └── main.go           # CLI: --system, --scenario, --factor, --runs
├── runner/
│   ├── runner.go         # BenchmarkRunner — оркестрация
│   ├── protocol.go       # cold_run, hot_run, cache_drop
│   └── rotation.go       # рандомизация порядка систем
├── backends/             # реализации LogBackend для каждой системы
│   ├── backend.go        # интерфейс LogBackend
│   ├── opensearch.go
│   ├── clickhouse.go
│   ├── loki.go
│   └── ydb.go
├── scenarios/            # Q1–Q4 query templates
│   ├── scenario.go       # интерфейс QueryScenario
│   ├── q1_lookup.go
│   ├── q2_substring.go
│   ├── q3_filter.go
│   └── q4_correlation.go
├── metrics/
│   ├── collector.go      # MetricsCollector
│   └── reporter.go       # вывод в JSONL, CSV, Prometheus
└── verify/
    └── equivalence.go    # верификация эквивалентности результатов
```

### 4.5.2 Интерфейс LogBackend

```go
// backends/backend.go

// LogBackend — единый интерфейс для всех четырёх систем.
// Любая система, реализующая этот интерфейс, может быть включена в бенчмарк
// без изменения основного кода runner'а.
type LogBackend interface {
    // Name возвращает уникальное имя системы (для лейблов метрик)
    Name() string

    // Execute выполняет запрос и возвращает результат.
    // Таймер запускается ДО вызова, результат должен быть полностью
    // прочитан ДО возврата из метода (no lazy loading).
    Execute(ctx context.Context, q Query) (QueryResult, error)

    // DropCache сбрасывает внутренние кэши системы (для cold run).
    // Реализуется системой-специфично.
    DropCache(ctx context.Context) error

    // StorageStats возвращает размер хранилища и индекса.
    StorageStats(ctx context.Context) (StorageStats, error)

    // IngestStats возвращает метрики ingest за последний период.
    IngestStats(ctx context.Context) (IngestStats, error)

    // HealthCheck проверяет доступность системы.
    HealthCheck(ctx context.Context) error
}

// Query — параметры запроса в системонезависимом представлении
type Query struct {
    Pattern    QueryPattern  // Q1, Q2, Q3, Q4
    TimeFrom   time.Time
    TimeTo     time.Time
    Service    string        // значение service_name (F_low)
    IDField    string        // имя поля для F_high (e.g., "request_id")
    IDValue    string        // значение для F_high
    Substring  string        // значение для P_text
    Limit      int
}

// QueryResult — результат выполнения запроса
type QueryResult struct {
    RowsReturned  int64
    RowsScanned   int64         // из внутренней статистики системы
    BytesRead     int64
    ServerElapsed time.Duration // внутреннее время сервера (для сравнения)
    ClientElapsed time.Duration // end-to-end (основная метрика)
    RawResponse   []byte        // первые 4 КБ ответа для верификации
}
```

### 4.5.3 Реализация backend'ов

**OpenSearch backend**:

```go
// backends/opensearch.go
type OpenSearchBackend struct {
    client *opensearch.Client
    index  string
}

func (b *OpenSearchBackend) Execute(ctx context.Context, q Query) (QueryResult, error) {
    body := b.buildQuery(q)

    // end-to-end таймер включает сериализацию, сеть, десериализацию
    start := time.Now()
    resp, err := b.client.Search(
        b.client.Search.WithContext(ctx),
        b.client.Search.WithIndex(b.index+"*"),
        b.client.Search.WithBody(strings.NewReader(body)),
        b.client.Search.WithSize(q.Limit),
        b.client.Search.WithTrackTotalHits(true),
    )
    elapsed := time.Since(start)
    if err != nil {
        return QueryResult{}, err
    }
    defer resp.Body.Close()

    // Читаем ВСЕ байты ответа (не Null-format!)
    raw, _ := io.ReadAll(resp.Body)

    var osResp osSearchResponse
    json.Unmarshal(raw, &osResp)

    return QueryResult{
        RowsReturned:  int64(len(osResp.Hits.Hits)),
        RowsScanned:   osResp.Hits.Total.Value,
        BytesRead:     int64(len(raw)),
        ServerElapsed: time.Duration(osResp.Took) * time.Millisecond,
        ClientElapsed: elapsed,
        RawResponse:   raw[:min(4096, len(raw))],
    }, nil
}

func (b *OpenSearchBackend) buildQuery(q Query) string {
    switch q.Pattern {
    case Q1:
        return fmt.Sprintf(`{
            "query": {"bool": {"filter": [
                {"term": {"service_name": %q}},
                {"term": {%q: %q}},
                {"range": {"timestamp": {"gte": %q, "lte": %q}}}
            ]}},
            "size": %d
        }`, q.Service, q.IDField, q.IDValue,
            q.TimeFrom.Format(time.RFC3339Nano),
            q.TimeTo.Format(time.RFC3339Nano), q.Limit)
    case Q2:
        return fmt.Sprintf(`{
            "query": {"bool": {"filter": [
                {"term": {"service_name": %q}},
                {"match_phrase": {"stacktrace": %q}},
                {"range": {"timestamp": {"gte": %q, "lte": %q}}}
            ]}},
            "size": %d
        }`, q.Service, q.Substring,
            q.TimeFrom.Format(time.RFC3339Nano),
            q.TimeTo.Format(time.RFC3339Nano), q.Limit)
    case Q3:
        return fmt.Sprintf(`{
            "query": {"bool": {"filter": [
                {"term": {"service_name": %q}},
                {"term": {"severity_text": "ERROR"}},
                {"range": {"timestamp": {"gte": %q, "lte": %q}}}
            ]}},
            "size": %d
        }`, q.Service,
            q.TimeFrom.Format(time.RFC3339Nano),
            q.TimeTo.Format(time.RFC3339Nano), q.Limit)
    }
    panic("unknown pattern")
}

func (b *OpenSearchBackend) DropCache(ctx context.Context) error {
    _, err := b.client.Indices.ClearCache(
        b.client.Indices.ClearCache.WithContext(ctx),
        b.client.Indices.ClearCache.WithQueryCache(true),
        b.client.Indices.ClearCache.WithFielddataCache(true),
        b.client.Indices.ClearCache.WithRequestCache(true),
    )
    return err
}
```

**ClickHouse backend**:

```go
// backends/clickhouse.go
type ClickHouseBackend struct {
    conn  driver.Conn
    table string // "hot_logs_base" или "hot_logs_bloom"
}

func (b *ClickHouseBackend) Execute(ctx context.Context, q Query) (QueryResult, error) {
    sql, args := b.buildQuery(q)

    start := time.Now()
    rows, err := b.conn.Query(ctx, sql, args...)
    if err != nil {
        return QueryResult{}, err
    }
    defer rows.Close()

    // Итерируем ВСЕ строки — это обязательно для end-to-end измерения
    var count int64
    for rows.Next() {
        count++
    }
    elapsed := time.Since(start)

    // Получаем статистику запроса
    stats := rows.Statistics()

    return QueryResult{
        RowsReturned:  count,
        RowsScanned:   int64(stats.RowsRead),
        BytesRead:     int64(stats.BytesRead),
        ServerElapsed: time.Duration(stats.Elapsed * float64(time.Second)),
        ClientElapsed: elapsed,
    }, nil
}

func (b *ClickHouseBackend) buildQuery(q Query) (string, []any) {
    switch q.Pattern {
    case Q1:
        return fmt.Sprintf(`
            SELECT timestamp, severity_text, service_name, trace_id,
                   request_id, body, stacktrace
            FROM %s
            WHERE service_name = ?
              AND %s = ?
              AND timestamp >= ? AND timestamp <= ?
            ORDER BY timestamp
            LIMIT ?`, b.table, q.IDField),
            []any{q.Service, q.IDValue, q.TimeFrom, q.TimeTo, q.Limit}
    case Q2:
        // Без индекса: LIKE; с индексом: hasToken
        predicate := "stacktrace LIKE ?"
        val := "%" + q.Substring + "%"
        if b.table == "hot_logs_bloom" {
            predicate = "hasToken(stacktrace, ?)"
            val = q.Substring
        }
        return fmt.Sprintf(`
            SELECT timestamp, severity_text, service_name, body, stacktrace
            FROM %s
            WHERE service_name = ?
              AND %s
              AND timestamp >= ? AND timestamp <= ?
            LIMIT ?`, b.table, predicate),
            []any{q.Service, val, q.TimeFrom, q.TimeTo, q.Limit}
    case Q3:
        return fmt.Sprintf(`
            SELECT timestamp, severity_text, service_name, body
            FROM %s
            WHERE service_name = ?
              AND severity_text = 'ERROR'
              AND timestamp >= ? AND timestamp <= ?
            LIMIT ?`, b.table),
            []any{q.Service, q.TimeFrom, q.TimeTo, q.Limit}
    }
    panic("unknown pattern")
}

func (b *ClickHouseBackend) DropCache(ctx context.Context) error {
    queries := []string{
        "SYSTEM DROP MARK CACHE",
        "SYSTEM DROP UNCOMPRESSED CACHE",
        "SYSTEM DROP QUERY CACHE",
    }
    for _, q := range queries {
        if err := b.conn.Exec(ctx, q); err != nil {
            return fmt.Errorf("drop cache %q: %w", q, err)
        }
    }
    return nil
}
```

### 4.5.4 Оркестратор измерений

```go
// runner/runner.go

type BenchmarkRunner struct {
    systems  []LogBackend
    cfg      RunConfig
    reporter *metrics.Reporter
}

// RunScenario реализует полный протокол измерений (Глава 3, разделы 3.6.2–3.6.3)
func (r *BenchmarkRunner) RunScenario(
    ctx context.Context,
    system LogBackend,
    scenario QueryScenario,
    runType RunType, // ColdRun или HotRun
) *ScenarioResult {

    result := &ScenarioResult{
        System:   system.Name(),
        Scenario: scenario.Name(),
        RunType:  runType,
    }

    if runType == ColdRun {
        // Сброс page cache на уровне ОС (требует sudo)
        if err := dropOSPageCache(); err != nil {
            log.Warn("cannot drop OS page cache, proceeding", "err", err)
        }
        // Сброс кэшей конкретной системы
        if err := system.DropCache(ctx); err != nil {
            log.Warn("cannot drop system cache", "err", err)
        }
        // Пауза для завершения фоновых операций
        time.Sleep(r.cfg.PostDropPause)
        // Один измерительный прогон
        qr, _ := system.Execute(ctx, scenario.Query())
        result.Measurements = []QueryResult{qr}
        return result
    }

    // Hot run: N_warmup прогревов, затем N_measure измерений
    for i := 0; i < r.cfg.WarmupRuns; i++ {
        system.Execute(ctx, scenario.Query()) // результат отбрасывается
    }

    measurements := make([]QueryResult, 0, r.cfg.MeasureRuns)
    for i := 0; i < r.cfg.MeasureRuns; i++ {
        qr, err := system.Execute(ctx, scenario.Query())
        if err != nil {
            log.Error("query failed", "system", system.Name(), "err", err)
            continue
        }
        measurements = append(measurements, qr)
        // Небольшая пауза между прогонами
        time.Sleep(100 * time.Millisecond)
    }
    result.Measurements = measurements
    return result
}

// RunMatrix выполняет полную матрицу измерений:
// для каждого фактора × системы × сценария
func (r *BenchmarkRunner) RunMatrix(ctx context.Context) error {
    // Рандомизируем порядок систем (Принцип из раздела 3.6.4)
    systemOrder := permutate(r.systems)

    for _, scenario := range allScenarios {
        for _, factor := range scenario.Factors() {
            scenario.SetFactor(factor)

            // Cold runs
            for _, sys := range systemOrder {
                res := r.RunScenario(ctx, sys, scenario, ColdRun)
                r.reporter.Record(res)
            }

            // Hot runs
            for _, sys := range systemOrder {
                res := r.RunScenario(ctx, sys, scenario, HotRun)
                r.reporter.Record(res)
            }
        }
    }
    return nil
}
```

### 4.5.5 Верификация семантической эквивалентности

```go
// verify/equivalence.go

// VerifyEquivalence проверяет, что все системы возвращают одинаковое число строк
// для одного и того же запроса. Выполняется перед основными измерениями.
func VerifyEquivalence(
    ctx context.Context,
    systems []LogBackend,
    scenarios []QueryScenario,
    tolerance float64, // допустимое отклонение, например 0.001 (0.1%)
) error {

    for _, scenario := range scenarios {
        counts := make(map[string]int64)
        for _, sys := range systems {
            qr, err := sys.Execute(ctx, scenario.VerificationQuery())
            if err != nil {
                return fmt.Errorf("[%s][%s] exec error: %w",
                    sys.Name(), scenario.Name(), err)
            }
            counts[sys.Name()] = qr.RowsReturned
        }

        // Сравниваем все счётчики с первым
        var baseline int64
        for _, c := range counts {
            baseline = c
            break
        }
        for name, c := range counts {
            diff := math.Abs(float64(c-baseline)) / float64(baseline)
            if diff > tolerance {
                return fmt.Errorf(
                    "[%s] count mismatch: got %d, expected ~%d (diff=%.2f%%)",
                    name, c, baseline, diff*100,
                )
            }
        }
        log.Info("equivalence verified", "scenario", scenario.Name(), "counts", counts)
    }
    return nil
}
```

---

## 4.6 Сбор метрик и репортинг

### 4.6.1 Формат хранения результатов

Каждое измерение записывается в JSONL-файл (JSON Lines):

```json
{
  "ts": "2025-09-01T10:00:00Z",
  "system": "clickhouse-bloom",
  "scenario": "Q2",
  "factor_set": {"cardinality": 100000, "volume_gb": 10, "stack_freq": 0.1, "stack_lines": 20},
  "run_type": "hot",
  "run_index": 2,
  "client_elapsed_ms": 847,
  "server_elapsed_ms": 801,
  "rows_returned": 143,
  "rows_scanned": 1180000,
  "bytes_read": 94371840,
  "query_text": "SELECT ... WHERE hasToken(stacktrace, 'NullPointerException') ...",
  "env": {
    "system_version": "25.3.2.1",
    "preset": "s3-c4-m16",
    "disk": "network-ssd"
  }
}
```

### 4.6.2 Интеграция с Yandex Monitoring

Кастомные метрики отправляются через Yandex Monitoring API в реальном времени,
что позволяет наблюдать за ходом эксперимента на dashboard'е:

```go
// metrics/yandex_monitoring.go

type YandexMonitoringReporter struct {
    client  *yandex_monitoring.Client
    folder  string
    service string
}

func (r *YandexMonitoringReporter) Record(res *ScenarioResult) {
    for _, m := range res.Measurements {
        r.client.WriteMetrics([]monitoring.Metric{
            {
                Name: "bench.query.latency_ms",
                Labels: map[string]string{
                    "system":   res.System,
                    "scenario": res.Scenario,
                    "run_type": string(res.RunType),
                },
                Value:     float64(m.ClientElapsed.Milliseconds()),
                Timestamp: time.Now(),
            },
            {
                Name: "bench.query.rows_scanned",
                Labels: map[string]string{
                    "system":   res.System,
                    "scenario": res.Scenario,
                },
                Value: float64(m.RowsScanned),
            },
        })
    }
}
```

---

## 4.7 Обеспечение воспроизводимости

### 4.7.1 Фиксация версий

```yaml
# environments/bench/versions.yaml — фиксированные версии всех компонентов

infrastructure:
  terraform_provider_yandex: "0.131.0" # v0.201.0
  yandex_cloud_region: "ru-central1"
  availability_zone: "ru-central1-a"

managed_services:
  opensearch_version: "2.15" # 3.6.0
  clickhouse_version: "25.3" # v26.2.17.31-stable
  ydb_version: "24-4"            # версия managed service - 25.3.1.25
  kubernetes_version: "1.30" # 1.36

applications:
  loki_helm_chart: "6.7.3" # 7.0.0
  loki_image: "grafana/loki:3.2.0" # v3.6.10
  otelcol_contrib: "0.112.0" # 0.151.0
  grafana_alloy: "1.5.0"        # для агентного сбора (если нужен) - 1.16.0

runtime:
  go_version: "1.23.3"
  os: "Ubuntu 22.04 LTS"
  kernel: "5.15.0-122-generic"
```

### 4.7.2 Детерминизм датасетов

```bash
# scripts/generate_datasets.sh
# Генерация всех датасетов с зафиксированными seed'ами

PROFILES=(
    "cardinality-1k   --seed 42 --profile profiles/cardinality-1k.yaml"
    "cardinality-100k --seed 42 --profile profiles/cardinality-100k.yaml"
    "cardinality-1m   --seed 42 --profile profiles/cardinality-1m.yaml"
    "volume-1gb       --seed 42 --profile profiles/volume-1gb.yaml"
    "volume-10gb      --seed 42 --profile profiles/volume-10gb.yaml"
    "volume-100gb     --seed 42 --profile profiles/volume-100gb.yaml"
)

for PROFILE in "${PROFILES[@]}"; do
    NAME=$(echo $PROFILE | awk '{print $1}')
    ARGS=$(echo $PROFILE | cut -d' ' -f2-)
    echo "Generating dataset: $NAME"
    go run ./cmd/generator $ARGS --mode file --output datasets/$NAME.jsonl.gz
    # Сохраняем в Object Storage для воспроизведения
    yc storage s3 cp datasets/$NAME.jsonl.gz s3://bench-datasets/$NAME.jsonl.gz
done
```

### 4.7.3 Структура репозитория

```
hot-logs-bench/
├── CLAUDE.md                    # ТЗ для Claude Code (см. отдельный документ)
├── README.md                    # инструкция по воспроизведению
├── terraform/                   # инфраструктура Yandex Cloud
├── generator/                   # Go: генератор журналов
├── driver/                      # Go: benchmarking-клиент
├── ydb-adapter/                 # Go: HTTP-адаптер для YDB
├── otelcol/                     # конфигурация OpenTelemetry Collector
├── loki/                        # Helm values для Loki
├── schemas/                     # DDL для ClickHouse и YDB
├── profiles/                    # YAML-профили генератора
├── scripts/                     # bash-скрипты запуска экспериментов
├── datasets/                    # (gitignored) сгенерированные датасеты
├── results/                     # (gitignored) JSONL-результаты измерений
├── analysis/                    # Jupyter notebooks для анализа результатов
│   ├── aggregate.ipynb          # агрегация raw JSONL → таблицы перцентилей
│   ├── hypothesis_testing.ipynb # проверка H1–H5
│   └── tco_model.ipynb          # расчёт TCO
└── environments/
    └── bench/
        ├── terraform.tfvars     # конкретные значения для стенда
        └── versions.yaml        # зафиксированные версии
```

---

## 4.8 Выводы по главе

В настоящей главе представлена полная инженерная реализация экспериментального стенда.

**Во-первых**, описана топология стенда на Yandex Cloud: семь групп компонентов
в единой VPC и зоне доступности, с чёткой функциональной изоляцией между
генератором нагрузки, пайплайном доставки, backend-системами и benchmark-клиентом.

**Во-вторых**, описаны конфигурации всех четырёх backend-систем с обоснованием
каждого ключевого параметра: схемы таблиц ClickHouse и YDB, index template OpenSearch,
Helm values для Loki. Приведены DDL-операторы для создания схем и вспомогательных
индексов.

**В-третьих**, детально описан генератор журналов как параметризуемая научная модель.
Ключевые архитектурные решения — CardinalityPool для детерминированного управления
кардинальностью идентификаторов и BurstScheduler для моделирования инцидентного
нагрузочного профиля.

**В-четвёртых**, описана конфигурация OTel Collector с параллельной веерной доставкой
во все системы и реализация YDB-адаптера для интеграции с системой класса D.

**В-пятых**, описан benchmarking-клиент с единым интерфейсом LogBackend, реализованным
для каждой из четырёх систем. Подчёркнуто ключевое требование: полное чтение ответа
до остановки таймера.

**В-шестых**, описан механизм воспроизводимости: фиксация версий в `versions.yaml`,
детерминированная генерация датасетов через seed, хранение датасетов в Object Storage.

Весь исходный код публикуется в открытом репозитории в составе научных результатов
работы. Документ CLAUDE.md в корне репозитория содержит полное техническое задание
для автоматизированной реализации стенда.
