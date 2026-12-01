/*
 * router8090.js - one stable OpenAI-compatible endpoint in front of N local engines.
 *
 * What it does:
 *   1. reads upstreams.json (written by gateway-daemon.ps1) and hot-reloads it on change
 *   2. merges GET /v1/models from every reachable upstream into one catalog
 *   3. dispatches every other /v1/* call by the request's "model" field
 *   4. streams responses through untouched (SSE / chunked), no buffering on the response path
 *
 * Model resolution order:
 *   a) exact model id present in the merged catalog
 *   b) "<upstream>/<model>" - explicit routing, the model part is rewritten before forwarding
 *   c) DEFAULT_UPSTREAM (env) - used when the request carries no model at all
 *   d) otherwise 404 with the list of available ids
 *
 * Env:
 *   PORT             listen port (default 8090)
 *   GATEWAY_BIND     comma separated bind addresses (default 127.0.0.1)
 *   LAN_GATEWAY_KEY  required bearer token (empty = refuse every /v1 call)
 *   UPSTREAMS_FILE   path to upstreams.json (default ./upstreams.json)
 *   RATE_MAX         requests per window per IP (0 or empty = unlimited; loopback never limited)
 *   RATE_WINDOW_MS   window size (default 60000)
 *   DEFAULT_UPSTREAM name of fallback upstream when request has no model
 *   CATALOG_TTL_MS   how stale the model catalog may get before a refresh (default 15000)
 *
 * No dependencies. Node >= 16.
 */
'use strict';

const http = require('http');
const fs = require('fs');
const path = require('path');

const PORT = parseInt(process.env.PORT || '8090', 10);
const BIND = process.env.GATEWAY_BIND || '127.0.0.1';
const API_KEY = (process.env.LAN_GATEWAY_KEY || '').trim();
const UPSTREAMS_FILE = process.env.UPSTREAMS_FILE || path.join(__dirname, 'upstreams.json');
const RATE_MAX = parseInt(process.env.RATE_MAX || '300', 10);
const RATE_WINDOW_MS = parseInt(process.env.RATE_WINDOW_MS || '60000', 10);
const DEFAULT_UPSTREAM = (process.env.DEFAULT_UPSTREAM || '').trim();
const CATALOG_TTL_MS = parseInt(process.env.CATALOG_TTL_MS || '15000', 10);
// 空闲超时：单引擎会排队，一个长 prompt 的 prefill 可能几分钟没有任何字节；
// 客户端自己要断开时 abort 会传到上游，所以这里可以给得比较宽松。
const UPSTREAM_IDLE_MS = parseInt(process.env.UPSTREAM_IDLE_MS || '600000', 10);
const CONNECT_TIMEOUT_MS = parseInt(process.env.CONNECT_TIMEOUT_MS || '5000', 10);
const BODY_LIMIT = parseInt(process.env.BODY_LIMIT || String(64 * 1024 * 1024), 10);

const HOSTS = BIND.split(',').map((s) => s.trim()).filter(Boolean);
if (!HOSTS.some((h) => h === '0.0.0.0' || h === '127.0.0.1' || h === '::')) HOSTS.push('127.0.0.1');

// ---------------------------------------------------------------- logging
function log() {
  const parts = Array.prototype.slice.call(arguments).map((a) => (typeof a === 'string' ? a : JSON.stringify(a)));
  process.stdout.write(new Date().toISOString().replace('T', ' ').slice(0, 19) + ' ' + parts.join(' ') + '\n');
}

// ---------------------------------------------------------------- config
let upstreams = [];           // [{name, host, port, key, models:[]}]
let configMtime = -1;
let catalog = new Map();      // modelId -> upstream object
let catalogAt = 0;
let refreshing = null;

function readUpstreamsFile() {
  let raw;
  try {
    raw = fs.readFileSync(UPSTREAMS_FILE, 'utf8');
  } catch (e) {
    return null;
  }
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch (e) {
    log('[warn] upstreams.json is not valid JSON:', e.message);
    return null;
  }
  const list = Array.isArray(parsed) ? parsed : Array.isArray(parsed.upstreams) ? parsed.upstreams : [];
  const out = [];
  const seen = new Set();
  for (const u of list) {
    if (!u) continue;
    const port = parseInt(u.port, 10);
    if (!port || port <= 0 || port > 65535) continue;
    const name = String(u.name || ('upstream-' + port)).trim();
    if (seen.has(name)) continue;
    seen.add(name);
    out.push({
      name,
      host: String(u.host || '127.0.0.1'),
      port,
      key: u.key == null ? '' : String(u.key),
      models: Array.isArray(u.models) ? u.models.map(String) : [],
      alive: null,
      error: null,
      modelCount: 0,
    });
  }
  return out;
}

function maybeReloadConfig() {
  let st;
  try {
    st = fs.statSync(UPSTREAMS_FILE);
  } catch (e) {
    if (upstreams.length) log('[warn] upstreams.json disappeared:', e.code);
    return;
  }
  if (st.mtimeMs === configMtime) return;
  configMtime = st.mtimeMs;
  const next = readUpstreamsFile();
  if (!next) return;
  const before = upstreams.map((u) => u.name + ':' + u.port).join(',');
  const after = next.map((u) => u.name + ':' + u.port).join(',');
  upstreams = next;
  catalogAt = 0; // force refresh
  if (before !== after) log('[cfg] upstreams:', after || '(empty)');
  // preserve liveness info of surviving upstreams by name+port
  refreshCatalog().catch(() => {});
}

// ---------------------------------------------------------------- http helpers
function upstreamHeaders(u, json) {
  const h = { host: u.host + ':' + u.port, connection: 'keep-alive' };
  if (u.key) h['authorization'] = 'Bearer ' + u.key;
  if (json) h['content-type'] = 'application/json';
  return h;
}

function httpJson(u, method, p, bodyBuf, timeoutMs) {
  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        host: u.host,
        port: u.port,
        path: p,
        method,
        headers: upstreamHeaders(u, !!bodyBuf),
      },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          let json = null;
          try {
            json = JSON.parse(text);
          } catch (e) {
            /* not json */
          }
          resolve({ status: res.statusCode, headers: res.headers, text, json });
        });
      }
    );
    req.setTimeout(timeoutMs || 4000, () => req.destroy(new Error('timeout')));
    req.on('error', reject);
    if (bodyBuf) req.write(bodyBuf);
    req.end();
  });
}

// ---------------------------------------------------------------- catalog
async function refreshCatalog() {
  if (refreshing) return refreshing;
  refreshing = (async () => {
    const map = new Map();
    await Promise.all(
      upstreams.map(async (u) => {
        const ids = [];
        try {
          const r = await httpJson(u, 'GET', '/v1/models', null, CONNECT_TIMEOUT_MS);
          if (r.status === 200 && r.json) {
            const data = Array.isArray(r.json.data) ? r.json.data : Array.isArray(r.json) ? r.json : [];
            for (const m of data) if (m && m.id) ids.push(String(m.id));
            u.alive = true;
            u.error = null;
          } else {
            u.alive = false;
            u.error = 'HTTP ' + r.status;
          }
        } catch (e) {
          u.alive = false;
          u.error = e.code || e.message;
        }
        // declared models stay usable even when the engine is down (catalog is a hint, not a gate)
        for (const id of u.models) if (!ids.includes(id)) ids.push(id);
        u.models = ids;
        u.modelCount = ids.length;
        for (const id of ids) if (!map.has(id)) map.set(id, u);
      })
    );
    catalog = map;
    catalogAt = Date.now();
    log('[cat] ' + upstreams.map((u) => u.name + '=' + u.modelCount + (u.alive ? '' : '!')).join(' ') + ' total=' + map.size);
    return catalog;
  })().finally(() => {
    refreshing = null;
  });
  return refreshing;
}

async function ensureCatalog() {
  if (!catalogAt || Date.now() - catalogAt > CATALOG_TTL_MS) await refreshCatalog();
  return catalog;
}

function findUpstreamForModel(model) {
  if (!model) return null;
  const direct = catalog.get(model);
  if (direct) return { upstream: direct, model };
  const slash = model.indexOf('/');
  if (slash > 0) {
    const name = model.slice(0, slash);
    const real = model.slice(slash + 1);
    const u = upstreams.find((x) => x.name === name);
    if (u) return { upstream: u, model: real };
  }
  const lowered = model.toLowerCase();
  for (const u of upstreams) {
    const hit = u.models.find((m) => m.toLowerCase() === lowered);
    if (hit) return { upstream: u, model: hit };
  }
  return null;
}

// ---------------------------------------------------------------- rate limit
const buckets = new Map();
function limited(ip) {
  if (!RATE_MAX || RATE_MAX <= 0) return false;
  if (ip === '127.0.0.1' || ip === '::1' || ip === '::ffff:127.0.0.1') return false; // local callers are never throttled
  const now = Date.now();
  const b = buckets.get(ip) || { hits: [], };
  b.hits = b.hits.filter((t) => now - t < RATE_WINDOW_MS);
  if (b.hits.length >= RATE_MAX) {
    buckets.set(ip, b);
    return true;
  }
  b.hits.push(now);
  buckets.set(ip, b);
  return false;
}

// ---------------------------------------------------------------- io
function sendJson(res, code, obj) {
  const buf = Buffer.from(JSON.stringify(obj));
  res.writeHead(code, { 'content-type': 'application/json; charset=utf-8', 'content-length': buf.length });
  res.end(buf);
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on('data', (c) => {
      size += c.length;
      if (size > BODY_LIMIT) {
        reject(Object.assign(new Error('body too large'), { code: 'E2BIG' }));
        req.destroy();
        return;
      }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', reject);
  });
}

function authorized(req) {
  if (!API_KEY) return false;
  const h = String(req.headers['authorization'] || '');
  const m = h.match(/^Bearer\s+(.+)$/i);
  return !!m && m[1].trim() === API_KEY;
}

function isLoopback(req) {
  const a = req.socket.remoteAddress || '';
  return a === '127.0.0.1' || a === '::1' || a === '::ffff:127.0.0.1';
}

// ---------------------------------------------------------------- handlers
async function handleModels(req, res) {
  await ensureCatalog();
  const seen = new Set();
  const data = [];
  for (const [id, u] of catalog) {
    if (seen.has(id)) continue;
    seen.add(id);
    data.push({
      id,
      object: 'model',
      created: Math.floor(Date.now() / 1000),
      owned_by: u.name,
      status: { value: u.alive ? 'loaded' : 'unreachable' },
      gateway: { upstream: u.name, host: u.host, port: u.port },
    });
  }
  for (const u of upstreams) {
    for (const id of u.models) {
      if (seen.has(id)) continue;
      seen.add(id);
      data.push({ id, object: 'model', created: Math.floor(Date.now() / 1000), owned_by: u.name });
    }
  }
  sendJson(res, 200, { object: 'list', data });
}

async function handleProxy(req, res, urlPath) {
  if (!API_KEY) {
    sendJson(res, 500, { error: { message: 'gateway key not configured (stable-api-key.txt)', type: 'server_error' } });
    return;
  }
  if (!authorized(req)) {
    sendJson(res, 401, { error: { message: 'invalid api key', type: 'invalid_request_error' } });
    return;
  }
  if (limited(req.socket.remoteAddress || '')) {
    sendJson(res, 429, { error: { message: 'rate limit exceeded', type: 'rate_limit_error' } });
    return;
  }

  let bodyBuf = Buffer.alloc(0);
  try {
    bodyBuf = await readBody(req);
  } catch (e) {
    sendJson(res, e.code === 'E2BIG' ? 413 : 400, { error: { message: e.message, type: 'invalid_request_error' } });
    return;
  }

  let payload = null;
  let model = null;
  if (bodyBuf.length) {
    try {
      payload = JSON.parse(bodyBuf.toString('utf8'));
      if (payload && typeof payload.model === 'string') model = payload.model;
    } catch (e) {
      payload = null; // not json: forward untouched
    }
  }

  await ensureCatalog();

  let target = null;
  let sendModel = model;
  if (model) {
    const hit = findUpstreamForModel(model);
    if (!hit) {
      sendJson(res, 404, {
        error: {
          message: "model '" + model + "' is not served by any local engine",
          type: 'invalid_request_error',
          code: 'model_not_found',
          available: Array.from(catalog.keys()),
        },
      });
      return;
    }
    target = hit.upstream;
    sendModel = hit.model;
  } else if (DEFAULT_UPSTREAM) {
    target = upstreams.find((u) => u.name === DEFAULT_UPSTREAM) || null;
  } else {
    target = upstreams.find((u) => u.alive) || upstreams[0] || null;
    if (target) sendModel = target.models[0] || null;
  }

  if (!target) {
    sendJson(res, 503, { error: { message: 'no local engine available', type: 'server_error' } });
    return;
  }

  // rewrite model only when routing used an alias or a default
  let outBody = bodyBuf;
  if (payload && sendModel && sendModel !== model) {
    payload.model = sendModel;
    outBody = Buffer.from(JSON.stringify(payload));
  }

  const headers = {};
  for (const k of Object.keys(req.headers)) {
    if (k === 'host' || k === 'content-length' || k === 'authorization' || k === 'connection') continue;
    headers[k] = req.headers[k];
  }
  headers.host = target.host + ':' + target.port;
  headers['content-length'] = outBody.length;
  if (target.key) headers['authorization'] = 'Bearer ' + target.key;
  if (!headers['content-type'] && outBody.length) headers['content-type'] = 'application/json';

  log(req.method, urlPath, '->', target.name, '(' + target.host + ':' + target.port + ')', 'model=' + (sendModel || '-'));

  const up = http.request({ host: target.host, port: target.port, path: urlPath, method: req.method, headers }, (ur) => {
    const out = {};
    for (const k of Object.keys(ur.headers)) {
      if (k === 'transfer-encoding' || k === 'connection' || k === 'content-length') continue;
      out[k] = ur.headers[k];
    }
    out['x-gateway-upstream'] = target.name;
    res.writeHead(ur.statusCode, out);
    ur.pipe(res);
    ur.on('error', (e) => {
      log('[err] upstream stream:', e.message);
      try {
        res.destroy();
      } catch (_) {}
    });
    ur.setTimeout(UPSTREAM_IDLE_MS, () => {
      try {
        ur.destroy();
      } catch (_) {}
    });
    res.on('close', () => {
      try {
        ur.destroy();
      } catch (_) {}
    });
  });

  up.setTimeout(UPSTREAM_IDLE_MS, () => up.destroy(new Error('upstream idle timeout')));
  up.on('error', (e) => {
    log('[err]', target.name, e.code || e.message);
    if (!res.headersSent) {
      sendJson(res, 502, {
        error: { message: 'cannot reach engine ' + target.name, type: 'server_error', detail: e.code || e.message },
      });
    } else {
      try {
        res.destroy();
      } catch (_) {}
    }
  });
  up.end(outBody);
}

// ---------------------------------------------------------------- server
const server = http.createServer((req, res) => {
  const urlPath = (req.url || '/').split('?')[0];
  maybeReloadConfig();

  if (urlPath === '/health' || urlPath === '/') {
    if (!isLoopback(req)) {
      sendJson(res, 200, { status: 'ok' });
      return;
    }
    sendJson(res, 200, {
      status: 'ok',
      service: 'local-engine-router',
      port: PORT,
      upstreams: upstreams.map((u) => ({
        name: u.name,
        host: u.host,
        port: u.port,
        alive: u.alive,
        error: u.error,
        models: u.modelCount,
      })),
      models: catalog.size,
      bind: HOSTS.join(','),
      time: new Date().toISOString(),
    });
    return;
  }

  if (urlPath === '/v1/models' && req.method === 'GET') {
    if (!API_KEY || !authorized(req)) {
      sendJson(res, 401, { error: { message: 'invalid api key', type: 'invalid_request_error' } });
      return;
    }
    handleModels(req, res).catch((e) => sendJson(res, 500, { error: { message: e.message } }));
    return;
  }

  handleProxy(req, res, req.url || '/').catch((e) => {
    log('[err] handler:', e && e.stack ? e.stack.split('\n')[0] : String(e));
    if (!res.headersSent) sendJson(res, 500, { error: { message: String(e && e.message) || 'internal error' } });
  });
});

// poll the config file; fs.watch on Windows misses atomic replaces
setInterval(maybeReloadConfig, 2000).unref();
maybeReloadConfig();

let listening = 0;
for (const h of HOSTS) {
  server.listen(PORT, h, () => {
    listening++;
    log('listening on ' + h + ':' + PORT + (API_KEY ? '' : '  [WARN] no api key configured - /v1 will answer 500'));
    if (listening === HOSTS.length) refreshCatalog().catch(() => {});
  });
}

process.on('uncaughtException', (e) => log('[fatal] uncaught:', e && e.message));
process.on('unhandledRejection', (e) => log('[fatal] unhandled:', e && e.message));
