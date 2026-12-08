#!/usr/bin/env bash
# Runbook 01: checks the three signals in the platform's backends, and that they point at each
# other. Only telemetry that arrived after setup.sh counts: the backends are shared and keep
# earlier attempts, and every query is scoped to nodejs-01: other runbooks run the same
# services under the same names. Queries go through the API server's service proxy.
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
HOMELAB_DIR="${HOMELAB_DIR:-$ROOT/../2608-k8s-home-lab}"
source "$HOMELAB_DIR/runbooks/lib.sh"
NS=nodejs-01
OBS_NS="${OBS_NS:-monitoring}"
P=/api/v1/namespaces/$OBS_NS/services

START=$(kubectl get namespace $NS -o jsonpath='{.metadata.annotations.runbook\.nodejs-observability/started-at}' 2>/dev/null)
[[ -n "$START" ]] || { echo "Namespace $NS has no start time: run ./setup.sh first."; exit 1; }
NOW=$(date +%s)
WIN=$(( NOW - START )); (( WIN < 60 )) && WIN=60     # PromQL range covering this attempt only

raw() { kubectl get --raw "$1" 2>/dev/null; }
enc() { jq -rn --arg v "$1" '$v|@uri'; }
tempo()   { raw "$P/tempo:3200/proxy/api/search?limit=${2:-20}&start=$START&end=$NOW&q=$(enc "$1")"; }
loki()    { raw "$P/loki:3100/proxy/loki/api/v1/query_range?limit=${2:-50}&start=${START}000000000&query=$(enc "$1")"; }
promval() { raw "$P/prometheus:9090/proxy/api/v1/query?query=$(enc "$1")" | jq -r '.data.result[0].value[1] // "0"' 2>/dev/null; }
count_traces() { tempo "$1" "${2:-20}" | jq '.traces | length' 2>/dev/null || echo 0; }
gt0() { awk -v v="$1" 'BEGIN { exit !(v > 0) }'; }
# Series of this attempt: present at some point since setup.sh.
recent() { echo "last_over_time($1[${WIN}s])"; }

echo "Collector"
COLL=$(kubectl -n $NS get pods -o json | jq -r '[.items[] | select(any(.spec.containers[]; .image | test("opentelemetry-collector"))) | select(any(.status.conditions[]?; .type=="Ready" and .status=="True"))] | length')
check "an OpenTelemetry Collector pod is Ready in $NS" test "${COLL:-0}" -ge 1
APPS_ENV=$(kubectl -n $NS get deploy shift-report line-counts -o json | jq -r '[.items[].spec.template.spec.containers[].env[]? | select(.name=="OTEL_EXPORTER_OTLP_ENDPOINT" or .name=="OTEL_EXPORTER_OTLP_TRACES_ENDPOINT") | .value] | join(" ")')
check "both services set an OTLP endpoint, and it is not a backend (got '$APPS_ENV')" \
  bash -c '[[ $(wc -w <<<"$1") -ge 2 ]] && ! grep -qE "tempo|loki|prometheus" <<<"$1"' _ "$APPS_ENV"

echo "Traces"
check "Tempo has traces from shift-report" test "$(count_traces '{ resource.k8s.namespace.name = "nodejs-01" && resource.service.name = "shift-report" }')" -gt 0
check "Tempo has traces from line-counts" test "$(count_traces '{ resource.k8s.namespace.name = "nodejs-01" && resource.service.name = "line-counts" }')" -gt 0
check "one trace spans both services (context propagated)" \
  test "$(count_traces '{ resource.k8s.namespace.name = "nodejs-01" && resource.service.name = "shift-report" && kind = server } >> { resource.k8s.namespace.name = "nodejs-01" && resource.service.name = "line-counts" && kind = server }')" -gt 0
check "a custom span 'build-report' carries the line as report.line" \
  test "$(count_traces '{ name = "build-report" && span.report.line =~ "line-.*" }')" -gt 0
check "spans carry k8s.pod.name and k8s.namespace.name" \
  test "$(count_traces "{ resource.service.name = \"shift-report\" && resource.k8s.namespace.name = \"$NS\" && resource.k8s.pod.name =~ \"shift-report-.*\" }")" -gt 0
check "failed upstream calls show as error spans" \
  test "$(count_traces '{ resource.k8s.namespace.name = "nodejs-01" && resource.service.name = "shift-report" && kind = server && status = error }')" -gt 0

echo "Metrics"
check "Prometheus has shift-report's HTTP server duration histogram" \
  gt0 "$(promval "sum($(recent 'http_server_request_duration_seconds_count{job="shift-report", k8s_namespace_name="nodejs-01"}'))")"
check "the HTTP metrics use the route template, not the raw path" \
  gt0 "$(promval "count($(recent 'http_server_request_duration_seconds_count{job="shift-report", k8s_namespace_name="nodejs-01", http_route="/report/:line"}'))")"
check "a custom counter shift_reports_total exists, split by result" \
  test "$(promval "count(count by (result) ($(recent 'shift_reports_total{job="shift-report", k8s_namespace_name="nodejs-01"}')))")" -ge 2
# Histogram buckets left out: they multiply every series by ~15 whatever the labels are.
# A correct solution peaks at 4 (6-8 while a pod is replaced: the pod name is a label); a
# date label reached 27 within a minute on the test run.
MAXV=$(promval "max(count by (__name__, job) ($(recent '{job=~"shift-report|line-counts", k8s_namespace_name="nodejs-01", __name__!~".*_bucket|target_info"}')))")
check "no metric has more than 15 series per service (no date, path or id as a label; most: ${MAXV%.*})" \
  awk -v v="$MAXV" 'BEGIN { exit !(v > 0 && v <= 15) }'

echo "Logs"
LINES=$(kubectl -n $NS logs deploy/shift-report -c app --tail=50 2>/dev/null)
check "shift-report logs JSON to stdout" bash -c 'jq -e . >/dev/null 2>&1 <<<"$1" && test -n "$1"' _ "$LINES"
check "its stdout log lines carry trace_id" grep -q '"trace_id"' <<<"$LINES"
NLOKI=$(loki '{service_name="shift-report", k8s_namespace_name="nodejs-01"} | trace_id != ""' | jq '[.data.result[].values[]] | length' 2>/dev/null || echo 0)
check "Loki has shift-report log lines with trace_id" test "${NLOKI:-0}" -gt 0
check "Loki has line-counts log lines" \
  test "$(loki '{service_name="line-counts", k8s_namespace_name="nodejs-01"}' | jq '[.data.result[].values[]] | length' 2>/dev/null || echo 0)" -gt 0
# The real test: take a trace that went through both services and find its logs.
TID=$(tempo '{ resource.k8s.namespace.name = "nodejs-01" && resource.service.name = "shift-report" && kind = server && status = error } >> { resource.k8s.namespace.name = "nodejs-01" && resource.service.name = "line-counts" }' 5 |
  jq -r '.traces[0].traceID // empty' 2>/dev/null)
if [[ -n "$TID" ]]; then
  NT=$(loki "{service_name=~\"shift-report|line-counts\", k8s_namespace_name=\"nodejs-01\"} | trace_id=\"$TID\"" | jq -r '[.data.result[].stream.service_name] | unique | length' 2>/dev/null)
  check "a failed request's trace ($TID) finds log lines from both services in Loki" test "${NT:-0}" -ge 2
else
  fail "no failed cross-service trace to follow into Loki"
fi
summary
