# 01: Instrument a new Node.js service: traces, metrics, logs

> **Practice namespace `nodejs-01`.** You only create things there. The backends are the
> platform's, in namespace `monitoring` (2608-k8s-home-lab `clusters/home-lab/monitoring`):
> Tempo, Loki, the lab Prometheus with its OTLP receiver on, and the lab Grafana. Your
> telemetry lands next to everything else the lab collects; `verify.sh` only counts what
> arrived after your `setup.sh`. The pods run `npm install` at start, so they need internet
> access, as the cluster has.

## Situation

The application team hands over two new Node.js services that go to production next week:

- **shift-report** answers `GET /report/:line?date=YYYY-MM-DD` with the end-of-shift summary
  of a factory line (parts, scrap rate, best shift). It gets the raw numbers from
- **line-counts**, which stands in for a slow and flaky historian: 20-300 ms per call, and
  about 1 call in 20 fails with a 503.

They work, but nobody could run them: logs are plain `console.log` text, there are no
metrics, and when shift-report answers 502 nobody can tell whether line-counts failed, was
slow, or was never called. The platform standard is **OpenTelemetry**: each app namespace runs
a collector, services send OTLP to it, and the collector forwards to the platform's backends.
Make these two services operable before they ship.

```
 nodejs-01 (yours)                                  monitoring (the platform's)
 ─────────────────────────────────────────          ─────────────────────────────────
  loadgen ──► shift-report ──fetch()──► line-counts
                   │                         │
                   └──── OTLP ───┬───────────┘
                                 ▼
                        otel-collector  ─── traces ──► tempo:4317 (OTLP gRPC)
                       (you build this,  ── logs ────► loki:3100/otlp
                        and everything   ── metrics ─► prometheus:9090/api/v1/otlp
                        above it)                          │
                                                       grafana (dash.home.lan)
```

`setup.sh` checks that the platform pieces exist, then deploys the two services from the repo
root and a load generator: two requests a second, random lines and dates, about 1 in 10 for a
line that doesn't exist.

## Task

Work at the repo root: `services/` is the source, `deploy/` the manifests, and
`kubectl apply -k .` deploys both (a code change rolls the pods; see the comment in
`kustomization.yaml`). Don't change anything in `monitoring`.

1. **Collector.** Run an OpenTelemetry Collector in `nodejs-01` that receives OTLP from the
   services and sends traces to Tempo, metrics to Prometheus and logs to Loki. It adds
   `k8s.namespace.name` and `k8s.pod.name` to everything it receives, so the services
   don't have to know where they run.
2. **Traces.** Both services are traced, and a request is **one trace across both services**.
   Failed requests show as error spans. shift-report has a custom span `build-report` around
   the report arithmetic, with the line as attribute `report.line`.
3. **Metrics.** The standard HTTP server duration histogram, labelled by route template
   (`/report/:line`), not by raw path. A custom counter `shift.reports` with a `result`
   label (`ok`, `not_found`, `upstream_error`). **No metric may have a label whose values grow
   without bound**: no date, raw path, request id or trace id. This is the lab's shared
   Prometheus.
4. **Logs.** Structured JSON on stdout (`kubectl logs` must stay useful), every line written
   during a request carrying its `trace_id`, and the same records in Loki, so that from a
   failed trace you find the log lines of **both** services.
5. The services send only to the collector, never straight to a backend.

```bash
cd runbooks/01-instrument-services
./setup.sh                                    # under a minute with the images cached
kubectl -n nodejs-01 logs deploy/loadgen -f   # the traffic
# ...edit services/ and deploy/ at the repo root, then from the root:
kubectl apply -k .
./verify.sh                                   # 17 checks; give data a minute to arrive
./cleanup.sh
```

Grafana is `http://dash.home.lan` (anonymous users can only view; log in as admin for
Explore). The runbook scripts expect the home-lab repo next to this one; point `HOMELAB_DIR`
at it otherwise.

When verify passes, answer these in Grafana; they are the reason for the exercise:

- What share of shift-report's 502s come from line-counts answering 503, and what share from
  something else? (Prometheus and Tempo can both answer it; do they agree?)
- What is p95 latency of `/report/:line`, and how much of it is line-counts? (Tempo, a slow
  trace, the span timeline.)
- Start from one `line-counts failed` log line in Loki and get to the trace, then back to the
  log lines of the other service.

<details><summary>Hints</summary>

- **Instrumentation must load before the app.** Instrumentations patch modules as they are
  `require`d, so put the SDK in its own file and start node with `--require ./tracing.js`.
  Started from inside `server.js` after `require('express')`, nothing gets patched.
- Packages: `@opentelemetry/sdk-node` plus one instrumentation per library, or
  `@opentelemetry/auto-instrumentations-node`, which bundles them all (more to install, on a Pi).
  For the custom span and counter, `@opentelemetry/api`.
- The SDK configures itself from the environment: `OTEL_SERVICE_NAME`,
  `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_PROTOCOL`, `OTEL_TRACES_EXPORTER`,
  `OTEL_METRICS_EXPORTER`, `OTEL_LOGS_EXPORTER`, `OTEL_METRIC_EXPORT_INTERVAL` (default 60 s).
  Configuring through env keeps the code free of endpoints.
- **The trace stops at shift-report?** Look at how it calls line-counts. Node's global
  `fetch()` is not the `http` module, so the http instrumentation never sees the call, and no
  `traceparent` header goes out. Which library does `fetch` use underneath?
- Logs: with `pino` and `@opentelemetry/instrumentation-pino`, every line logged inside a
  span gets `trace_id` and `span_id`, and the records are also handed to the OTel logs SDK.
  `console.log` gets neither.
- Collector: the `otel/opentelemetry-collector-contrib` image has everything here. In 0.166 some
  component names changed (`otlp` exporter → `otlp_grpc`, `otlphttp` → `otlp_http`,
  `k8sattributes` → `k8s_attributes`); the old names still work and log a warning. The
  backends are in another namespace: `tempo.monitoring`, and so on.
- The k8s attributes processor finds the sending pod by the connection's source IP, then reads
  the pod from the API: its ServiceAccount needs RBAC for that. How little can you grant?
- Not seeing anything? Add a `debug` exporter (`verbosity: detailed`) to a pipeline and read
  the collector's logs; and check the collector's own counters on `:8888/metrics`
  (`otelcol_exporter_send_failed_*`).
- How the backends store what you send: Prometheus turns `shift.reports` into
  `shift_reports_total` and `service.name` into the `job` label; Loki turns `service.name`
  into the stream label `service_name` and keeps `trace_id` as structured metadata, queried as
  `{service_name="shift-report"} | trace_id="..."`.
- To check the cardinality rule yourself:
  `count by (__name__, job) ({job=~"shift-report|line-counts", __name__!~".*_bucket"})`.

</details>

<details><summary>Solution</summary>

The complete fixed tree is in [`solution/`](solution/): the repo root's `services/`,
`deploy/` and `kustomization.yaml` after the fix. [`solution/SETUP.md`](solution/SETUP.md)
explains every piece. Apply it as is to compare with your own:

```bash
kubectl apply -k runbooks/01-instrument-services/solution
./verify.sh
```

In short, five changes:

1. A `tracing.js` per service starting the OTel `NodeSDK` with the http, express, **undici**
   (Node's `fetch()`) and pino instrumentations, loaded with `node --require ./tracing.js`,
   flushing on SIGTERM.
2. The OTel packages and `pino` in each `package.json`.
3. In the code: `pino` instead of `console.log`, the `build-report` span with
   `startActiveSpan`, the `shift.reports` counter with only a `result` label.
4. In `deploy/services.yaml`: the new start command and the `OTEL_*` environment pointing at
   `http://otel-collector:4318`.
5. `deploy/collector.yaml`: OTLP receiver → `memory_limiter`, `k8s_attributes` (a Role for
   pods and replicasets), `batch` → `tempo.monitoring`, `loki.monitoring` and
   `prometheus.monitoring` over OTLP.

### Measured (2026-12-07, on the Pis)

Tested against the platform's `monitoring` manifests from 2608-k8s-home-lab, deployed into a
scratch namespace before they reached the live stack (`OBS_NS=<namespace>` points the scripts
at such a copy).

- **verify:** all 17 fail after `setup.sh`; all 17 pass 102 s after
  `kubectl apply -k solution` (46 s of it the rollout, mostly `npm install`). After
  `cleanup.sh` and a new `setup.sh`, all 17 fail again although the backends still hold the
  first attempt's data: verify only looks at what arrived after setup.
- **Footprint** under the load generator's 2 requests a second (`kubectl top`): collector
  16m CPU / 48 Mi, each Node service 23-38m / ~30 Mi.
- **Cardinality:** the correct solution has 4 series at most per metric and service, buckets
  left out (6 measured while a pod was being replaced: the pod name is a label). Adding
  `date` to the counter's attributes as a test took it to 27 series in 50 s and 33 a minute
  later. That is why verify's limit is 15 and not 30.
- **The histogram itself:** `http_server_request_duration_seconds_bucket` had 90 series:
  2 services × 3 status codes × 15 buckets. Buckets are the hidden multiplier: every new label
  value costs 15 series, not 1.
- **Without the undici instrumentation** (tested by removing it): every other check passes,
  and exactly the two that need one trace through both services fail. shift-report's
  spans end at its own server span, and line-counts starts a new trace for every call.

Other ways to build it (zero-code instrumentation, pull metrics, logs from stdout with a
`filelog` DaemonSet, agent plus gateway collectors) are compared at the end of SETUP.md.

**What you just practised:** the three signals are cheap to emit and worthless unless they
share identifiers: `trace_id` in the logs, `service.name` on everything, the pod from the
collector. Most of the work is in context propagation and in keeping label values bounded.

</details>
