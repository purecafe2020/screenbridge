import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/stream_download.dart';

void main() {
group('isPlaylistUrl', () {
test('m3u8（含查询串）是播放列表', () {
expect(StreamDownloader.isPlaylistUrl('https://x.com/a/b.m3u8?token=1'),
isTrue);
expect(StreamDownloader.isPlaylistUrl('https://x.com/a/B.M3U8'), isTrue);
});
test('媒体文件不是播放列表', () {
expect(StreamDownloader.isPlaylistUrl('https://x.com/v.mp4'), isFalse);
expect(StreamDownloader.isPlaylistUrl('https://x.com/a.m3u8.mp4'),
isFalse);
});
});

group('fileNameFor / sanitizeFileName', () {
test('标题清洗非法字符，后缀取自直链', () {
const c = StreamChannel(
name: ' A/B: 第*一?集',
url: 'https://cdn.example.com/x/y.mp4?sig=1',
);
final name = StreamDownloader.fileNameFor(c);
expect(name.endsWith('.mp4'), isTrue);
expect(name.contains('/'), isFalse);
expect(name.contains(':'), isFalse);
expect(name.contains('*'), isFalse);
});
test('无后缀默认 mp4；空标题用 stream', () {
expect(
StreamDownloader.fileNameFor(
const StreamChannel(name: '新闻', url: 'https://x.com/play?id=3'),
),
'新闻.mp4',
);
expect(
StreamDownloader.fileNameFor(
const StreamChannel(name: ' ', url: 'https://x.com/v.mkv'),
),
'stream.mkv',
);
});
test('超长标题截断到 80 字', () {
expect(StreamDownloader.sanitizeFileName('长' * 100).length, 80);
});
});

group('downloadFile（本地服务器）', () {
late HttpServer server;
late Directory dir;
var lastReferer = '';

setUp(() async {
dir = await Directory.systemTemp.createTemp('sb_dl_test_');
server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
server.listen((req) {
lastReferer = req.headers.value('referer')?? '';
if (req.uri.path == '/ok') {
final body = List<int>.generate(5000, (i) => i % 251);
req.response
..statusCode = 200
..contentLength = body.length
..add(body);
} else {
req.response.statusCode = 404;
}
req.response.close();
});
});

tearDown(() async {
await server.close(force: true);
await dir.delete(recursive: true);
});

test('完整下载：内容一致、进度回调、播放头透传', () async {
final progresses = <int>[];
final file = await StreamDownloader.downloadFile(
url: 'http://${server.address.host}:${server.port}/ok',
headers: const {'Referer': 'https://www.bilibili.com'},
dir: dir,
fileName: 'a.mp4',
client: http.Client(),
onProgress: (r, t) {
expect(t, 5000);
progresses.add(r);
},
);
final bytes = await file.readAsBytes();
expect(bytes.length, 5000);
expect(bytes[123], 123 % 251);
expect(progresses.last, 5000);
expect(lastReferer, 'https://www.bilibili.com');
});

test('HTTP 404：抛错且不留残缺文件', () async {
await expectLater(
StreamDownloader.downloadFile(
url: 'http://${server.address.host}:${server.port}/missing',
dir: dir,
fileName: 'b.mp4',
client: http.Client(),
),
throwsA(isA<StreamSourceException>()),
);
expect(File('${dir.path}/b.mp4').existsSync(), isFalse);
});
});

group('DownloadGuard 安全限制判定', () {
  test('未确认过：下载前需要合规确认', () {
    expect(DownloadGuard.needsConsent(false), isTrue);
  });
  test('已确认：不再打扰', () {
    expect(DownloadGuard.needsConsent(true), isFalse);
  });
});
}
