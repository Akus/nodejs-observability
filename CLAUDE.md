# CLAUDE.md

The application side of the Node.js observability practice track. Overview and runbook list:
[README.md](README.md). The platform it runs on, and the working rules that apply here too, are
in the [2608-k8s-home-lab](https://github.com/Akus/2608-k8s-home-lab) repo's CLAUDE.md.

## Rules specific to this repo

- The services at the root stay **uninstrumented**: they are runbook 01's starting point.
  Instrumented code belongs in `runbooks/NN-*/`: `solution/`, or a later runbook's starting
  tree `app/` (02 starts from 01's solution).
- Platform pieces (namespaces beyond the practice ones, Tempo, Loki, Prometheus and Grafana
  config, Argo CD Applications) belong in 2608-k8s-home-lab `clusters/home-lab/monitoring`,
  not here. The OpenTelemetry Collector is the app's and lives here.
- Commit and push only when asked, and as separate steps. Stage paths explicitly.
- Images must run on `linux/arm64` (Raspberry Pi 4).
- Runbooks practise in namespace `nodejs-NN` (home-lab runbooks own `rb-NN`), source the
  home-lab `runbooks/lib.sh` via `HOMELAB_DIR`, and are tested end to end: verify fails before
  the fix and passes after it, with measured numbers in the Solution.
- The backends are shared: verify counts only telemetry that arrived after `setup.sh` (the
  namespace's `runbook.nodejs-observability/started-at` annotation), so an earlier attempt
  can't make it pass.
- No metric label may take an unbounded value (dates, paths, ids): it is the lab's shared
  Prometheus.
