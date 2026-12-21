import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/obs_relay.dart';

void main() {
  test('rewritePlaylist rewrites segments, sub-playlists and key URIs', () {
    const body = '#EXTM3U\n'
        '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=1\n'
        'sub/index.m3u8\n'
        '#EXTINF:4,\n'
        'seg1.ts\n'
        'https://cdn.example.com/abs.ts\n';
    final out = ObsRelay.rewritePlaylist(
        body, 'https://cdn.example.com/live/master.m3u8', 9999);
    expect(out, contains('127.0.0.1:9999/seg?u='));
    expect(out, contains(Uri.encodeQueryComponent(
        'https://cdn.example.com/live/key.bin')));
    expect(out, contains(Uri.encodeQueryComponent(
        'https://cdn.example.com/live/sub/index.m3u8')));
    expect(out, contains(Uri.encodeQueryComponent(
        'https://cdn.example.com/live/seg1.ts')));
    expect(out, contains(Uri.encodeQueryComponent(
        'https://cdn.example.com/abs.ts')));
    expect(out, isNot(contains('\nseg1.ts')));
  });

  test('relay proxies upstream with headers on loopback', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    String? seenReferer;
    upstream.listen((req) async {
      seenReferer = req.headers.value('referer');
      req.response.headers.contentType =
          ContentType('application', 'vnd.apple.mpegurl');
      req.response.write('#EXTM3U\nseg.ts\n');
      await req.response.close();
    });
    final relay = await ObsRelay.start(
      sourceUrl: 'http://127.0.0.1:${upstream.port}/live.m3u8',
      headers: const {'Referer': 'https://example.com/'},
      port: 0, // 测试不占固定端口
    );
    try {
      final client = HttpClient();
      final resp = await (await client.getUrl(Uri.parse(relay.obsUrl)))
          .close();
      final body = await resp.transform(utf8.decoder).join();
      client.close(force: true);
      expect(resp.statusCode, 200);
      expect(seenReferer, 'https://example.com/');
      expect(body, contains('/seg?u='));
    } finally {
      await relay.stop();
      await upstream.close(force: true);
    }
  });

  test('fixed port and OBS url constants', () {
    expect(ObsRelay.fixedPort, 18923);
    expect(ObsRelay.fixedObsUrl, 'http://127.0.0.1:18923/stream');
  });

  Future<String> fetch(String url) async {
    final client = HttpClient();
    try {
      final resp = await (await client.getUrl(Uri.parse(url))).close();
      final body = await resp.transform(utf8.decoder).join();
      expect(resp.statusCode, 200);
      return body;
    } finally {
      client.close(force: true);
    }
  }

  Future<HttpServer> upstream(String body,
      {void Function(HttpRequest)? onReq}) async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    s.listen((req) async {
      onReq?.call(req);
      req.response.headers.contentType = ContentType.text;
      req.response.write(body);
      await req.response.close();
    });
    return s;
  }

  test('swapSource changes upstream without changing OBS address', () async {
    String? seenRefererB;
    final a = await upstream('AAA');
    final b = await upstream('BBB',
        onReq: (req) => seenRefererB = req.headers.value('referer'));
    final relay = await ObsRelay.start(
      sourceUrl: 'http://127.0.0.1:${a.port}/a.ts',
      sourceName: '频道A',
      port: 0,
    );
    try {
      final url = relay.obsUrl;
      expect(await fetch(url), 'AAA');
      relay.swapSource(
        sourceUrl: 'http://127.0.0.1:${b.port}/b.ts',
        headers: const {'Referer': 'https://b.example.com/'},
        sourceName: '频道B',
      );
      expect(relay.obsUrl, url); // 地址不变，OBS 不用改
      expect(relay.sourceName, '频道B');
      expect(await fetch(url), 'BBB'); // 同地址打到新上游
      expect(seenRefererB, 'https://b.example.com/');
    } finally {
      await relay.stop();
      await a.close(force: true);
      await b.close(force: true);
    }
  });

  test('occupied port falls back to ephemeral and says so (own relay)',
      () async {
    final up = await upstream('UP');
    final first = await ObsRelay.start(
      sourceUrl: 'http://127.0.0.1:${up.port}/x.ts',
      sourceName: '旧交付',
      port: 0,
    );
    try {
      // 模拟固定端口被自家旧中继占着：往它的端口再起一个。
      final second = await ObsRelay.start(
        sourceUrl: 'http://127.0.0.1:${up.port}/x.ts',
        port: first.port,
      );
      try {
        expect(second.port, isNot(first.port));
        expect(second.portFallback, isTrue);
        expect(second.occupiedByOwnRelay, isTrue);
        expect(second.obsUrl, 'http://127.0.0.1:${second.port}/stream');
        expect(await fetch(second.obsUrl), 'UP');
        expect(await fetch('http://127.0.0.1:${first.port}/ping'),
            contains(ObsRelay.pingMarker));
      } finally {
        await second.stop();
      }
    } finally {
      await first.stop();
      await up.close(force: true);
    }
  });

  test('occupied port falls back honestly when another app holds it', () async {
    final squatter = await upstream('not-obs-relay');
    final up = await upstream('UP');
    try {
      final relay = await ObsRelay.start(
        sourceUrl: 'http://127.0.0.1:${up.port}/x.ts',
        port: squatter.port,
      );
      try {
        expect(relay.port, isNot(squatter.port));
        expect(relay.portFallback, isTrue);
        expect(relay.occupiedByOwnRelay, isFalse);
        expect(await fetch(relay.obsUrl), 'UP');
      } finally {
        await relay.stop();
      }
    } finally {
      await squatter.close(force: true);
      await up.close(force: true);
    }
  });
}
