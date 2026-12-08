#!/usr/bin/env bash
# Runbook 02: checks how shift-report calls the tariff API and what it reports about it.
# Judged on telemetry since the current shift-report pod became ready (and after setup.sh):
# most checks are "never", and the code that ran before your last rollout doesn't count.
# Queries go through the API server's service proxy. Tempo is asked gently: simple TraceQL
# only, over the last 3 minutes at most. Structural queries (`>>`, `| count()`), or searches
# over 10 minutes of fresh traces, took the lab's Tempo (512Mi) past its memory limit.
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
HOMELAB_DIR="${HOMELAB_DIR:-$ROOT/../2608-k8s-home-lab}"
source "$HOMELAB_DIR/runbooks/lib.sh"
NS=nodejs-02
OBS_NS="${OBS_NS:-monitoring}"
P=/api/v1/namespaces/$OBS_NS/services
export LC_NUMERIC=C   # printf and awk read "0.5", whatever the shell's locale

START=$(kubectl get namespace $NS -o jsonpath='{.metadata.annotations.runbook\.nodejs-observability/started-at}' 2>/dev/null)
[[ -n "$START" ]] || { echo "Namespace $NS has no start time: run ./setup.sh first."; exit 1; }
# When the newest shift-report pod became Ready, plus 5 s for the old pod's last requests.
READY=$(kubectl -n $NS get pods -l app=shift-report -o json | jq -r '
  [.items[] | select(.metadata.deletionTimestamp == null) | .status.conditions[]? |
   select(.type == "Ready" and .status == "True") | .lastTransitionTime | fromdateiso8601] | max // empty')
[[ -n "$READY" ]] || { echo "No Ready shift-report pod in $NS."; exit 1; }
FROM=$(( READY + 5 > START ? READY + 5 : START ))
NOW=$(date +%s)
WIN=$(( NOW - FROM )); (( WIN < 60 )) && WIN=60     # PromQL range covering this window only
TFROM=$(( NOW - 180 > FROM ? NOW - 180 : FROM ))     # Tempo's window: the last 3 minutes of it
echo "Judging telemetry since $(date -d @$FROM +%H:%M:%S) ($(( NOW - FROM )) s ago, when the current shift-report pod became ready)."
(( NOW - FROM < 150 )) && echo "Under 150 s of data: the vendor's auth outages come every 120 s. Give it a little longer if a check fails."

raw() { kubectl get --raw "$1" 2>/dev/null; }
enc() { jq -rn --arg v "$1" '$v|@uri'; }
tempo()   { raw "$P/tempo:3200/proxy/api/search?limit=${2:-1}&spss=1&start=$TFROM&end=$NOW&q=$(enc "$1")"; }
loki()    { raw "$P/loki:3100/proxy/loki/api/v1/query_range?limit=${2:-50}&start=${FROM}000000000&query=$(enc "$1")"; }
promval() { raw "$P/prometheus:9090/proxy/api/v1/query?query=$(enc "$1")" | jq -r '.data.result[0].value[1] // "0"' 2>/dev/null; }
count_traces() { tempo "$1" "${2:-1}" | jq '.traces | length' 2>/dev/null || echo 0; }
count_logs() { loki "$1" | jq '[.data.result[].values[]] | length' 2>/dev/null || echo 0; }
gt0() { awk -v v="$1" 'BEGIN { exit !(v > 0) }'; }
inc() { echo "sum(increase($1[${WIN}s]))"; }
# near A B: both above 0 and within 25% (or 2) of each other
near() { awk -v a="$1" -v b="$2" 'BEGIN { d = a - b; if (d < 0) d = -d; m = (b * 0.25 > 2 ? b * 0.25 : 2); exit !(a > 0 && b > 0 && d <= m) }'; }

TS="resource.k8s.namespace.name = \"$NS\" && resource.service.name = \"shift-report\""
PS="job=\"shift-report\", k8s_namespace_name=\"$NS\""
LS="service_name=\"shift-report\", k8s_namespace_name=\"$NS\""
KEY=$(kubectl -n $NS get secret tariff-api-key -o jsonpath='{.data.key}' | base64 -d)
QUOTES=$(count_traces "{ $TS && name = \"tariff.quote\" }")

echo "The API key"
NURL=$(count_traces "{ $TS && span.server.address = \"tariff-api\" && span.url.full =~ \".*api_key.*\" }" 5)
NCALL=$(count_traces "{ $TS && kind = client && span.server.address = \"tariff-api\" }" 5)
check "no span records the API key in its URL (of 5 traces looked at: $NCALL with calls, $NURL with the key)" \
  test "${NCALL:-0}" -gt 0 -a "${NURL:-1}" -eq 0
NSTDOUT=$(kubectl -n $NS logs deploy/shift-report -c app --since-time="$(date -u -d @$FROM +%Y-%m-%dT%H:%M:%SZ)" 2>/dev/null | grep -cF "$KEY")
# Not `|= key`: that searches only the line (msg); fields like url are structured metadata.
# The whole records, metadata included, grepped instead.
NLOKI=$(loki "{$LS}" 3000 | jq -c '.data.result[]' 2>/dev/null | grep -cF "$KEY")
check "no log line carries the API key (stdout: $NSTDOUT, Loki: $NLOKI)" \
  test -n "$KEY" -a "${NSTDOUT:-1}" -eq 0 -a "${NLOKI:-1}" -eq 0

echo "The client"
check "every quote is a 'tariff.quote' span around its HTTP attempts" test "${QUOTES:-0}" -gt 0
check "no attempt waits for the vendor longer than 1.5 s" test "${QUOTES:-0}" -gt 0 -a \
  "$(count_traces "{ $TS && kind = client && span.server.address = \"tariff-api\" && duration > 1500ms }")" -eq 0
check "no quote takes longer than 2.5 s, retries included" test "${QUOTES:-0}" -gt 0 -a \
  "$(count_traces "{ $TS && name = \"tariff.quote\" && duration > 2500ms }")" -eq 0
check "timeouts and 5xx are retried (tariff.attempts > 1 on some quote)" \
  test "$(count_traces "{ $TS && name = \"tariff.quote\" && span.tariff.attempts > 1 }")" -gt 0
# The vendor's own record: a 4xx followed by the same request within 5 s.
LAST4XX=$(raw "/api/v1/namespaces/$NS/services/tariff-api:8080/proxy/stats" | jq -r '.last_retried_4xx // 0')
check "4xx answers are never retried (the vendor's own log of repeated rejected requests)" \
  test "${QUOTES:-0}" -gt 0 -a "${LAST4XX:-$NOW}" -lt "$FROM"
N000=$(kubectl -n $NS logs deploy/loadgen --since-time="$(date -u -d @$FROM +%Y-%m-%dT%H:%M:%SZ)" 2>/dev/null | awk '{ n++ } $4 == "000" { f++ } END { printf "%d/%d", f, n }')
check "no user request times out waiting for a report (loadgen 000s: $N000)" \
  bash -c '[[ $1 =~ ^0/[1-9] ]]' _ "$N000"

echo "Metrics"
OUTCOMES=$(raw "$P/prometheus:9090/proxy/api/v1/query?query=$(enc "sum by (outcome) (increase(tariff_calls_total{$PS}[${WIN}s])) > 0")" |
  jq -r '[.data.result[].metric.outcome] | sort | join(",")' 2>/dev/null)
check "tariff_calls_total counts final outcomes: ok, auth_error, rate_limited, client_error (got '$OUTCOMES')" \
  bash -c 'for o in ok auth_error rate_limited client_error; do [[ ",$1," == *",$o,"* ]] || exit 1; done' _ "$OUTCOMES"
check "tariff_retries_total counts the retries" gt0 "$(promval "$(inc "tariff_retries_total{$PS}")")"
# The outcome label must mean what the vendor answered: compare with the HTTP client metric.
for pair in auth_error:401 rate_limited:429 client_error:422; do
  o=${pair%:*}; s=${pair#*:}
  A=$(promval "$(inc "tariff_calls_total{$PS, outcome=\"$o\"}")")
  B=$(promval "$(inc "http_client_request_duration_seconds_count{$PS, server_address=\"tariff-api\", http_response_status_code=\"$s\"}")")
  check "outcome=\"$o\" agrees with the HTTP $s answers ($(printf '%.0f vs %.0f' "$A" "$B"))" near "$A" "$B"
done
QMIN=$(promval "min(min_over_time({__name__=~\"tariff_quota_remaining.*\", $PS}[${WIN}s]))")
QMAX=$(promval "max(max_over_time({__name__=~\"tariff_quota_remaining.*\", $PS}[${WIN}s]))")
check "tariff_quota_remaining follows the vendor's X-RateLimit-Remaining (seen ${QMIN%.*}..${QMAX%.*} of 9)" \
  awk -v lo="$QMIN" -v hi="$QMAX" -v n="$(promval "count({__name__=~\"tariff_quota_remaining.*\", $PS})")" \
  'BEGIN { exit !(n > 0 && lo >= 0 && hi <= 9 && lo < hi) }'
# Per pod: a rollover puts two pods' series in the window, a bounded label set doesn't grow
# within one. A date label took one pod past 27 in runbook 01's test.
MAXV=$(promval "max(count by (__name__, k8s_pod_name) ($(echo "last_over_time({$PS, __name__!~\".*_bucket|target_info\"}[${WIN}s])")))")
check "no metric has more than 15 series per pod, the tariff ones included (most: ${MAXV%.*})" \
  awk -v v="$MAXV" -v t="$(promval "count(tariff_calls_total{$PS})")" 'BEGIN { exit !(t > 0 && v > 0 && v <= 15) }'

echo "Logs"
check "a failed quote logs its outcome and attempts, with trace_id, in Loki" \
  test "$(count_logs "{$LS} | outcome=\"auth_error\" | attempts != \"\" | trace_id != \"\"")" -gt 0
summary
