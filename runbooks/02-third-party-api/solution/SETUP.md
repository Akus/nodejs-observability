# The setup: monitoring a third-party API from the calling side

Runbook 02's solution: how shift-report calls the tariff API, what it records about each
call, and the alerts that go with it. Built on runbook 01's solution (see its `SETUP.md` for
the SDK, the collector and the backends) and measured on the two-node Raspberry Pi 4 cluster
on 2026-12-08.

## The pieces

```
 nodejs-02
  loadgen ──► shift-report ──► line-counts
                   │
                   │  tariff.js: the only caller of the vendor
                   │   tariff.quote span
                   │    ├─ POST attempt 1 (undici span, 1 s timeout)
                   │    └─ POST attempt 2 (only after a timeout or 5xx)
                   ▼
              tariff-api   (vendor/: a stand-in for the SaaS, uninstrumented)
```

| Piece | File | What changed from `app/` |
| --- | --- | --- |
| tariff client | `services/shift-report/tariff.js` | New: timeouts, retries, classification, the vendor's telemetry |
| shift-report | `services/shift-report/server.js` | Calls `tariff.quote()`; its own fetch and the log line with the URL are gone |
| source ConfigMap | `kustomization.yaml` | `tariff.js` added |

Nothing changes in the collector, the deploy manifests or the backends: the telemetry is new
signals on the existing pipes.

## The client: `tariff.js`

One module owns every call to the vendor, so every caller gets the same timeouts, retries and
telemetry, and there is one place to change them. A route handler with a bare `fetch()` to a
vendor is how the starting code got every one of its problems.

| Decision | Value | Why |
| --- | --- | --- |
| Key | `Authorization: Bearer` header | The undici instrumentation records `url.full` on every client span; a key in the query string goes to Tempo on every call. Headers aren't recorded unless you ask. |
| Timeout per attempt | 1 s, `AbortSignal.timeout` | The vendor's p99 for a good answer is under 0.3 s (measured below); 1 s cuts off only the slow tail (2.5-4 s), which is a lost cause anyway. |
| Attempts | 2 | 2 × 1 s + 100-300 ms backoff stays inside the 2.5 s budget, so with line-counts' ≤ 300 ms a report stays under the user's 3 s. |
| Retried | `timeout`, `server_error`, `unreachable` | Transient by nature. A second try after a 503 succeeded in every case measured. |
| Not retried | `auth_error`, `rate_limited`, `client_error` | A 401 doesn't heal in 200 ms, a 422 never does, and a 429 retry inside the same 10 s window spends quota that isn't there. Retrying them only multiplies the load on a vendor that already said no. |
| Jitter | 100-300 ms random | Retries from many requests don't arrive in step. |
| Non-OK body | `res.body.cancel()` | An unread body keeps undici's connection busy. |

### Outcomes: whose problem is it

The HTTP status alone doesn't say whose problem a failure is, and the generic HTTP client
metric records a timeout as `error_type="23"` with no status code (DOMException
`TIMEOUT_ERR`). So the client classifies every quote into an outcome:

| Outcome | From | Whose problem | What to do |
| --- | --- | --- | --- |
| `ok` | 2xx | | |
| `timeout` | attempt over 1 s | the vendor | count against their SLA |
| `server_error` | 5xx | the vendor | count against their SLA, open a ticket when it persists |
| `unreachable` | DNS, connection refused | network or vendor | check our egress first |
| `rate_limited` | 429 | ours: the plan is too small | a bigger plan, or spread the calls |
| `auth_error` | 401, 403 | ours: key expired or revoked | page: every call fails until a person acts |
| `client_error` | other 4xx | ours: we send bad requests | a bug ticket; here, no date validation |

### Telemetry

| Signal | Name | Labels / attributes | Notes |
| --- | --- | --- | --- |
| span | `tariff.quote` | `tariff.outcome`, `tariff.attempts`, `tariff.status` | Parent of the attempts: a 1.5 s quote shows as a 1 s timeout plus a fast retry |
| counter | `tariff.calls` → `tariff_calls_total` | `outcome` | One per quote, its final outcome. The SLI. |
| counter | `tariff.retries` → `tariff_retries_total` | `outcome` (what was retried) | Rising retries with a flat error rate = the vendor degrades and retries hide it |
| gauge | `tariff.quota.remaining` → `tariff_quota_remaining` | none | Observable gauge, last `X-RateLimit-Remaining` seen |
| log | `tariff quote failed` (warn) | `outcome`, `attempts`, `status`, `trace_id` | Failures only: the counter covers the successes |

Every label is a short fixed list. The date, the kWh, the URL and the vendor's error text
stay out of metrics: they'd make a series per value in the lab's shared Prometheus. The
tariff metrics add at most 7 + 3 + 1 series per pod.

## Alerts

The platform's Prometheus loads its rules from 2608-k8s-home-lab, so these are written here
and not installed. They use the outcome label to blame the right side.

```yaml
groups:
  - name: tariff-api
    rules:
      # SLI: the vendor's availability, not counting what we caused (4xx, our quota).
      - record: tariff:availability:ratio_rate5m
        expr: |
          sum(rate(tariff_calls_total{outcome="ok"}[5m]))
          /
          sum(rate(tariff_calls_total{outcome=~"ok|timeout|server_error|unreachable"}[5m]))
      # Their SLA is 99.9%: page when the error budget burns 14× too fast (1 h and 5 m windows).
      - alert: TariffAPIErrorBudgetBurn
        expr: |
          (1 - tariff:availability:ratio_rate5m) > 14 * 0.001
          and
          (1 - sum(rate(tariff_calls_total{outcome="ok"}[1h]))
             / sum(rate(tariff_calls_total{outcome=~"ok|timeout|server_error|unreachable"}[1h]))) > 14 * 0.001
        labels: { severity: ticket, owner: vendor }
      # Ours, and total: every quote fails until someone replaces the key.
      - alert: TariffAPIKeyRejected
        expr: sum(rate(tariff_calls_total{outcome="auth_error"}[5m])) > 0
        for: 2m
        labels: { severity: page, owner: us }
      # The plan is too small for the traffic: finance loses reports quietly.
      - alert: TariffAPIRateLimited
        expr: |
          sum(rate(tariff_calls_total{outcome="rate_limited"}[15m]))
          / sum(rate(tariff_calls_total[15m])) > 0.05
        for: 15m
        labels: { severity: ticket, owner: us }
```

`for: 2m` on the key alert is deliberate: the vendor's auth service fails for 15 s every 2
minutes in this scenario, a flap the alert shouldn't page on, while a really expired key fails
every call for as long as it takes, and does.

## Measured

2026-12-08, the solution under the load generator (about 1.2 report requests a second; 1 in
10 for `line-9`, 1 in 10 for `2026-11-31`), over 414 s:

| Final outcome | Quotes | Share |
| --- | --- | --- |
| `ok` | 279 | 65% |
| `rate_limited` | 62 | 14% |
| `auth_error` | 55 | 13% |
| `client_error` | 35 | 8% |
| `timeout`, `server_error` | 0 | 0% |

- **Retries:** 18 extra attempts (14 after a timeout, 4 after a 503), and **all 18 succeeded**:
  no quote ended as `timeout` or `server_error`. The vendor's own failures cost nothing after
  the retry; every lost quote was a rejection a retry couldn't fix.
- **The outcome label matches the vendor's answers exactly:** 401 = `auth_error`, 429 =
  `rate_limited`, 422 = `client_error`, count for count. The vendor's `/stats` never saw a 4xx
  request repeated.
- **Latency:** vendor attempts answered 200 had p50 105 ms, p95 235 ms, p99 247 ms (from the
  undici histogram; its buckets around there are 0.1, 0.25 and 0.5 s, so p95 and p99 are
  interpolated). `/report/:line` p95 was 491 ms. No attempt over 1.5 s, no quote over 2.5 s,
  no user request over 3 s (0 of 636 in the verify window).
- **Before the fix** (fresh `setup.sh`, 200 s): 166 vendor calls, the key in every client
  span's `url.full` and in 57 log lines (stdout and Loki), 7 of 203 user requests timed out
  (000) on the vendor's slow tail, and nothing anywhere said why a report had no energy cost.
- **Cardinality:** the tariff metrics added 7 series per pod (4 outcomes seen, 2 retried
  outcomes, the gauge). The busiest metric stayed `http_client_request_duration_seconds`
  with 10 series per pod: two upstreams, five status codes, and the timeouts.
- **Footprint:** shift-report 30m CPU / 41 Mi, as in runbook 01; the vendor 4m / 13 Mi.
- **Tempo:** the lab's Tempo (512Mi limit) was OOM-killed three times during the testing:
  once by a structural TraceQL query (`> ... | count()`), once by verify's searches over 10
  minutes of fresh traces, and its memory peaked near 500 MiB before this work started.
  verify now asks only simple queries over the last 3 minutes; the limit itself is the
  platform's to raise.

What the numbers say about the scenario:

- **Whose fault:** after retries, none of the lost quotes was the vendor's by status code.
  The largest single loss is the plan (14%): a bigger plan or spreading the calls recovers
  most. But look at *when* the `auth_error`s happen: 15 s every 2 minutes, with a key that
  works the rest of the time. That's the vendor's auth service flapping, not an expired key:
  the status code says "ours", the pattern says "theirs". The outcome label tells you where to
  look; it doesn't replace looking.
- **A 300 ms timeout:** good answers come back by 250 ms, so it would cut off almost none
  today, but it leaves no margin for a slower vendor day, and every cut-off answer becomes a
  retry that spends quota. 1 s costs nothing as long as the retry fits the budget.

## Other ways to build it

| Option | Gives | Costs |
| --- | --- | --- |
| A synthetic probe (Prometheus blackbox exporter on a cheap vendor endpoint) | Knows the vendor is down at 3 a.m. with no traffic, and before the first user does | A platform piece (2608-k8s-home-lab); uses quota; probes a health endpoint, not your calls |
| The vendor's status page as a metric | Their claim next to your measurement: the evidence for an SLA credit | One more poller; status pages lag real outages |
| A circuit breaker (`opossum`) | Stops calling a vendor that's down: fast failures, no wasted quota | Another state to monitor: expose "open" as an outcome (`circuit_open`) |
| An egress proxy or the collector's `httpcheck` receiver | Vendor metrics without touching the app | Can't see the app's retries, timeouts or which quote failed |
| Caching or batching quotes | Fewer calls, fewer 429s | Ruled out here by the task (billed and audited per call), and it hides the vendor's real failure rate |
