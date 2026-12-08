# Runbooks: observability for Node.js services

Hands-on exercises on the home lab, in the home-lab runbook format: a task, a script that
checks your work, and hints and a solution folded away at the bottom of each README.

```bash
cd runbooks/01-instrument-services
./setup.sh      # checks the platform pieces, deploys the scenario into nodejs-01
# ...work at the repo root: services/, deploy/, kubectl apply -k .
./verify.sh     # PASS/FAIL per acceptance criterion, run as often as you like
./cleanup.sh    # deletes the namespace
```

- Each runbook's `solution/` is the complete fixed tree. Don't open it before you're done.
- 01 starts from the services at the repo root. Later runbooks start from their own `app/`
  (02: runbook 01's solution plus the new problem), so they don't depend on your 01 work.
- Needs the home-lab repo next to this one (or `HOMELAB_DIR` pointing at it) for
  `runbooks/lib.sh`, and the platform's `monitoring` namespace with Tempo, Loki, and
  Prometheus's OTLP receiver on (2608-k8s-home-lab `clusters/home-lab/monitoring`).
  `OBS_NS` points the scripts at a copy of those backends in another namespace.

| # | Scenario | Skills |
| --- | --- | --- |
| [01](01-instrument-services/) | Instrument a new Node.js service: traces, metrics, logs | OTel SDK, Collector, context propagation, k8s attributes, cardinality, trace-log correlation |
| [02](02-third-party-api/) | Monitor a third-party API your service depends on | Client spans and retries, timeouts, outcome labels (whose fault), rate-limit quota, secrets in telemetry, vendor alerts |
