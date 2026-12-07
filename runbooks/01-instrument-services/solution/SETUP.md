# The setup: OpenTelemetry for two Node.js services on Kubernetes

Runbook 01's solution: what runs, how the three signals get from the code to Grafana, and why
each piece is configured the way it is. Built and measured on a two-node Raspberry Pi 4 cluster (arm64,
Kubernetes 1.31) on 2026-12-07.

## The pieces

```
 nodejs-01 (this repo)
  loadgen ──► shift-report ──fetch()──► line-counts
                   │                         │
                   └──── OTLP/HTTP :4318 ────┘
                                 ▼
                        otel-collector
              receive → memory_limiter → k8s_attributes → batch
 ────────────────────┬───────────┼─────────────┬──────────────────────
 monitoring    OTLP/gRPC     OTLP/HTTP      OTLP/HTTP
 (platform)          ▼           ▼             ▼
                   tempo       loki       prometheus
                     └───────────┼─────────────┘
                                 ▼
                       grafana (dash.home.lan)
```

The split follows the lab's rule: this repo holds what runs (the services, their manifests,
the collector that belongs to them); the platform repo, 2608-k8s-home-lab, holds where it
runs and the shared backends, in `clusters/home-lab/monitoring`, deployed by Argo CD. The
backends keep data on PVCs: traces 72 h, logs 7 days, metrics 15 days.

| Component | Image | File | Role |
| --- | --- | --- | --- |
| shift-report | `node:24.23.0-alpine` | `services/shift-report/` | `GET /report/:line?date=` → calls line-counts, builds the shift summary |
| line-counts | `node:24.23.0-alpine` | `services/line-counts/` | `GET /counts/:line?date=` → 20-300 ms, 1 in 20 fails with 503, unknown line 404 |
| otel-collector | `otel/opentelemetry-collector-contrib:0.166.0` | `deploy/collector.yaml` | The only endpoint the services know; adds k8s metadata, routes each signal |
| tempo | `grafana/tempo:2.10.10` | platform: `tempo.yaml` | Traces, OTLP in on 4317/4318, TraceQL on 3200 |
| loki | `grafana/loki:3.6.23` | platform: `loki.yaml` | Logs, native OTLP in on `/otlp`, LogQL on 3100 |
| prometheus | `prom/prometheus:v3.6.0` | platform: `prometheus.yaml` | The lab's Prometheus: scrapes the cluster, and takes OTLP on `/api/v1/otlp` (`--web.enable-otlp-receiver`) |
| grafana | `grafana/grafana:12.3.0` | platform: `grafana-datasources.yaml` | The lab's Grafana, with Tempo and Loki linked: trace → logs, log → trace |
| loadgen | `curlimages/curl:8.10.1` | `runbooks/01-instrument-services/loadgen.yaml` | 2 requests/s, random line and date, ~1 in 10 for the missing `line-9` |

### How the services are deployed

No image build: each pod's init container copies the source from a ConfigMap and runs
`npm install`, then the app container starts from that `emptyDir`. The ConfigMaps come from a
kustomize `configMapGenerator`, whose hash suffix changes with the code, so
`kubectl apply -k .` is a full redeploy. It stands in for `docker build`; in production the
same files go into an image.

## The application side

### `tracing.js`: the SDK, loaded first

Started with `node --require ./tracing.js server.js`. Instrumentations work by patching
modules when they are `require`d, so the SDK must be running before `server.js` loads
`express`. Started from inside `server.js`, nothing gets patched and no error says so.

| Instrumentation | Gives |
| --- | --- |
| `instrumentation-http` | Server spans, `http.server.request.duration` histogram, `traceparent` read from incoming requests. `/healthz` ignored: probes are not traffic |
| `instrumentation-express` | The route template (`/report/:line`) as span name and as `http.route` on the metrics |
| `instrumentation-undici` | Client spans and outgoing `traceparent` for `fetch()`, which is undici, not `http` |
| `instrumentation-pino` | `trace_id`, `span_id`, `trace_flags` on every log line written inside a span, and the record sent to the OTel logs SDK |

Everything else comes from the environment, so the code holds no endpoints:

```yaml
OTEL_SERVICE_NAME: shift-report               # → service.name on every signal
OTEL_EXPORTER_OTLP_ENDPOINT: http://otel-collector:4318
OTEL_EXPORTER_OTLP_PROTOCOL: http/protobuf
OTEL_TRACES_EXPORTER / OTEL_METRICS_EXPORTER / OTEL_LOGS_EXPORTER: otlp
OTEL_METRIC_EXPORT_INTERVAL: "15000"          # default is 60 s
```

On SIGTERM, `tracing.js` calls `sdk.shutdown()` (flushes buffered spans, metrics and logs)
and then exits. The original `server.close(() => process.exit(0))` would have exited first and
dropped the last batch, so `server.js` now only closes the server.

### What the code adds by hand

- **Custom span** `build-report` around the report arithmetic, with attribute `report.line`.
  Started with `startActiveSpan`, so it is a child of the request's server span.
- **Custom counter** `shift.reports` with one label, `result` = `ok` | `not_found` |
  `upstream_error`. Arrives in Prometheus as `shift_reports_total`.
- **Structured logs** with `pino` instead of `console.log`: `log.warn({ line, date,
  upstream_status }, 'line-counts failed')`. The fields are queryable in Loki and the trace ids
  come for free.

## The collector

| Stage | Config | Why |
| --- | --- | --- |
| Receiver | `otlp`, gRPC 4317 and HTTP 4318 | The services use HTTP; gRPC is there for anything else |
| `memory_limiter` | 80% of the 256 Mi limit, checked every second | Refuses data before the pod is OOM-killed; must come first |
| `k8s_attributes` | `pod_association: connection`, `filter: namespace nodejs-01` | Finds the sending pod by source IP and adds `k8s.namespace.name`, `k8s.pod.name`, `k8s.deployment.name`, `k8s.node.name` |
| `batch` | defaults | Fewer, larger requests to the backends |
| Exporters | `otlp_grpc/tempo`, `otlp_http/loki`, `otlp_http/prometheus` | One per backend, addressed across namespaces (`tempo.monitoring:4317`, ...); all three speak OTLP natively |

RBAC is a **Role**, not a ClusterRole: `get/list/watch` on `pods` (to match the IP) and on
`apps/replicasets` (to walk from pod to Deployment). The namespace filter is what makes a Role
enough. Association by connection works because the services talk to the collector's Service
directly; there is no proxy or SNAT in between to hide the pod IP.

In collector 0.166, `otlp` → `otlp_grpc`, `otlphttp` → `otlp_http` and `k8sattributes` →
`k8s_attributes`. The old names still work and log a deprecation warning.

The collector's own metrics are on `:8888/metrics`; `otelcol_exporter_send_failed_*` is the
first thing to look at when a backend shows nothing. For a closer look, add a `debug`
exporter with `verbosity: detailed` to a pipeline and read the collector's log.

## How each backend stores what it gets

**Prometheus** (OTLP translation, Prometheus 3 defaults; the `otlp:` block of the platform's
`prometheus.yml`):
- Dots become underscores, units and `_total` are appended: `http.server.request.duration`
  (seconds) → `http_server_request_duration_seconds_{bucket,sum,count}`, `shift.reports` →
  `shift_reports_total`.
- `service.name` becomes `job`, `service.instance.id` becomes `instance`. Other resource
  attributes go to `target_info`, except those listed under `otlp.promote_resource_attributes`:
  here `k8s.namespace.name`, `k8s.deployment.name`, `k8s.pod.name`.
- `out_of_order_time_window: 30m`, because pushes from several pods don't arrive in order.

**Loki** (native OTLP, `allow_structured_metadata: true`):
- `service.name` → stream label `service_name`; a few other resource attributes become labels
  too (`k8s_namespace_name`, `k8s_pod_name`, ...).
- `trace_id`, `span_id` and the log attributes become **structured metadata**, not labels:
  queried with `{service_name="shift-report"} | trace_id="..."` and costing no index.

**Tempo**: spans as sent; resource attributes searchable as `resource.*`, span attributes
as `span.*`, for example `{ resource.service.name = "shift-report" && status = error }` or
`{ resource.service.name = "shift-report" } >> { resource.service.name = "line-counts" }`
(a shift-report span with a line-counts descendant).

## Grafana correlations

Provisioned in the platform's `grafana-datasources.yaml`, so they work from the first request:

- **Tempo → Loki** (`tracesToLogsV2`): a span's "Logs for this span" button runs
  `{service_name="<span's service>"} | trace_id="<trace>"`, ±5 min around the span.
- **Loki → Tempo** (`derivedFields`, `matcherType: label`): the `trace_id` structured metadata
  field becomes a link to the trace.

Not set up, and good next exercises:

- **Prometheus → Tempo** (exemplars): needs Prometheus's `--enable-feature=exemplar-storage`
  flag, exemplars sent with the histogram, and `exemplarTraceIdDestinations` on the
  Prometheus datasource. A practice copy with only the datasource setting returned no
  exemplars.
- **Service graph**: reads `traces_service_graph_*` metrics, which Tempo's metrics-generator
  (not enabled) or the collector's `servicegraph` connector would have to produce.

## Cardinality

Every distinct label set is one series, and a histogram multiplies that by its bucket count.
Measured:

- `http_server_request_duration_seconds_bucket`: 90 series = 2 services × 3 status codes × 15
  buckets. Any new label value costs 15 series, not 1.
- Without buckets, at most 4 series per metric and service (6 while a pod is replaced, because
  the pod name is promoted to a label).
- Adding the request's `date` to the counter as a test: 27 series in 50 s, 33 a minute later,
  and growing with every new date. Request ids or trace ids would grow without limit.

The route template (`/report/:line`) instead of the raw path is what keeps the HTTP metrics
bounded. It needs the express instrumentation: without it the route is unknown.

## Measured (2026-12-07, Raspberry Pi 4)

| | |
| --- | --- |
| Baseline services up (`setup.sh`, images cached) | 30 s |
| Redeploy with the OTel packages (rollout, mostly `npm install`) | 46-67 s; `npm install` alone 40 s |
| From `kubectl apply` to every signal queryable | 94-102 s |
| Collector at 2 req/s | 16m CPU, 48 Mi |
| Tempo / Loki (practice copies, emptyDir) | 56m / 50 Mi, 37m / 74 Mi |
| Each Node service, instrumented | 23-38m CPU, ~30 Mi |

Without the undici instrumentation, everything still looks fine until you try to follow a
request: shift-report's spans end at its own server span and line-counts starts a new trace
for every call. Nothing errors.

## Other ways to build it

- **Zero-code:** `NODE_OPTIONS=--require @opentelemetry/auto-instrumentations-node/register`
  with the same env replaces `tracing.js`; `@opentelemetry/api` is still needed for custom
  spans and metrics. More packages to install.
- **Pull metrics:** a Prometheus exporter on `/metrics` and a scrape job. `up == 0` then tells
  you a target is down; with push you only see data stop.
- **Logs from stdout:** a collector DaemonSet with the `filelog` receiver tailing
  `/var/log/pods`. Survives a collector outage and catches crash output the SDK never sees, at
  the cost of a privileged DaemonSet with a hostPath mount. Often run alongside OTLP logs.
- **At scale:** an agent collector per node plus a gateway Deployment, so tail sampling,
  batching and backend credentials live in one place.
