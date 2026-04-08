# Signoz — Observability Stack

Self-hosted SigNoz on EKS with a single ingestion endpoint for traces, metrics, and logs. The OpenTelemetry Demo (22 microservices) runs as a load source.

**Live:** https://signoz.locus-api-devo.com

![SigNoz Home](screenshots/home.png)

---

## Architecture

```
Your Services
    │
    │  OTLP gRPC/HTTP
    ▼
SigNoz OTel Collector  (AWS NLB, internal)
    │  single endpoint: <nlb-host>:4317 (gRPC) / :4318 (HTTP)
    ▼
ClickHouse 25.8  (gp3, 100Gi)
    ▼
SigNoz UI  →  ALB (HTTPS)  →  signoz.locus-api-devo.com
```

| Component | Spec |
|---|---|
| SigNoz | v0.117.1, EKS ap-south-1, arm64 |
| ClickHouse | 25.8-alpine, 1 shard, 100Gi gp3 |
| OTel Collector | 2 replicas, NLB (ports 4317 + 4318) |
| Ingress | Internet-facing ALB, ACM `*.locus-api-devo.com` |

---

## Sending Telemetry

Any OpenTelemetry-instrumented service points its exporter at the NLB endpoint. No sidecar or agent needed.

**OTLP endpoint (gRPC — preferred):**
```
k8s-signoz-signozot-e3374b3a7c-7fde39611bc8e8e2.elb.ap-south-1.amazonaws.com:4317
```

**OTLP endpoint (HTTP):**
```
http://<same-host>:4318
```

### SDK config examples

**Go:**
```go
exporter, _ := otlptracehttp.New(ctx,
    otlptracehttp.WithEndpoint("<nlb-host>:4318"),
    otlptracehttp.WithInsecure(),
)
```

**Python:**
```python
from opentelemetry.exporter.otlp.proto.grpc.trace_exporter import OTLPSpanExporter

exporter = OTLPSpanExporter(
    endpoint="<nlb-host>:4317",
    insecure=True,
)
```

**Java (env vars):**
```bash
OTEL_EXPORTER_OTLP_ENDPOINT=http://<nlb-host>:4317
OTEL_EXPORTER_OTLP_PROTOCOL=grpc
```

**Kubernetes workload (env vars — drop into any Deployment):**
```yaml
env:
  - name: OTEL_EXPORTER_OTLP_ENDPOINT
    value: "http://<nlb-host>:4317"
  - name: OTEL_EXPORTER_OTLP_PROTOCOL
    value: "grpc"
  - name: OTEL_SERVICE_NAME
    value: "my-service"
  - name: OTEL_RESOURCE_ATTRIBUTES
    value: "deployment.environment=devo,team=platform"
```

The NLB is `scheme: internal` — only reachable from within the VPC. No auth on the ingestion path (TLS optional; insecure for devo).

---

## What's Flowing

**Traces** — full distributed traces across all 22 demo services

![Traces Explorer](screenshots/traces.png)

**Logs** — structured logs with severity, service, and k8s context

![Logs Explorer](screenshots/logs.png)

**Metrics** — k8s infra metrics (replicasets, containers, CPU/memory) + span-derived RED metrics via spanmetrics connector

![Metrics Explorer](screenshots/metrics.png)

---

## Alerting

`HighP99Latency` — fires when any service P99 exceeds 2s over a 5-minute window. Eval every 1 minute. Notifies `admin@locus.sh`.

Visible on the home page as shown above.

---

## Capacity Planning

### Current limits

| Component | Requests | Limits | Bottleneck at |
|---|---|---|---|
| OTel Collector (×2) | 200m / 512Mi | 1 / 1Gi | ~8-10k spans/s per replica |
| ClickHouse | 1 / 4Gi | 4 / 12Gi | ~30-50k spans/s (single node) |
| SigNoz query | 200m / 256Mi | 1 / 1Gi | query concurrency, not ingest |

### What this setup handles today

- **Sustained ingest:** ~15,000 spans/sec before ClickHouse becomes the bottleneck
- **Storage:** 100Gi at ~1KB/span compressed = ~100M spans before expansion needed. gp3 supports online resize without downtime.
- **Retention:** 30 days. At 1k spans/s that's ~2.6TB/month uncompressed, ~260GB with ClickHouse LZ4 (~10:1 compression on trace data).
- **Query:** Single SigNoz replica handles ~20-30 concurrent dashboard users before query latency degrades.

### Scaling path

**Horizontal (collector):** The OTel Collector deployment scales independently. Going from 2 to 4 replicas doubles ingest headroom. The NLB distributes load across all replicas.

**Vertical (ClickHouse):** The main constraint. Current single-node handles devo load easily. For production:
- Add a second shard (`shardsCount: 2`) for write throughput
- Add replicas (`replicasCount: 2`) + ZooKeeper quorum (3 nodes) for HA
- Estimated capacity at 2 shards: ~80-100k spans/sec sustained

**Storage:** gp3 volumes expand online (`kubectl patch pvc`). No downtime.

**When to scale:**
- ClickHouse CPU > 60% sustained → scale vertically or add shard
- OTel Collector memory > 800Mi → add replicas or increase limits
- ClickHouse disk > 70% → expand PVC or reduce retention

### Not covered by this setup

- **Multi-region ingest:** needs a gateway collector tier in each region fanning into a central ClickHouse
- **>100k spans/sec:** requires ClickHouse cluster (3+ shards) + Redpanda as a buffer layer (already in the Helm chart, disabled)
- **HA for SigNoz UI:** requires moving auth state off SQLite to a shared store (not yet supported upstream)

---

## Deploy

```bash
# Add Helm repos
helm repo add signoz https://charts.signoz.io
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts

# SigNoz
cd k8s/signoz && ./deploy.sh install
kubectl apply -f ingress-alb.yaml

# k8s cluster metrics (pod phase, deployments, HPA, daemonsets, statefulsets)
cd k8s/k8s-infra && ./deploy.sh install

# OTel Demo (optional load source)
cd k8s/otel-demo && ./deploy.sh install
```

---

## Notes

**ClickHouse 25.8 is required.** The chart ships 24.1.2 which is missing profile settings SigNoz v0.117 depends on. Pinned to 25.8-alpine in values.yaml.

**Single SigNoz replica.** SQLite is single-writer. Two replicas with separate PVCs causes auth split-brain — half of login attempts fail. Keep `replicaCount: 1` until upstream adds shared state support.

**OTel Collector `health_check` extension.** The liveness probe targets `:13133`. Without explicitly binding `health_check` to `0.0.0.0:13133`, the probe kills the container on every startup.

**k8s-infra on large clusters.** `k8sclusterreceiver` on a 50+ node cluster generates high metric volume. Only `clusterMetrics` preset is enabled — kubelet, hostmetrics, and log collection are disabled to keep load manageable. The SigNoz OTel Collector limit is set to 2Gi to absorb the ingest. At 15k+ spans/s or very large clusters, consider increasing further.
