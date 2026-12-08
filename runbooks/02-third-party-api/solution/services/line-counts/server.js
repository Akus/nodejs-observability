// line-counts: parts made per line and shift. Stands in for a slow, flaky upstream
// (a historian or MES database): 20-300 ms per call, and about 1 call in 20 fails.
const express = require('express');
const log = require('pino')();

const LINES = new Set(['line-1', 'line-2', 'line-3']);
const PORT = process.env.PORT || 8080;
const app = express();

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

app.get('/healthz', (req, res) => res.send('ok'));

app.get('/counts/:line', async (req, res) => {
  const { line } = req.params;
  const date = req.query.date || new Date().toISOString().slice(0, 10);
  await sleep(20 + Math.random() * 280);
  if (!LINES.has(line)) {
    log.info({ line }, 'unknown line');
    return res.status(404).json({ error: 'unknown line' });
  }
  if (Math.random() < 0.05) {
    log.warn({ line, date }, 'historian timeout');
    return res.status(503).json({ error: 'historian timeout' });
  }
  const parts = 800 + Math.floor(Math.random() * 400);
  const scrap = Math.floor(parts * Math.random() * 0.04);
  res.json({ line, date, shifts: [
    { shift: 'A', parts: Math.round(parts * 0.36), scrap: Math.round(scrap * 0.3) },
    { shift: 'B', parts: Math.round(parts * 0.34), scrap: Math.round(scrap * 0.3) },
    { shift: 'C', parts: Math.round(parts * 0.30), scrap: Math.round(scrap * 0.4) },
  ] });
});

const server = app.listen(PORT, () => log.info({ port: PORT }, 'line-counts listening'));
process.on('SIGTERM', () => server.close());   // tracing.js flushes and exits
