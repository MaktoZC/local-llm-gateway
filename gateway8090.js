'use strict';
/*
 * gateway8090.js — 局域网网关（零依赖，纯 Node http）
 *
 * 作用：把 Bionic / LM Studio 后端（127.0.0.1:<动态端口>，动态 key）
 *       暴露为固定入口 0.0.0.0:8090 + 固定 Key（LAN_GATEWAY_KEY）。
 *
 * - 校验客户端 Authorization: Bearer <LAN key>（只认请求头，不认 URL 参数）
 * - 自动注入后端真实 key
 * - SSE 流式透传（不缓冲响应）
 * - /health 免 key，附带后端连通性探测；非本机访问只回最小状态
 * - 安全加固：恒定时间 Key 比较 / IP 滑动窗口限流 / 请求体上限 /
 *             上游空闲超时 / URL 参数脱敏 / 多地址绑定
 *
 * 由 gateway-daemon.ps1 拉起；后端端口/key 变化时守护会重启本进程。
 */
const http = require('http');
const crypto = require('crypto');

const PORT = parseInt(process.env.PORT || '8090', 10);
const HOST = process.env.HOST || '0.0.0.0';
// GATEWAY_BIND 支持逗号分隔多地址；未列回环时自动补一条给本机 /health 探测
const BIND = process.env.GATEWAY_BIND || HOST;
const HOSTS = BIND.split(',').map(s => s.trim()).filter(Boolean);
if (!HOSTS.some(h => h === '0.0.0.0' || h === '127.0.0.1' || h === '::')) HOSTS.push('127.0.0.1');
const BACKEND_HOST = process.env.BIONIC_BACKEND_HOST || '127.0.0.1';
const BACKEND_PORT = parseInt(process.env.BIONIC_BACKEND_PORT || '0', 10);
const BACKEND_KEY = process.env.BIONIC_BACKEND_KEY || '';
const LAN_KEY = process.env.LAN_GATEWAY_KEY || '';

// --- 安全参数（均可用环境变量覆盖）---
const RATE_WINDOW_MS = parseInt(process.env.RATE_WINDOW_MS || '60000', 10);
const RATE_MAX = parseInt(process.env.RATE_MAX || '60', 10);            // 0 = 关闭限流
const MAX_BODY = parseInt(process.env.MAX_BODY_BYTES || '2097152', 10); // 2 MiB
const UPSTREAM_IDLE_MS = parseInt(process.env.UPSTREAM_IDLE_MS || '120000', 10);
const HEALTH_PUBLIC = process.env.HEALTH_PUBLIC === '1';

function log() {
  const a = Array.prototype.slice.call(arguments);
  console.log(new Date().toISOString(), ...a);
}
// 防止客户端误用 ?api_key= 时把 Key 写进日志
function safeUrl(u) {
  return String(u || '').replace(/([?&](?:api_key|key|token)=)[^&]*/gi, '$1<redacted>');
}
function sendJson(res, code, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(code, { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body) });
  res.end(body);
}
// 只从 Authorization 头取 Key：URL 参数会落日志/浏览器历史/Referer，一律不认
function clientKey(req) {
  const auth = req.headers['authorization'] || '';
  if (auth.toLowerCase().startsWith('bearer ')) return auth.slice(7).trim();
  return '';
}
// 双方先做 SHA-256 再比 32 字节摘要：耗时与 Key 长度无关，也不泄露长度
function safeEqual(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string' || !b) return false;
  const ha = crypto.createHash('sha256').update(a, 'utf8').digest();
  const hb = crypto.createHash('sha256').update(b, 'utf8').digest();
  return crypto.timingSafeEqual(ha, hb);
}

// --- IP 滑动窗口限流（叠加网下 remoteAddress 即真实虚拟 IP）---
const hits = new Map();
function rateLimited(ip) {
  const now = Date.now();
  let arr = hits.get(ip);
  if (!arr) { arr = []; hits.set(ip, arr); }
  while (arr.length && now - arr[0] > RATE_WINDOW_MS) arr.shift();
  if (arr.length >= RATE_MAX) return true;
  arr.push(now);
  return false;
}
setInterval(() => {
  const now = Date.now();
  for (const [ip, arr] of hits) {
    while (arr.length && now - arr[0] > RATE_WINDOW_MS) arr.shift();
    if (!arr.length) hits.delete(ip);
  }
}, 300000).unref();

const HOP = ['connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
  'te', 'trailers', 'transfer-encoding', 'upgrade'];

// 请求体整体读入并封顶；OpenAI 兼容 API 的请求体是 JSON，无流式上传需求
function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0, done = false;
    const finish = (err, body, tooLarge) => {
      if (done) return;
      done = true;
      if (err) reject(err);
      else resolve({ body, tooLarge });
    };
    req.on('data', c => {
      size += c.length;
      if (size > MAX_BODY) {
        try { req.pause(); } catch (_) {}
        finish(null, null, true);
        return;
      }
      chunks.push(c);
    });
    req.on('end', () => finish(null, Buffer.concat(chunks), false));
    req.on('error', e => finish(e, null, false));
  });
}

function handleHealth(req, res) {
  const localAddr = req.socket.localAddress || '';
  const fromLoopback = localAddr === '127.0.0.1' || localAddr === '::1' || localAddr === '::ffff:127.0.0.1';
  const base = {
    status: BACKEND_PORT ? 'ok' : 'degraded',
    service: 'lm-studio-lan-gateway',
    time: new Date().toISOString()
  };
  // 非本机只回最小存活状态：不暴露后端地址/状态（本机探测与部署脚本走 127.0.0.1）
  if (!fromLoopback && !HEALTH_PUBLIC) { sendJson(res, 200, base); return; }

  base.backendReachable = false;
  if (!BACKEND_PORT) {
    base.backendError = 'backend not configured';
    sendJson(res, 200, base);
    return;
  }
  // 只允许 finish() 发响应（done 标志防重发；close/end/error 都可能先后触发）
  let done = false;
  const finish = (extra) => {
    if (done) return;
    done = true;
    try {
      Object.assign(base, extra);
      sendJson(res, 200, base);
    } catch (e) {
      log('/health finish error:', e && e.message);
      try { res.destroy(); } catch (_) {}
    }
  };
  const probeHeaders = BACKEND_KEY ? { Authorization: 'Bearer ' + BACKEND_KEY } : {};
  const probe = http.request(
    { host: BACKEND_HOST, port: BACKEND_PORT, path: '/v1/models', method: 'GET', headers: probeHeaders },
    (up) => {
      let n = 0;
      up.on('data', (c) => { n += c.length; });
      up.on('end', () => finish({ backendReachable: up.statusCode === 200, backendStatus: up.statusCode }));
      up.on('error', (e) => finish({ backendReachable: false, backendError: e.code || e.message }));
    }
  );
  probe.on('error', (e) => finish({ backendReachable: false, backendError: e.code || e.message }));
  probe.setTimeout(4000, () => { try { probe.destroy(); } catch (_) {} finish({ backendReachable: false, backendError: 'probe timeout' }); });
  probe.end();
}

async function handleAsync(req, res) {
  let pathname = req.url || '/';
  const qIdx = pathname.indexOf('?');
  if (qIdx >= 0) pathname = pathname.slice(0, qIdx);

  if (pathname === '/health') { handleHealth(req, res); return; }

  const ip = req.socket.remoteAddress || 'unknown';
  if (RATE_MAX > 0 && rateLimited(ip)) {
    res.setHeader('Retry-After', Math.ceil(RATE_WINDOW_MS / 1000));
    sendJson(res, 429, { error: { message: 'too many requests', type: 'rate_limit_error' } });
    return;
  }

  const key = clientKey(req);
  if (!safeEqual(key, LAN_KEY)) {
    sendJson(res, 401, {
      error: {
        message: 'Invalid API key. Send header: Authorization: Bearer <your-key>',
        type: 'invalid_request_error',
        code: 'invalid_api_key'
      }
    });
    return;
  }
  if (!BACKEND_PORT) {
    sendJson(res, 503, { error: { message: 'model backend not configured', type: 'server_error' } });
    return;
  }

  let body, tooLarge;
  try {
    ({ body, tooLarge } = await readBody(req));
  } catch (e) {
    sendJson(res, 400, { error: { message: 'cannot read request body', type: 'invalid_request_error' } });
    return;
  }
  if (tooLarge) {
    sendJson(res, 413, { error: { message: 'request body too large', type: 'invalid_request_error', limit: MAX_BODY } });
    return;
  }

  // ---------- 转发（SSE 流式透传） ----------
  const headers = {};
  for (const k of Object.keys(req.headers)) {
    if (HOP.indexOf(k.toLowerCase()) >= 0) continue;
    headers[k] = req.headers[k];
  }
  headers['host'] = BACKEND_HOST + ':' + BACKEND_PORT;
  if (BACKEND_KEY) { headers['authorization'] = 'Bearer ' + BACKEND_KEY; } else { delete headers['authorization']; }

  log(req.method, safeUrl(req.url), '->', BACKEND_HOST + ':' + BACKEND_PORT);
  const up = http.request(
    { host: BACKEND_HOST, port: BACKEND_PORT, path: req.url, method: req.method, headers },
    (upstream) => {
      const out = {};
      for (const k of Object.keys(upstream.headers)) {
        if (HOP.indexOf(k.toLowerCase()) >= 0) continue;
        out[k] = upstream.headers[k];
      }
      res.writeHead(upstream.statusCode, out);
      upstream.pipe(res);
      upstream.on('error', (e) => {
        log('upstream stream error:', e.message);
        try { res.end(); } catch (_) {}
      });
      upstream.setTimeout(UPSTREAM_IDLE_MS, () => { try { upstream.destroy(); } catch (_) {} });
      res.on('close', () => { try { upstream.destroy(); } catch (_) {} });
    }
  );
  up.setTimeout(UPSTREAM_IDLE_MS, () => up.destroy(new Error('upstream idle timeout')));
  up.on('error', (e) => {
    log('backend connect error:', e.code || e.message);
    if (!res.headersSent) {
      sendJson(res, 502, { error: { message: 'cannot reach model backend', type: 'server_error', detail: e.code || e.message } });
    } else {
      try { res.destroy(); } catch (_) {}
    }
  });
  req.on('aborted', () => { try { up.destroy(); } catch (_) {} });
  if (body && body.length) up.write(body);
  up.end();
}

function handle(req, res) {
  handleAsync(req, res).catch((e) => {
    log('HANDLE ERROR:', e && e.message);
    if (!res.headersSent) sendJson(res, 500, { error: { message: 'internal gateway error', type: 'server_error' } });
    else try { res.destroy(); } catch (_) {}
  });
}

// ---------- 监听：明文 HTTP，可多地址（如虚拟 IP + 127.0.0.1） ----------
const servers = HOSTS.map((h) => {
  const s = http.createServer(handle);
  s.on('error', (e) => { log('SERVER ERROR (' + h + ')', e.code || e.message); process.exit(1); });
  return { h, s };
});
for (const { h, s } of servers) {
  s.listen(PORT, h, () => {
    log('gateway listening on ' + h + ':' + PORT,
        '-> ' + BACKEND_HOST + ':' + (BACKEND_PORT || '(none)'),
        'lanKey=' + (LAN_KEY ? 'set' : 'MISSING'),
        'backendKey=' + (BACKEND_KEY ? 'set' : 'MISSING'));
  });
}

process.on('uncaughtException', (e) => {
  console.error('UNCAUGHT EXCEPTION (exiting for daemon restart):', e && e.stack || e);
  process.exit(97);
});
process.on('unhandledRejection', (e) => {
  console.error('UNHANDLED REJECTION:', e);
});

for (const sig of ['SIGTERM', 'SIGINT']) {
  process.on(sig, () => {
    let pending = servers.length;
    if (!pending) process.exit(0);
    for (const { s } of servers) {
      try { s.close(() => { if (--pending === 0) process.exit(0); }); } catch (_) { if (--pending === 0) process.exit(0); }
    }
    setTimeout(() => process.exit(0), 1500).unref();
  });
}
