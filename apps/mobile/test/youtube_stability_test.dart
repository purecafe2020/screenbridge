import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/range_proxy.dart';
import 'package:screenbridge_mobile/core/youtube_resolver.dart';

/// 模拟 googlevideo：开放式/无 Range 请求 403，只认有界 Range。
Future<HttpServer> _boundedOnlyServer(List<int> payload,
    {bool ignoreRange = false, int failFirstWith = 0}) async {
  var failuresLeft = failFirstWith > 0 ? 1 : 0;
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    final range = req.headers.value('range');
    final paramRange = req.uri.queryParameters['range'];
    if (failuresLeft > 0) {
      failuresLeft--;
      req.response.statusCode = failFirstWith;
      await req.response.close();
      return;
    }
    if (ignoreRange) {
      req.response.statusCode = 200;
      req.response.headers.contentLength = payload.length;
      req.response.add(payload);
      await req.response.close();
      return;
    }
    final m = range != null
        ? RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)
        : (paramRange != null
            ? RegExp(r'^(\d+)-(\d+)$').firstMatch(paramRange)
            : null);
    if (m == null) {
      // 开放式 bytes=0- / 无 Range：googlevideo 403 形态
      req.response.statusCode = 403;
      await req.response.close();
      return;
    }
    final start = int.parse(m.group(1)!);
    var end = int.parse(m.group(2)!);
    if (start >= payload.length) {
      req.response.statusCode = 416;
      req.response.headers.set('Content-Range', 'bytes */${payload.length}');
      await req.response.close();
      return;
    }
    if (end >= payload.length) end = payload.length - 1;
    req.response.statusCode = 206;
    req.response.headers
        .set('Content-Range', 'bytes $start-$end/${payload.length}');
    req.response.headers.contentLength = end - start + 1;
    req.response.add(payload.sublist(start, end + 1));
    await req.response.close();
  });
  return server;
}

Future<(int, List<int>, HttpHeaders)> _get(String url,
    {String? range, String method = 'GET'}) async {
  final client = HttpClient();
  try {
    final req = await client.openUrl(method, Uri.parse(url));
    if (range != null) req.headers.set('Range', range);
    final res = await req.close();
    final bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
    return (res.statusCode, bytes, res.headers);
  } finally {
    client.close(force: true);
  }
}

void main() {
  group('range request parsing', () {
    test('span, open, suffix, invalid', () {
      expect(parseRangeRequest('bytes=0-'), isA<SpanRange>());
      expect((parseRangeRequest('bytes=100-199') as SpanRange).end, 199);
      expect((parseRangeRequest('bytes=-500') as SuffixRange).length, 500);
      expect(parseRangeRequest('bytes=-'), isNull);
      expect(parseRangeRequest('bytes=0-1,5-6'), isNull);
      expect(parseRangeRequest('bytes=9-5'), isNull);
    });
    test('header sanitizing drops hop headers', () {
      final out = sanitizedProxyHeaders(
          {'Host': 'x', 'Range': 'bytes=0-', 'User-Agent': 'ua'});
      expect(out, {'User-Agent': 'ua'});
    });
    test('range param url', () {
      expect(rangeParamUrl('https://h/v?expire=1', 10, 20),
          contains('range=10-20'));
    });
  });

  group('bounded range proxy vs googlevideo-like upstream', () {
    final payload = List<int>.generate(100000, (i) => i % 251);

    test('open-ended mpv request translated to bounded chunks', () async {
      final upstream = await _boundedOnlyServer(payload);
      final proxy = BoundedRangeProxy(chunkBytes: 16384, firstChunkBytes: 4096);
      final url = await proxy.register(
          'http://127.0.0.1:${upstream.port}/videoplayback', const {});
      final (status, bytes, headers) = await _get(url, range: 'bytes=0-');
      expect(status, 206);
      expect(bytes, payload);
      expect(headers.value('content-range'), 'bytes 0-99999/100000');
      await upstream.close(force: true);
    });

    test('no-range request also works', () async {
      final upstream = await _boundedOnlyServer(payload);
      final proxy = BoundedRangeProxy(chunkBytes: 16384, firstChunkBytes: 4096);
      final url = await proxy.register(
          'http://127.0.0.1:${upstream.port}/v', const {});
      final (status, bytes, _) = await _get(url);
      expect(status, 200);
      expect(bytes, payload);
      await upstream.close(force: true);
    });

    test('seek: mid-file span', () async {
      final upstream = await _boundedOnlyServer(payload);
      final proxy = BoundedRangeProxy(chunkBytes: 16384, firstChunkBytes: 4096);
      final url = await proxy.register(
          'http://127.0.0.1:${upstream.port}/v', const {});
      final (status, bytes, headers) =
          await _get(url, range: 'bytes=50000-59999');
      expect(status, 206);
      expect(bytes, payload.sublist(50000, 60000));
      expect(headers.value('content-range'), 'bytes 50000-59999/100000');
      await upstream.close(force: true);
    });

    test('suffix range (mp4 moov)', () async {
      final upstream = await _boundedOnlyServer(payload);
      final proxy = BoundedRangeProxy(chunkBytes: 16384, firstChunkBytes: 4096);
      final url = await proxy.register(
          'http://127.0.0.1:${upstream.port}/v', const {});
      final (status, bytes, headers) = await _get(url, range: 'bytes=-1000');
      expect(status, 206);
      expect(bytes, payload.sublist(99000));
      expect(headers.value('content-range'), 'bytes 99000-99999/100000');
      await upstream.close(force: true);
    });

    test('upstream ignores range (200): slice correctly', () async {
      final upstream = await _boundedOnlyServer(payload, ignoreRange: true);
      final proxy = BoundedRangeProxy(chunkBytes: 16384, firstChunkBytes: 4096);
      final url = await proxy.register(
          'http://127.0.0.1:${upstream.port}/v', const {});
      final (status, bytes, _) = await _get(url, range: 'bytes=90000-');
      expect(status, 206);
      expect(bytes, payload.sublist(90000));
      await upstream.close(force: true);
    });

    test('transient 403 on first chunk retried via range param', () async {
      final upstream = await _boundedOnlyServer(payload, failFirstWith: 403);
      final proxy = BoundedRangeProxy(chunkBytes: 16384, firstChunkBytes: 4096);
      final url = await proxy.register(
          'http://127.0.0.1:${upstream.port}/v', const {});
      final (status, bytes, _) = await _get(url, range: 'bytes=0-9999');
      expect(status, 206);
      expect(bytes, payload.sublist(0, 10000));
      await upstream.close(force: true);
    });

    test('HEAD returns length without body', () async {
      final upstream = await _boundedOnlyServer(payload);
      final proxy = BoundedRangeProxy(chunkBytes: 16384, firstChunkBytes: 4096);
      final url = await proxy.register(
          'http://127.0.0.1:${upstream.port}/v', const {});
      final (status, bytes, headers) = await _get(url, method: 'HEAD');
      expect(status, 200);
      expect(bytes, isEmpty);
      expect(headers.contentLength, payload.length);
      await upstream.close(force: true);
    });
  });

  group('youtube resolver stability', () {
    test('visitorData unescapes JSON escapes', () {
      expect(extractVisitorData(r'{"visitorData":"Cgtabc\u003d\u003d"}'),
          'Cgtabc==');
    });
    test('player request fingerprint shape', () {
      final client = youtubeClientProfiles.first;
      final req = buildYoutubePlayerRequest(client, 'dQw4w9WgXcQ', 'VD');
      expect(req.headers['X-Youtube-Client-Name'], client.clientId);
      expect(req.headers['Referer'],
          'https://www.youtube.com/watch?v=dQw4w9WgXcQ');
      expect(req.headers.containsKey('Sec-Fetch-Mode'), isFalse);
      final ctx = (req.body['context'] as Map)['client'] as Map;
      expect(ctx['gl'], 'US');
      expect(ctx['visitorData'], 'VD');
      expect(req.body['playbackContext'], isNotNull);
      expect(req.body['contentCheckOk'], isTrue);
      expect(req.body['racyCheckOk'], isTrue);
    });
    test('bot check classification', () {
      expect(isYoutubeBotCheck("Sign in to confirm you're not a bot"), isTrue);
      expect(isYoutubeBotCheck('This video is unavailable'), isFalse);
      expect(isYoutubeBotCheck(null), isFalse);
    });
    test('HLS response keeps muxed as fallback, pair primary', () {
      final json = jsonDecode(jsonEncode({
        'playabilityStatus': {'status': 'OK'},
        'videoDetails': {'title': 'T', 'isLiveContent': false},
        'streamingData': {
          'hlsManifestUrl':
              'https://manifest.googlevideo.com/api/manifest/hls/x',
          'formats': [
            {
              'url': 'https://rr.googlevideo.com/muxed',
              'mimeType': 'video/mp4; codecs="avc1.64001F, mp4a.40.2"',
              'height': 720,
              'qualityLabel': '720p',
            }
          ],
          'adaptiveFormats': [
            {
              'url': 'https://rr.googlevideo.com/video',
              'mimeType': 'video/mp4; codecs="avc1.640028"',
              'height': 1080,
              'qualityLabel': '1080p',
            },
            {
              'url': 'https://rr.googlevideo.com/audio',
              'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
              'bitrate': 128000,
            },
          ],
        },
      })) as Map<String, dynamic>;
      final outcome = tryParseYoutubePlayerResponse(json);
      expect(outcome.stream, isNotNull);
      expect(outcome.stream!.isPair, isTrue);
      expect(outcome.stream!.fallbackUrl,
          'https://rr.googlevideo.com/muxed');
    });
  });
}
