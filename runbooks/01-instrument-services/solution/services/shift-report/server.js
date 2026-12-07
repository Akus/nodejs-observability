// shift-report: the end-of-shift summary for a line (parts, scrap rate, best shift).
// Asks line-counts for the raw numbers, then does a little arithmetic.
const express = require('express');
const log = require('pino')();
const { trace, metrics } = require('@opentelemetry/api');

const PORT = process.env.PORT || 8080;
const COUNTS_URL = process.env.COUNTS_URL || 'http://line-counts:8080';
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
  reports.add(1, { result: 'ok' });
  log.info({ line, date, parts: report.parts }, 'report built');
  res.json(report);
});

function buildReport(line, date, shifts) {
  const parts = shifts.reduce((n, s) => n + s.parts, 0);
  const scrap = shifts.reduce((n, s) => n + s.scrap, 0);
  const best = shifts.reduce((a, b) => (b.parts - b.scrap > a.parts - a.scrap ? b : a));
  return { line, date, parts, scrap, scrapRate: +(scrap / parts).toFixed(4), bestShift: best.shift };
}

const server = app.listen(PORT, () => log.info({ port: PORT }, 'shift-report listening'));
process.on('SIGTERM', () => server.close());   // tracing.js flushes and exits
