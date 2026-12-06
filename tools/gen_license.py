#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""ScreenBridge commercial license key generator.

Generates keys the app accepts: SBPRO-<base64url(payload)>.<sig>
  payload = {"exp": <unix seconds>, "note": "..."}  (exp=0 means no expiry)
  sig     = djb2-style hash of (payload + secret), base36  -- MUST match Dart.

This is a "honest system" license, NOT cryptographically strong: the secret is
embedded in the app and can be reversed. It exists to keep clear boundaries
and give paying users a visible credential, not to stop determined cracking.

Usage:
  python tools/gen_license.py                 # 1 year, no note
  python tools/gen_license.py --days 365      # custom validity
  python tools/gen_license.py --days 0        # never expires
  python tools/gen_license.py --note " buyer@email "
"""
import argparse
import base64
import json
import time

SECRET = "screenbridge-commercial-2026"
PREFIX = "SBPRO-"


def sign(payload: str) -> str:
    # Mirrors Dart: h=5381; h=((h<<5)+h+c)&0x7fffffff for each UTF-16 code unit.
    # payload and SECRET are ASCII, so ord(c) == codeUnit.
    h = 5381
    for c in (payload + SECRET):
        h = ((h << 5) + h + ord(c)) & 0x7FFFFFFF
    # base36, lowercase
    digits = "0123456789abcdefghijklmnopqrstuvwxyz"
    if h == 0:
        return "0"
    out = ""
    while h:
        out = digits[h % 36] + out
        h //= 36
    return out


def generate(days: int, note: str) -> str:
    exp = 0 if days == 0 else int(time.time()) + days * 86400
    obj = {"exp": exp}
    if note:
        obj["note"] = note
    raw = json.dumps(obj, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    payload = base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")
    return f"{PREFIX}{payload}.{sign(payload)}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int, default=365,
                    help="validity in days; 0 = never expires (default: 365)")
    ap.add_argument("--note", type=str, default="",
                    help="optional note, e.g. buyer email")
    args = ap.parse_args()
    print(generate(args.days, args.note))


if __name__ == "__main__":
    main()
