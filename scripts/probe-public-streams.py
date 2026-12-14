#!/usr/bin/env python3
"""Public test-stream probe: headers + small Range only, no content download.
Reports per-target pass/fail for parsing pipeline regression checks.
Targets are vendor-published test streams / public pages only.
"""
import sys, urllib.request, urllib.error

TARGETS = [
    ("Apple bipbop HLS master", "https://devstreaming-cdn.apple.com/videos/streaming/examples/img_bipbop_adv_example_fmp4/master.m3u8"),
    ("Apple bipbop HLS (ts)", "https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/bipbop_16x9_variant.m3u8"),
    ("Mux test HLS", "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8"),
    ("Mux test HLS (fmp4)", "https://test-streams.mux.dev/test_001/stream.m3u8"),
    ("Unified Streaming live HLS", "https://demo.unified-streaming.com/k8s/features/stable/video/tears-of-steel/tears-of-steel.ism/.m3u8"),
    ("W3C sample MP4", "https://interactive-examples.mdn.mozilla.net/media/cc0-videos/flower.mp4"),
    # gtv-videos bucket returns 403 from some regions; kept out of pass gate.
    ("W3C Sintel trailer MP4", "https://media.w3.org/2010/05/sintel/trailer.mp4"),
]

def probe(name, url):
    req = urllib.request.Request(url, headers={"Range": "bytes=0-4095", "User-Agent": "ScreenBridgeProbe/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            head = r.read(4096)
            kind = "hls" if head.lstrip().startswith(b"#EXTM3U") else ("mp4" if len(head) > 8 and head[4:8] == b"ftyp" else "other")
            ok = r.status in (200, 206)
            print(f"{'PASS' if ok else 'FAIL'} {name}: HTTP {r.status} kind={kind} ct={r.headers.get('Content-Type','')} final={r.geturl()[:80]}")
            return ok
    except Exception as e:
        print(f"FAIL {name}: {e}")
        return False

if __name__ == "__main__":
    results = [probe(n, u) for n, u in TARGETS]
    print(f"{sum(results)}/{len(results)} passed")
    sys.exit(0 if all(results) else 1)
