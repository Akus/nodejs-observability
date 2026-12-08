# 02: Monitor a third-party API your service depends on

> **Practice namespace `nodejs-02`.** You only create things there. It starts where runbook 01
> ended: both services instrumented, a collector, telemetry flowing to the platform's Tempo,
> Loki and Prometheus in `monitoring`. You don't need to have done 01, but you need what it
> teaches. `verify.sh` only counts what arrived after your last rollout of shift-report.

## Situation

shift-report v2 shipped last week. Finance wanted the electricity cost of every shift on the
report, so shift-report now asks a **third-party tariff API** (a SaaS; here `tariff-api`, which
stands in for `api.tariff.example`) for a quote: `POST /v1/quote {zone, date, kwh}` → cost in
EUR. If the quote fails, the report still goes out, with `energyCost: null`.

Every dashboard is green: shift-report answers 200, its latency looks fine on average, and the
error rate hasn't moved. Then finance writes: *about a third of last week's reports have no
energy cost, and the plant manager says some reports "just hang"*. Meanwhile the security team
found the tariff API key in Tempo.

What you know about the vendor, from its documentation and the contract:

- Authentication: `Authorization: Bearer <key>`. The legacy `?api_key=<key>` still works.
- The plan you pay for: **9 calls per 10 seconds**. Over that: `429` with `Retry-After`. Every
  answer carries `X-RateLimit-Limit`, `X-RateLimit-Remaining`, `X-RateLimit-Reset`.
- `422` for an invalid request, `5xx` when they have trouble. Their status page claims 99.9%.
- Their logs, metrics and traces are theirs: you only see your side of the call.

```
 nodejs-02 (yours)                                            outside your control
 ───────────────────────────────────────────────────          ───────────────────────────
  loadgen ──► shift-report ──fetch()──► line-counts
                   │
                   └──────────── fetch() ──────────────────►  tariff-api  (the vendor)
                   │                                          slow sometimes, rate limited,
                   └── OTLP ──► otel-collector ──► monitoring  rejects keys now and then
```

`setup.sh` deploys runbook 01's solution into `nodejs-02` with shift-report v2, the vendor
with its API key (a Secret both sides read), and the load generator from runbook 01, which now
also asks for `2026-11-31` now and then.

## Task

Work in `runbooks/02-third-party-api/app/`: the services, manifests and collector as handed
over. Deploy with `kubectl apply -k runbooks/02-third-party-api/app` from the repo root. Don't
change the vendor (`vendor/`), the load generator or anything in `monitoring`.

1. **The key leaks nowhere.** Not in any span, not in any log line, not on stdout.
2. **One client for the vendor.** All calls go through one module that owns:
   - a **timeout per attempt of at most 1.5 s**, and at most **2.5 s per quote** with retries;
   - **retries** only for what a retry can fix (timeouts, 5xx), **never for a 4xx**;
   - a span **`tariff.quote`** around each quote, its HTTP attempts as children, with
     attributes `tariff.outcome` and `tariff.attempts`.
3. **Metrics that say whose problem it is.**
   - `tariff.calls` with a label `outcome`: `ok`, `timeout`, `server_error`, `rate_limited`,
     `auth_error`, `client_error`, one count per quote (its final outcome). It must agree with
     the HTTP status codes the vendor actually answered.
   - `tariff.retries`, counting extra attempts.
   - `tariff.quota.remaining`: a gauge of the vendor's `X-RateLimit-Remaining`.
   - Still no metric with an unbounded label: no date, kWh, URL or error message.
4. **Logs.** One warn line per failed quote with `outcome` and `attempts`, carrying
   `trace_id`, in Loki.
5. **Users don't wait on the vendor.** No report request runs into the load generator's 3 s
   timeout.

Don't fix the vendor's problems by calling it less (caching, batching): finance needs a quote
per report, and they're billed and audited per call.

```bash
cd runbooks/02-third-party-api
./setup.sh                                    # about two minutes on the Pis
kubectl -n nodejs-02 logs deploy/loadgen -f   # 000 = the user gave up after 3 s
# ...edit app/, then from the repo root:
kubectl apply -k runbooks/02-third-party-api/app
./verify.sh                                   # 16 checks; give it 3 minutes after the rollout
./cleanup.sh
```

When verify passes, answer these in Grafana (`http://dash.home.lan`, Explore):

- Of the quotes that failed, what share is the **vendor's fault** (timeouts, 5xx) and what share
  is **yours** (rate limit, auth, invalid input)? Which single fix would recover the most
  reports?
- The vendor's p95 latency per attempt, and how close it is to your timeout. What would a
  timeout of 300 ms cost you?
- Write the alert rules you would page on: an availability SLI that doesn't blame the vendor
  for your 4xx, the auth errors, and the quota. Would they have fired during the last hour?

<details><summary>Hints</summary>

- **The key in Tempo:** the undici instrumentation records the full URL of every call as
  `url.full`. Your own log line may record it too. Where else can a key go?
- **Loki's `|=` searches only the log line (the `msg`).** Fields like `url` are structured
  metadata: `{service_name="shift-report"} |= "tk_live"` finds nothing while the key is
  there. Query a field with `| url=~".*api_key.*"`.
- **Timeouts:** `fetch(url, { signal: AbortSignal.timeout(ms) })`. It rejects with an error
  named `TimeoutError`. Without a signal, `fetch` waits as long as the vendor takes.
- **The spans:** wrap the attempts in `tracer.startActiveSpan('tariff.quote', async (span) => …)`.
  Every `fetch` inside it is a child, because the undici instrumentation picks up the active
  context. Set the attributes before `span.end()`, in a `finally`.
- **Which 4xx would a retry fix?** A 401 doesn't become valid in 200 ms, a 422 never, and a
  429 inside the same 10 s window only spends quota you don't have.
- **The quota gauge:** an observable gauge whose callback reports the last
  `X-RateLimit-Remaining` you saw: `meter.createObservableGauge(...).addCallback(...)`.
- **A non-OK response:** read or cancel its body (`await res.body?.cancel()`), or undici keeps
  the connection busy.
- **Check your outcomes against the vendor's answers:** `http_client_request_duration_seconds_count`
  from the undici instrumentation already counts calls by `http_response_status_code`.
  `outcome="auth_error"` should match the 401s. A timeout shows up there as `error_type="23"`
  with no status code (DOMException `TIMEOUT_ERR`): one reason to keep your own outcome label.
- Metric and attribute names in the backends: `tariff.calls` → `tariff_calls_total`,
  `tariff.quota.remaining` → `tariff_quota_remaining`; span attributes keep their dots
  (`{ span.tariff.attempts > 1 }` in TraceQL); log fields become Loki structured metadata
  (`| outcome="auth_error"`).
- The backends are shared with runbook 01, which runs the same service names. Filter on
  `k8s_namespace_name="nodejs-02"` (Prometheus, Loki) or `resource.k8s.namespace.name`
  (Tempo).

</details>

<details><summary>Solution</summary>

The complete fixed tree is in [`solution/`](solution/): `app/` after the fix.
[`solution/SETUP.md`](solution/SETUP.md) explains it, with the alert rules. Apply it as is to
compare with your own:

```bash
kubectl apply -k runbooks/02-third-party-api/solution
./verify.sh      # 3 minutes after the rollout
```

In short:

1. A new module, `services/shift-report/tariff.js`, the only code that calls the vendor: key in
   an `Authorization` header, 1 s timeout per attempt, at most 2 attempts, retrying only
   `timeout`, `server_error` and `unreachable`, with 100-300 ms of jitter in between.
2. In it, the telemetry: the `tariff.quote` span (`tariff.outcome`, `tariff.attempts`,
   `tariff.status`), the counters `tariff.calls{outcome}` and `tariff.retries{outcome}`, the
   observable gauge `tariff.quota.remaining`, one warn log line per failed quote.
3. `server.js` calls `tariff.quote()` and drops its own log line, the one with the URL in it.
4. `kustomization.yaml` adds `tariff.js` to the source ConfigMap.

### Measured (2026-12-08, on the Pis)

- **verify:** all 16 fail 180 s after `setup.sh` (66 s); all 16 pass 202 s after
  `kubectl apply -k solution` (46 s of it the rollout). verify judges only telemetry since the
  newest shift-report pod became ready, so the old code's slow calls and leaked keys don't
  count against the fix, and a new `setup.sh` fails again.
- **Before:** the key in the URL of every vendor span looked at and in 57 log lines in 3
  minutes (stdout and Loki: `url` is a log field); 8 of 208 user requests gave up after 3 s;
  shift-report's own metrics showed only 200s.
- **After, over 414 s:** 65% of quotes `ok`, 14% `rate_limited`, 13% `auth_error`, 8%
  `client_error`. 18 retries (14 timeouts, 4 503s), all of which succeeded: **no quote was lost
  to the vendor's own failures**, only to rejections a retry can't fix. The outcome counts
  matched the vendor's 401/429/422 answers exactly. Vendor p95 per good attempt 235 ms,
  `/report/:line` p95 491 ms, 0 of 636 user requests over 3 s.
- **The auth errors** come 15 s every 2 minutes from a key that works otherwise: by status code
  they're "ours", by pattern they're the vendor's auth service. That is why the alert in
  SETUP.md waits `for: 2m`.
- **The lab's Tempo** (512Mi) was OOM-killed by a structural TraceQL query and by searches over
  10 minutes of fresh traces during testing; verify asks only simple queries over the last 3
  minutes.

**What you just practised:** a dependency you can't see inside is monitored at the edge you
own: one client, a span per logical call with attempts under it, and an outcome label that
separates "they failed" from "we were rejected". The HTTP status alone doesn't say whose
problem it is, and a 200 from your own service can hide all of it.

</details>
