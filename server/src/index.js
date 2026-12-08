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
 *                                returns { ok, reason, used, max }
 *
 * Key formats:
 *   v2  SBPRO2-<base64url(payload)>.<base64url(ed25519 signature)>
 *       Verified with the Ed25519 PUBLIC key only. The private key exists
 *       solely in the issuer's local tools/gen_license.py key file.
 *   v1  SBPRO-<base64url(payload)>.<djb2 sig>   (LEGACY, migration window)
 *       The v1 shared secret was published in this repo's git history and
 *       must be considered public. It is therefore read from the Worker's
 *       secret env (LEGACY_SECRET), never from source, and v1 keys stop
 *       being accepted after LEGACY_SUNSET (unix seconds; 0 = no sunset
 *       configured -> v1 rejected). Device-cap enforcement below is the
 *       only remaining barrier for v1 keys.
 *
 * Worker configuration (wrangler secrets / vars):
 *   LICENSE_KV      KV namespace binding (required)
 *   PUBLIC_KEY_B64  base64 raw Ed25519 public key (var; default below)
 *   LEGACY_SECRET   v1 shared secret (secret; unset = v1 fully rejected)
 *   LEGACY_SUNSET   unix seconds after which v1 is rejected (var)
 */

// TODO(issuer): replace with the production public key printed by
//   python tools/gen_license.py --gen-keypair
// This default is a throwaway TEST key; its private half is not used
// anywhere in production.
const PUBLIC_KEY_B64_DEFAULT = 'VItbwt76VfvWvlAmvdvz0r72otZreb3A/sB/Q6GZvZk=';
const PREFIX_V2 = 'SBPRO2-';
const PREFIX_V1 = 'SBPRO-';
const MAX_DEVICES = 2;

// ---------- helpers ----------

function b64UrlToBytes(str) {
  let s = str.replace(/-/g, '+').replace(/_/g, '/');
  while (s.length % 4) s += '=';
  const bin = atob(s);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function b64ToBytes(str) {
  const bin = atob(str);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function parsePayload(payloadB64) {
  const text = new TextDecoder().decode(b64UrlToBytes(payloadB64));
  const obj = JSON.parse(text);
  const exp = Number(obj.exp || 0);
  if (exp > 0 && Math.floor(Date.now() / 1000) > exp) return null; // expired
  return { key: payloadB64, exp };
}

// ---------- v2: Ed25519 verify (WebCrypto) ----------

let _pubKeyPromise = null;
function publicKey(env) {
  if (!_pubKeyPromise) {
    const raw = b64ToBytes(env.PUBLIC_KEY_B64 || PUBLIC_KEY_B64_DEFAULT);
    _pubKeyPromise = crypto.subtle.importKey('raw', raw, 'Ed25519', false,
      ['verify']);
  }
  return _pubKeyPromise;
}

async function verifyV2(code, env) {
  const body = code.slice(PREFIX_V2.length);
  const dot = body.lastIndexOf('.');
  if (dot <= 0) return null;
  const payload = body.slice(0, dot);
  const sig = body.slice(dot + 1);
  try {
    const key = await publicKey(env);
    const ok = await crypto.subtle.verify(
      'Ed25519', key, b64UrlToBytes(sig),
      new TextEncoder().encode(payload));
    if (!ok) return null;
    return parsePayload(payload);
  } catch (_) {
    return null;
  }
}

// ---------- v1: legacy djb2 verify (secret from env only) ----------

function signV1(input, secret) {
  let h = 5381;
  const s = input + secret;
  for (let i = 0; i < s.length; i++) {
    h = ((h << 5) + h + s.charCodeAt(i)) & 0x7fffffff;
  }
  return h.toString(36);
}

function verifyV1(code, env) {
  const secret = env.LEGACY_SECRET;
  if (!secret) return null; // no secret configured -> v1 fully retired
  const sunset = Number(env.LEGACY_SUNSET || 0);
  if (sunset > 0 && Math.floor(Date.now() / 1000) > sunset) return null;
  const body = code.slice(PREFIX_V1.length);
  const dot = body.lastIndexOf('.');
  if (dot <= 0) return null;
  const payload = body.slice(0, dot);
  const sig = body.slice(dot + 1);
  if (sig !== signV1(payload, secret)) return null;
  try {
    return parsePayload(payload);
  } catch (_) {
    return null;
  }
}

async function parseAndVerify(code, env) {
  if (typeof code !== 'string') return null;
  if (code.startsWith(PREFIX_V2)) return verifyV2(code, env);
  if (code.startsWith(PREFIX_V1)) return verifyV1(code, env);
  return null;
}

// ---------- HTTP ----------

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

    const parsed = await parseAndVerify(code, env);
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
