#!/usr/bin/env bash
# Runbook 02: shift-report v2, instrumented as runbook 01 left it, now calling a third-party
# tariff API that is slow, rate limited and sometimes rejects its key. With traffic.
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
HOMELAB_DIR="${HOMELAB_DIR:-$ROOT/../2608-k8s-home-lab}"
source "$HOMELAB_DIR/runbooks/lib.sh"
NS=nodejs-02
OBS_NS="${OBS_NS:-monitoring}"   # where the platform runs Tempo, Loki, Prometheus, Grafana

echo "Platform prerequisites (namespace $OBS_NS):"
for svc in tempo loki prometheus grafana; do
  check "Service $svc exists" kubectl -n "$OBS_NS" get svc $svc
done
check "Prometheus accepts OTLP (--web.enable-otlp-receiver)" bash -c \
  "kubectl get --raw /api/v1/namespaces/$OBS_NS/services/prometheus:9090/proxy/api/v1/status/flags |
   jq -e '.data[\"web.enable-otlp-receiver\"] == \"true\"'"
if ((fails)); then
  echo "Missing platform pieces: see 2608-k8s-home-lab clusters/home-lab/monitoring."; exit 1
fi

ensure_ns $NS
# verify.sh only counts telemetry that arrived after this moment: the backends are shared
# and keep data from earlier attempts.
kubectl annotate namespace $NS runbook.nodejs-observability/started-at="$(date +%s)" --overwrite >/dev/null

# The vendor: its API key (made here, never in git) and the service itself.
if ! kubectl -n $NS get secret tariff-api-key >/dev/null 2>&1; then
  kubectl -n $NS create secret generic tariff-api-key --from-literal=key="tk_live_$(openssl rand -hex 12)" >/dev/null
fi
kubectl -n $NS create configmap tariff-api-src --from-file="$HERE/vendor/server.js" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n $NS apply -f "$HERE/vendor/tariff-api.yaml" >/dev/null
kubectl -n $NS rollout restart deploy/tariff-api >/dev/null   # fresh /stats, current source

kubectl apply -k "$HERE/app" >/dev/null
kubectl -n $NS apply -f "$HERE/loadgen.yaml" >/dev/null

echo "Waiting for the services (npm install on a Pi takes a minute)..."
for d in tariff-api otel-collector shift-report line-counts loadgen; do
  kubectl -n $NS rollout status deploy/$d --timeout=300s >/dev/null || { echo "deploy/$d not ready"; exit 1; }
done
kubectl -n $NS get pods
echo
echo "Ready. Traffic is flowing:  kubectl -n $NS logs deploy/loadgen -f"
echo "Edit runbooks/02-third-party-api/app/, then:  kubectl apply -k $HERE/app"
