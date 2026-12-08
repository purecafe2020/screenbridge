#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""ScreenBridge commercial license key generator (v2, Ed25519).

Key format: SBPRO2-<base64url(payload)>.<base64url(signature)>
  payload   = {"exp": <unix seconds>, "note": "...", "jti": "<short id>"}
              (exp=0 means no expiry)
  signature = Ed25519 signature over the ASCII bytes of the payload string
              (the base64url text itself, exactly as it appears in the key).

Security model (changed in v2):
  - The PRIVATE key lives only in a local key file on the issuer's machine
    (default: tools/.sb_license_privkey.pem, git-ignored; override with the
    SB_LICENSE_KEY_FILE environment variable). It is NEVER in the repo.
  - The app and the activation server embed only the PUBLIC key and verify.
  - v1 keys (SBPRO-..., djb2 + shared secret) are forgeable now that the old
    secret has been published in git history. --legacy exists only for the
    migration window; do not issue new v1 keys for sale. The old secret is
    read from SB_LEGACY_SECRET (never hardcode it).

Usage:
  python tools/gen_license.py --gen-keypair   # once: create keypair, prints
                                              # the public key to embed
  python tools/gen_license.py                 # 1 key, 1 year
  python tools/gen_license.py --days 0        # never expires
  python tools/gen_license.py --batch 100 --out keys.txt

Requires: pip install cryptography
"""
import argparse
import base64
import json
import os
import sys
import time
import uuid

PREFIX_V2 = "SBPRO2-"
PREFIX_V1 = "SBPRO-"
DEFAULT_KEY_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                ".sb_license_privkey.pem")


def b64u(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).decode("ascii").rstrip("=")


def load_private_key():
    from cryptography.hazmat.primitives import serialization
    path = os.environ.get("SB_LICENSE_KEY_FILE", DEFAULT_KEY_FILE)
    if not os.path.exists(path):
        sys.exit(f"Private key not found: {path}\n"
                 f"Run: python tools/gen_license.py --gen-keypair")
    with open(path, "rb") as f:
        return serialization.load_pem_private_key(f.read(), password=None)


def gen_keypair():
    from cryptography.hazmat.primitives.asymmetric.ed25519 import (
        Ed25519PrivateKey)
    from cryptography.hazmat.primitives import serialization
    path = os.environ.get("SB_LICENSE_KEY_FILE", DEFAULT_KEY_FILE)
    if os.path.exists(path):
        sys.exit(f"Refusing to overwrite existing key file: {path}")
    key = Ed25519PrivateKey.generate()
    pem = key.private_bytes(serialization.Encoding.PEM,
                            serialization.PrivateFormat.PKCS8,
                            serialization.NoEncryption())
    with open(path, "wb") as f:
        f.write(pem)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass
    pub_raw = key.public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    pub_b64 = base64.b64encode(pub_raw).decode("ascii")
    print(f"Private key written to: {path}  (keep it secret, back it up!)")
    print(f"Public key (base64, raw 32 bytes): {pub_b64}")
    print("Embed this public key in:")
    print("  - apps/mobile/lib/core/license.dart  -> _publicKeyB64")
    print("  - server/src/index.js                -> PUBLIC_KEY_B64 default")
    print("Losing the private key = you can never issue v2 keys again.")
    print("Leaking it = anyone can. Treat it like the app signing keystore.")


def generate_v2(days: int, note: str) -> str:
    key = load_private_key()
    exp = 0 if days == 0 else int(time.time()) + days * 86400
    obj = {"exp": exp, "jti": uuid.uuid4().hex[:12]}
    if note:
        obj["note"] = note
    raw = json.dumps(obj, separators=(",", ":"),
                     ensure_ascii=False).encode("utf-8")
    payload = b64u(raw)
    sig = key.sign(payload.encode("ascii"))
    return f"{PREFIX_V2}{payload}.{b64u(sig)}"


# ---- v1 legacy (migration only) ----

def sign_v1(payload: str, secret: str) -> str:
    h = 5381
    for c in (payload + secret):
        h = ((h << 5) + h + ord(c)) & 0x7FFFFFFF
    digits = "0123456789abcdefghijklmnopqrstuvwxyz"
    if h == 0:
        return "0"
    out = ""
    while h:
        out = digits[h % 36] + out
        h //= 36
    return out


def generate_v1(days: int, note: str) -> str:
    secret = os.environ.get("SB_LEGACY_SECRET", "")
    if not secret:
        sys.exit("--legacy needs SB_LEGACY_SECRET set (the v1 shared secret).")
    exp = 0 if days == 0 else int(time.time()) + days * 86400
    obj = {"exp": exp}
    if note:
        obj["note"] = note
    raw = json.dumps(obj, separators=(",", ":"),
                     ensure_ascii=False).encode("utf-8")
    payload = b64u(raw)
    return f"{PREFIX_V1}{payload}.{sign_v1(payload, secret)}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--gen-keypair", action="store_true",
                    help="create a new Ed25519 keypair and print the "
                         "public key to embed in app + server")
    ap.add_argument("--days", type=int, default=365,
                    help="validity in days; 0 = never expires (default: 365)")
    ap.add_argument("--note", type=str, default="",
                    help="optional note, e.g. buyer email")
    ap.add_argument("--batch", type=int, default=1,
                    help="how many keys to generate (default: 1)")
    ap.add_argument("--out", type=str, default="",
                    help="write keys to this file, one per line")
    ap.add_argument("--legacy", action="store_true",
                    help="generate a v1 (SBPRO-) key instead; migration "
                         "only, needs SB_LEGACY_SECRET")
    args = ap.parse_args()

    if args.gen_keypair:
        gen_keypair()
        return

    gen = generate_v1 if args.legacy else generate_v2
    if args.batch == 1 and not args.out:
        print(gen(args.days, args.note))
        return

    pn = (args.note + "-") if args.note else ""
    if args.legacy:
        keys = [gen(args.days, f"{pn}{uuid.uuid4().hex[:8]}")
                for _ in range(args.batch)]
    else:
        keys = [gen(args.days, pn.rstrip("-"))
                for _ in range(args.batch)]
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            f.write("\n".join(keys) + "\n")
        print(f"Wrote {len(keys)} keys to {args.out}")
    else:
        for k in keys:
            print(k)


if __name__ == "__main__":
    main()
