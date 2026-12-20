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
}
