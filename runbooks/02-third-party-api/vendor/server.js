// tariff-api: stands in for a third-party electricity tariff SaaS ("api.tariff.example").
// Part of the scenario, not of your service: don't change it, and don't rely on its logs.
// Uninstrumented on purpose: a vendor's insides are a black box.
//
//   POST /v1/quote   {"zone":"HU","date":"YYYY-MM-DD","kwh":123.4}  → {"cost":..,"currency":"EUR"}
//   API key: header "Authorization: Bearer <key>" (or the legacy "?api_key=<key>")
//
// How it misbehaves, in the order it decides:
//   401  every 120 s, for 15 s, the vendor's auth service rejects every key ("key expired")
//   429  more than 9 calls in a 10 s window (the plan we pay for); Retry-After says when
//        the window resets. X-RateLimit-Limit / -Remaining / -Reset on every quota response.
//   422  a date that isn't a real calendar date, or kwh not a positive number
//   slow about 4 in 100 calls take 2.5-4 s, then answer 200
//   503  about 3 in 100 calls
//   200  otherwise, after 40-160 ms
//
// GET /stats is the vendor's own view of what it answered (the scripts use it as ground
// truth): responses by status, and how many 4xx answers were followed by the same request
// within 5 s (last_retried_4xx: when, in unix seconds).
const http = require('http');

const KEY = process.env.API_KEY;
const PORT = process.env.PORT || 8080;
const LIMIT = 9, WINDOW_S = 10;
const AUTH_OUTAGE_EVERY_S = 120, AUTH_OUTAGE_S = 15;

const stats = { since: new Date().toISOString(), responses: {}, retried_4xx: 0, last_retried_4xx: 0 };
let windowIdx = -1, used = 0;
const recent4xx = new Map();   // request body → time of the 4xx answer

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const realDate = (d) => /^\d{4}-\d{2}-\d{2}$/.test(d) && new Date(`${d}T00:00:00Z`).toISOString().startsWith(d);

function send(res, status, body, headers = {}) {
  stats.responses[status] = (stats.responses[status] || 0) + 1;
  res.writeHead(status, { 'content-type': 'application/json', ...headers });
  res.end(JSON.stringify(body));
}

async function quote(req, res, raw) {
  const url = new URL(req.url, 'http://x');
  const auth = req.headers.authorization || '';
  const key = auth.startsWith('Bearer ') ? auth.slice(7) : url.searchParams.get('api_key');
  const now = Date.now() / 1000;

  const now4xx = Date.now();
  for (const [k, t] of recent4xx) if (now4xx - t > 5000) recent4xx.delete(k);
  if (recent4xx.has(raw)) { stats.retried_4xx++; stats.last_retried_4xx = Math.floor(now); }
  const reject = (status, body, headers) => { recent4xx.set(raw, Date.now()); send(res, status, body, headers); };

  if (!KEY || key !== KEY) return reject(401, { error: 'invalid api key' });
  if (now % AUTH_OUTAGE_EVERY_S < AUTH_OUTAGE_S) return reject(401, { error: 'api key expired' });

  const idx = Math.floor(now / WINDOW_S);
  if (idx !== windowIdx) { windowIdx = idx; used = 0; }
  const reset = Math.ceil((idx + 1) * WINDOW_S - now);
  const quota = (remaining) => ({
    'x-ratelimit-limit': String(LIMIT), 'x-ratelimit-remaining': String(remaining), 'x-ratelimit-reset': String(reset),
  });
  if (used >= LIMIT) return reject(429, { error: 'rate limit exceeded' }, { ...quota(0), 'retry-after': String(reset) });
  used++;
  const headers = quota(LIMIT - used);

  let body;
  try { body = JSON.parse(raw); } catch { body = {}; }
  if (!realDate(body.date) || !(typeof body.kwh === 'number' && body.kwh > 0)) {
    return reject(422, { error: 'date must be a real YYYY-MM-DD date, kwh a positive number' }, headers);
  }

  const r = Math.random();
  if (r < 0.04) await sleep(2500 + Math.random() * 1500);
  else await sleep(40 + Math.random() * 120);
  if (r >= 0.04 && r < 0.07) return send(res, 503, { error: 'upstream market data unavailable' }, headers);
  const price = 0.18 + (Number(body.date.slice(8)) % 7) * 0.01;   // EUR/kWh
  send(res, 200, { zone: body.zone || 'HU', date: body.date, kwh: body.kwh, price, cost: +(body.kwh * price).toFixed(2), currency: 'EUR' }, headers);
}

http.createServer((req, res) => {
  let raw = '';
  req.on('data', (c) => { raw += c; });
  req.on('end', () => {
    const path = req.url.split('?')[0];
    if (path === '/healthz') return res.end('ok');
    if (path === '/stats') return res.end(JSON.stringify(stats));
    if (req.method === 'POST' && path === '/v1/quote') return quote(req, res, raw).catch(() => send(res, 500, { error: 'internal' }));
    send(res, 404, { error: 'not found' });
  });
}).listen(PORT, () => console.log(`tariff-api listening on ${PORT}`));
