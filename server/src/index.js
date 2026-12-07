/**
 * ScreenBridge license activation service (Cloudflare Worker).
 *
 * Why a server: a purely offline key cannot prevent "one key shared by many",
 * because the app has no shared memory of how many devices already used it.
 * This service keeps a per-key device list in KV and caps activations.
 *
 * Endpoints:
 *   GET  /health              -> { ok: true }
 *   POST /activate            -> body: { code, deviceId }
 *                                 returns { ok, reason, used, max }
 *
 * The signature algorithm MUST match Dart (lib/core/license.dart) and
 * tools/gen_license.py exactly. Do not change it without updating all three.
 */

const SECRET = 'screenbridge-commercial-2026';
const PREFIX = 'SBPRO-';
const MAX_DEVICES = 2;

// djb2-style hash, 31-bit, base36. Byte-for-byte identical to the app.
function sign(input) {
  let h = 5381;
  const s = input + SECRET;
  for (let i = 0; i < s.length; i++) {
    // JS bit ops are 32-bit signed; & 0x7fffffff keeps the 31-bit positive range,
    // matching Dart's `& 0x7fffffff` on an int.
    h = ((h << 5) + h + s.charCodeAt(i)) & 0x7fffffff;
  }
  return h.toString(36);
}

function base64UrlDecode(str) {
  let s = str.replace(/-/g, '+').replace(/_/g, '/');
  while (s.length % 4) s += '=';
  return decodeURIComponent(
    atob(s)
      .split('')
      .map((c) => '%' + ('0000' + c.charCodeAt(0).toString(16)).slice(-2))
      .join('')
  );
}

function parseAndVerify(code) {
  if (typeof code !== 'string' || !code.startsWith(PREFIX)) return null;
  const body = code.slice(PREFIX.length);
  const dot = body.lastIndexOf('.');
  if (dot <= 0) return null;
  const payload = body.slice(0, dot);
  const sig = body.slice(dot + 1);
  if (sig !== sign(payload)) return null; // signature mismatch -> forged/typo
  try {
    const obj = JSON.parse(base64UrlDecode(payload));
    const exp = Number(obj.exp || 0);
    if (exp > 0 && Math.floor(Date.now() / 1000) > exp) return null; // expired
    return { key: payload, exp };
  } catch (_) {
    return null;
  }
}

function json(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: {
      'content-type': 'application/json; charset=utf-8',
      'access-control-allow-origin': '*',
    },
  });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (url.pathname === '/health') {
      return json({ ok: true, service: 'screenbridge-license' });
    }

    if (url.pathname !== '/activate' || request.method !== 'POST') {
      return json({ ok: false, reason: 'not_found' }, 404);
    }

    let data;
    try {
      data = await request.json();
    } catch (_) {
      return json({ ok: false, reason: 'bad_body' }, 400);
    }

    const code = (data.code || '').trim();
    const deviceId = (data.deviceId || '').trim();
    if (!code || !deviceId || deviceId.length > 128) {
      return json({ ok: false, reason: 'bad_params' }, 400);
    }

    const parsed = parseAndVerify(code);
    if (!parsed) {
      return json({ ok: false, reason: 'invalid' });
    }

    const kv = env.LICENSE_KV;
    const raw = await kv.get(parsed.key, 'json');
    let devices = raw && Array.isArray(raw.devices) ? raw.devices : [];

    if (!devices.includes(deviceId)) {
      if (devices.length >= MAX_DEVICES) {
        return json({ ok: false, reason: 'limit', used: devices.length, max: MAX_DEVICES });
      }
      devices.push(deviceId);
      await kv.put(parsed.key, JSON.stringify({ devices, note: parsed.exp }));
    }

    return json({ ok: true, used: devices.length, max: MAX_DEVICES });
  },
};
