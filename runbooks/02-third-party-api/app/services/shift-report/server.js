// shift-report: the end-of-shift summary for a line (parts, scrap rate, best shift).
// Asks line-counts for the raw numbers, then does a little arithmetic. Since v2 it also asks
// the third-party tariff API what the shift's electricity cost, for finance.
const express = require('express');
const log = require('pino')();
const { trace, metrics } = require('@opentelemetry/api');

const PORT = process.env.PORT || 8080;
const COUNTS_URL = process.env.COUNTS_URL || 'http://line-counts:8080';
const TARIFF_URL = process.env.TARIFF_URL || 'http://tariff-api:8080';
const TARIFF_API_KEY = process.env.TARIFF_API_KEY;
const KWH_PER_PART = 0.8;
const app = express();

const tracer = trace.getTracer('shift-report');
// One counter, one bounded label. Never the line's date or a request id: every new value
// is a new series in Prometheus.
const reports = metrics.getMeter('shift-report').createCounter('shift.reports', {
  description: 'Shift reports answered, by result',
});

app.get('/healthz', (req, res) => res.send('ok'));

app.get('/report/:line', async (req, res) => {
  const { line } = req.params;
  const date = req.query.date || new Date().toISOString().slice(0, 10);
  let upstream;
  try {
    upstream = await fetch(`${COUNTS_URL}/counts/${encodeURIComponent(line)}?date=${date}`,
      { signal: AbortSignal.timeout(2000) });
  } catch (err) {
    log.error({ line, date, err: err.message }, 'line-counts unreachable');
    reports.add(1, { result: 'upstream_error' });
    return res.status(502).json({ error: 'line-counts unreachable' });
  }
  if (upstream.status === 404) {
    reports.add(1, { result: 'not_found' });
    return res.status(404).json({ error: 'unknown line' });
  }
  if (!upstream.ok) {
    log.warn({ line, date, upstream_status: upstream.status }, 'line-counts failed');
    reports.add(1, { result: 'upstream_error' });
    return res.status(502).json({ error: 'line-counts failed' });
  }
  const { shifts } = await upstream.json();
  const report = tracer.startActiveSpan('build-report', (span) => {
    span.setAttribute('report.line', line);
    try {
      return buildReport(line, date, shifts);
    } finally {
      span.end();
    }
  });
  // Finance wants the energy cost on every report. If the tariff API fails, the report
  // still goes out, without it.
  try {
    report.energyCost = await energyCost(date, report.parts * KWH_PER_PART);
  } catch (err) {
    log.warn({ line, date, err: err.message, url: err.url }, 'energy cost unavailable');
    report.energyCost = null;
  }
  reports.add(1, { result: 'ok' });
  log.info({ line, date, parts: report.parts }, 'report built');
  res.json(report);
});

async function energyCost(date, kwh) {
  const url = `${TARIFF_URL}/v1/quote?api_key=${TARIFF_API_KEY}`;
  const res = await fetch(url, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ zone: 'HU', date, kwh }),
  });
  if (!res.ok) throw Object.assign(new Error(`tariff API answered ${res.status}`), { url });
  return (await res.json()).cost;
}

function buildReport(line, date, shifts) {
  const parts = shifts.reduce((n, s) => n + s.parts, 0);
  const scrap = shifts.reduce((n, s) => n + s.scrap, 0);
  const best = shifts.reduce((a, b) => (b.parts - b.scrap > a.parts - a.scrap ? b : a));
  return { line, date, parts, scrap, scrapRate: +(scrap / parts).toFixed(4), bestShift: best.shift };
}

const server = app.listen(PORT, () => log.info({ port: PORT }, 'shift-report listening'));
process.on('SIGTERM', () => server.close());   // tracing.js flushes and exits
