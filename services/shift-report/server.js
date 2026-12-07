// shift-report: the end-of-shift summary for a line (parts, scrap rate, best shift).
// Asks line-counts for the raw numbers, then does a little arithmetic.
const express = require('express');

const PORT = process.env.PORT || 8080;
const COUNTS_URL = process.env.COUNTS_URL || 'http://line-counts:8080';
const app = express();

app.get('/healthz', (req, res) => res.send('ok'));

app.get('/report/:line', async (req, res) => {
  const { line } = req.params;
  const date = req.query.date || new Date().toISOString().slice(0, 10);
  let upstream;
  try {
    upstream = await fetch(`${COUNTS_URL}/counts/${encodeURIComponent(line)}?date=${date}`,
      { signal: AbortSignal.timeout(2000) });
  } catch (err) {
    console.log(`line-counts unreachable: ${err.message}`);
    return res.status(502).json({ error: 'line-counts unreachable' });
  }
  if (upstream.status === 404) return res.status(404).json({ error: 'unknown line' });
  if (!upstream.ok) {
    console.log(`line-counts answered ${upstream.status} for ${line}`);
    return res.status(502).json({ error: 'line-counts failed' });
  }
  const { shifts } = await upstream.json();
  const report = buildReport(line, date, shifts);
  console.log(`report for ${line} ${date}: ${report.parts} parts`);
  res.json(report);
});

function buildReport(line, date, shifts) {
  const parts = shifts.reduce((n, s) => n + s.parts, 0);
  const scrap = shifts.reduce((n, s) => n + s.scrap, 0);
  const best = shifts.reduce((a, b) => (b.parts - b.scrap > a.parts - a.scrap ? b : a));
  return { line, date, parts, scrap, scrapRate: +(scrap / parts).toFixed(4), bestShift: best.shift };
}

const server = app.listen(PORT, () => console.log(`shift-report listening on ${PORT}`));
process.on('SIGTERM', () => server.close(() => process.exit(0)));
