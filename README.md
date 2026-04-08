# Locus Devo Observability Stack

SigNoz observability platform deployed on Locus Devo EKS (AWS ap-south-1), with the OpenTelemetry Demo application generating live telemetry.

## Architecture

```
OTel Demo (22 services)
        │
        ▼
OTel Collector (otel-demo namespace)
        │  OTLP gRPC
        ▼
SigNoz OTel Collector NLB  ← single ingestion endpoint for all telemetry
  k8s-signoz-signozot-e3374b3a7c-...elb.ap-south-1.amazonaws.com:4317
        │
        ▼
   ClickHouse 25.8
        │
        ▼
SigNoz Query Service → ALB → https://signoz.locus-api-devo.com
```

## Stack

| Component | Details |
|---|---|
| SigNoz | v0.117.1, single replica (SQLite), gp3 20Gi PVC |
| ClickHouse | 25.8-alpine, 1 shard × 1 replica, gp3 100Gi PVC |
| ZooKeeper | 1 replica (devo), gp3 10Gi PVC |
| OTel Collector | 2 replicas, AWS NLB (internal), ports 4317+4318 |
| OTel Demo | 22 microservices, Helm chart v0.40.6 |
| Ingress | Dedicated internet-facing ALB, ACM wildcard cert |
| Cluster | EKS 1.33, ARM64 (m8g/m7g/c8g), ap-south-1 |

## Access

- **UI**: `https://signoz.locus-api-devo.com`
- **OTLP gRPC**: `k8s-signoz-signozot-e3374b3a7c-7fde39611bc8e8e2.elb.ap-south-1.amazonaws.com:4317`
- **OTLP HTTP**: same host `:4318`

## Namespaces

- `signoz` — SigNoz stack
- `otel-demo` — OpenTelemetry Demo application

## Deploy

### Prerequisites

```bash
# kubectl context must point to locus-devo
kubectl config use-context <locus-devo-context>

# Helm repos
helm repo add signoz https://charts.signoz.io
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
helm repo update
```

### 1. SigNoz

```bash
cd k8s/signoz
./deploy.sh install

# Apply dedicated internet-facing ALB for UI
kubectl apply -f ingress-alb.yaml
```

### 2. OTel Demo

```bash
cd k8s/otel-demo
./deploy.sh install
```

## Key Design Decisions

### ClickHouse 25.8 LTS (not chart default 24.1.2)
SigNoz v0.117.1 requires CH 25.8+ for:
- `query_plan_max_limit_for_lazy_materialization` (added CH 24.7)
- `secondary_indices_enable_bulk_filtering` (added CH 25.8)
- JSON column type with `enable_json_type=1` (CH 24.8+)

### Single SigNoz replica
SigNoz uses SQLite for auth/config state. Multiple replicas each get their own PVC (separate SQLite files), causing split-brain auth failures. Single replica is required for self-hosted devo.

### Dedicated internet-facing ALB for UI
The cluster shared ALB uses `scheme: internal`. A dedicated ALB (`eks-signoz-alb`) with `scheme: internet-facing` was created for SigNoz UI, using the `*.locus-api-devo.com` ACM wildcard cert. No `group.name` annotation — isolated from other services.

### OTel Collector health_check extension
The demo chart's OTel Collector liveness/readiness probes target port 13133. The `health_check` extension must be explicitly configured with `endpoint: 0.0.0.0:13133` and listed in `service.extensions`. Without it, the collector gets liveness-probe-killed in a loop.

### load-generator memory
Locust (Python) requires ~512Mi request / 1Gi limit. The chart default of 256Mi causes OOMKill.

### OTel Collector memory
The chart's default collector config includes `k8s_cluster` receiver which loads all cluster state into memory. 512Mi request / 1Gi limit is required.

## Alerting

Alert rule created via SigNoz API:
- **HighP99Latency**: fires when P99 trace duration > 2s for any service over a 5-minute window
- Notification channel: `platform-alerts-email` → admin@locus.sh
- Eval frequency: 1 minute
- Rule type: `threshold_rule` (supported types in v0.117: `promql_rule`, `threshold_rule`)

## Dashboard

"OTel Demo — Service Health" dashboard with 4 panels:
1. P99 latency by service (graph, grouped by `serviceName`)
2. Error rate by service — `(error spans / total) * 100` (formula query)
3. Request rate by service in ops/sec (graph)
4. Total span volume (stat panel)
