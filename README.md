# nodejs-observability

Two small Node.js services, `shift-report` and `line-counts`, and runbooks for making them
observable with OpenTelemetry on the home lab: traces across both services, metrics without
unbounded labels, and logs that carry their trace id.

This repo holds **what runs**: the services, their manifests and the runbooks. **Where it may
run**, and the shared backends (Tempo, Loki, Prometheus with its OTLP receiver, Grafana in
namespace `monitoring`), are the platform's job, in
[2608-k8s-home-lab](https://github.com/Akus/2608-k8s-home-lab) `clusters/home-lab/monitoring`.

```
 loadgen ──► shift-report ──fetch()──► line-counts        GET /report/:line?date=
                                                          GET /counts/:line?date=
```

- **shift-report**: the end-of-shift summary of a factory line (parts, scrap rate, best
  shift), built from line-counts' numbers.
- **line-counts**: a slow, flaky upstream: 20-300 ms per call, about 1 in 20 fails with 503.

As committed, the services are **uninstrumented**: `console.log`, no metrics, no tracing. That
is runbook 01's starting point.

## Layout

| Path | What |
| --- | --- |
| `services/<name>/` | `server.js` and `package.json` per service |
| `deploy/services.yaml` | Deployments and Services; each pod runs `npm install` in an init container, no image build |
| `kustomization.yaml` | Builds the source ConfigMaps; `kubectl apply -k .` deploys into `nodejs-01` |
| `runbooks/` | The practice runbooks ([index](runbooks/README.md)), each with its solution |

## Runbooks

| # | Runbook | Practises |
| --- | --- | --- |
| [01](runbooks/01-instrument-services/) | Instrument a new Node.js service: traces, metrics, logs | OTel SDK, Collector, context propagation, k8s attributes, cardinality, trace-log correlation |
| [02](runbooks/02-third-party-api/) | Monitor a third-party API your service depends on | Client spans and retries, timeouts, outcome labels, rate-limit quota, secrets in telemetry, vendor alerts |

Same format as the home-lab runbooks: `setup.sh`, `verify.sh`, `cleanup.sh`, and a README with
Situation, Task, Hints and Solution folded away. They practise in namespace `nodejs-NN`, source
the home-lab `runbooks/lib.sh` through `HOMELAB_DIR` (default `../2608-k8s-home-lab`), and
need the platform's `monitoring` stack.
