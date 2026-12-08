// The tariff API client: the only place that talks to the vendor. Timeouts, retries and the
// vendor's telemetry live here, so every caller gets them and no route handler calls the
// vendor with a bare fetch().
//
//   const tariff = require('./tariff')({ url, key, log });
//   const cost = await tariff.quote(date, kwh);    // throws TariffError(outcome) on failure
//
// Telemetry, all with bounded values only:
//   span     tariff.quote, parent of one undici client span per attempt;
//            tariff.outcome, tariff.attempts, tariff.status
//   counter  tariff.calls{outcome}       one per quote, its final outcome
//   counter  tariff.retries{outcome}     one per extra attempt, by what it retried
//   gauge    tariff.quota.remaining      the vendor's X-RateLimit-Remaining, last seen
//   log      one warn line per failed quote: outcome, attempts, status (pino adds trace_id)
const { trace, metrics, SpanStatusCode } = require('@opentelemetry/api');

const ATTEMPT_TIMEOUT_MS = 1000;   // the vendor's p95 is ~160 ms; slower is the slow tail
const MAX_ATTEMPTS = 2;            // worst case 2 × 1 s + backoff, inside the 2.5 s budget
const RETRYABLE = new Set(['timeout', 'server_error', 'unreachable']);

class TariffError extends Error {
  constructor(outcome, status) {
    super(`tariff quote failed: ${outcome}${status ? ` (${status})` : ''}`);
    this.outcome = outcome;
    this.status = status;
  }
}

// HTTP status → outcome. Whose problem it is decides the alert: 5xx and timeouts are the
// vendor's; 401, 429 and 422 are ours (key, plan size, input validation).
function classify(status) {
  if (status === 401 || status === 403) return 'auth_error';
  if (status === 429) return 'rate_limited';
  if (status >= 500) return 'server_error';
  return 'client_error';
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

module.exports = function tariffClient({ url, key, log }) {
  const tracer = trace.getTracer('shift-report');
  const meter = metrics.getMeter('shift-report');
  const calls = meter.createCounter('tariff.calls', {
    description: 'Tariff quotes requested, by final outcome (after retries)',
  });
  const retries = meter.createCounter('tariff.retries', {
    description: 'Extra attempts at a tariff quote, by the outcome that was retried',
  });
  let quotaRemaining;
  meter.createObservableGauge('tariff.quota.remaining', {
    description: 'Calls left in the current rate-limit window, as the vendor last reported',
  }).addCallback((r) => { if (quotaRemaining !== undefined) r.observe(quotaRemaining); });

  async function attempt(body) {
    let res;
    try {
      res = await fetch(`${url}/v1/quote`, {
        method: 'POST',
        // The key in a header, never in the URL: url.full is recorded on every client span.
        headers: { authorization: `Bearer ${key}`, 'content-type': 'application/json' },
        body,
        signal: AbortSignal.timeout(ATTEMPT_TIMEOUT_MS),
      });
    } catch (err) {
      return { outcome: err.name === 'TimeoutError' ? 'timeout' : 'unreachable' };
    }
    const remaining = Number(res.headers.get('x-ratelimit-remaining'));
    if (res.headers.has('x-ratelimit-remaining') && Number.isFinite(remaining)) quotaRemaining = remaining;
    if (!res.ok) {
      await res.body?.cancel();
      return { outcome: classify(res.status), status: res.status };
    }
    try {
      return { outcome: 'ok', status: res.status, cost: (await res.json()).cost };
    } catch (err) {
      return { outcome: err.name === 'TimeoutError' ? 'timeout' : 'server_error', status: res.status };
    }
  }

  function quote(date, kwh) {
    const body = JSON.stringify({ zone: 'HU', date, kwh: Math.round(kwh * 10) / 10 });
    return tracer.startActiveSpan('tariff.quote', async (span) => {
      let result, attempts = 0;
      try {
        for (;;) {
          attempts++;
          result = await attempt(body);
          if (result.outcome === 'ok') return result.cost;
          if (!RETRYABLE.has(result.outcome) || attempts >= MAX_ATTEMPTS) {
            throw new TariffError(result.outcome, result.status);
          }
          retries.add(1, { outcome: result.outcome });
          await sleep(100 + Math.random() * 200);   // jitter: retries don't arrive in step
        }
      } catch (err) {
        span.setStatus({ code: SpanStatusCode.ERROR, message: err.message });
        log.warn({ outcome: result.outcome, attempts, status: result.status }, 'tariff quote failed');
        throw err;
      } finally {
        span.setAttributes({ 'tariff.outcome': result.outcome, 'tariff.attempts': attempts });
        if (result.status) span.setAttribute('tariff.status', result.status);
        calls.add(1, { outcome: result.outcome });
        span.end();
      }
    });
  }

  return { quote };
};
module.exports.TariffError = TariffError;
