import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/stream_download.dart';

import 'merged_playback_test.dart' as mp;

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

group('routeFor 下载路由', () {
test('单文件直下，HLS 点播双路合流，直播引导录像', () {
expect(StreamDownloader.routeFor('https://video.twimg.com/x/v.mp4'),
DownloadRoute.directFile);
expect(
StreamDownloader.routeFor('https://video.twimg.com/x/pl.m3u8'),
DownloadRoute.hlsVod);
expect(
StreamDownloader.routeFor('https://video.twimg.com/x/pl.m3u8',
hlsIsLive: false),
DownloadRoute.hlsVod);
expect(
StreamDownloader.routeFor('https://cdn.example.com/live.m3u8',
hlsIsLive: true),
DownloadRoute.liveRecordGuide);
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

group('DownloadQuota 每日量上限（纯逻辑）', () {
  test('跨日自动清零，同日保持', () {
    const s = QuotaState(day: '2026-12-08', count: 20, bytes: 999);
    final rolled = s.rolled('2026-12-09');
    expect(rolled.count, 0);
    expect(rolled.bytes, 0);
    expect(rolled.day, '2026-12-09');
    expect(s.rolled('2026-12-08').count, 20);
  });
  test('文件数到顶即用完', () {
    const s = QuotaState(
        day: '2026-12-09', count: DownloadQuota.dailyMaxFiles, bytes: 0);
    expect(s.exhausted, isTrue);
    const s2 = QuotaState(
        day: '2026-12-09', count: DownloadQuota.dailyMaxFiles - 1, bytes: 0);
    expect(s2.exhausted, isFalse);
  });
  test('总字节到顶即用完', () {
    const s = QuotaState(
        day: '2026-12-09', count: 0, bytes: DownloadQuota.dailyMaxBytes);
    expect(s.exhausted, isTrue);
  });
  test('记账：计数与字节累加，跨日先清零', () {
    const s = QuotaState(day: '2026-12-09', count: 1, bytes: 100);
    final s2 = s.afterDownload('2026-12-09', 50);
    expect(s2.count, 2);
    expect(s2.bytes, 150);
    final s3 = s.afterDownload('2026-12-10', 50);
    expect(s3.count, 1);
    expect(s3.bytes, 50);
  });
  test('编解码往返；坏数据回落空状态', () {
    const s = QuotaState(day: '2026-12-09', count: 3, bytes: 42);
    final back = QuotaState.decode(s.encode());
    expect(back.day, '2026-12-09');
    expect(back.count, 3);
    expect(back.bytes, 42);
    expect(QuotaState.decode('garbage').count, 0);
  });
});

group('合流下载进度映射', () {
test('画面 0-70%、声音 70-95%、合并 95-100% 单调', () {
expect(mergedDownloadProgress('download-video', 0), 0);
expect(mergedDownloadProgress('download-video', 1), closeTo(0.7, 1e-9));
expect(mergedDownloadProgress('download-audio', 0), closeTo(0.7, 1e-9));
expect(mergedDownloadProgress('download-audio', 1), closeTo(0.95, 1e-9));
expect(mergedDownloadProgress('merge', null), closeTo(0.95, 1e-9));
expect(mergedDownloadProgress('merge', 1), closeTo(1.0, 1e-9));
});
});

group('合流双轨下载合并', () {
test('双轨下载合并为带声音 FLV 落下载目录，进度到 100%', () async {
final dir = await Directory.systemTemp.createTemp('merged-dl');
addTearDown(() => dir.delete(recursive: true));
final bytes = mp.buildSyntheticMp4();
final client = MockClient((req) async => http.Response.bytes(bytes, 200));
final stages = <String>[];
final file = await StreamDownloader.downloadMergedPair(
channel: const StreamChannel(
name: '测试合流',
url: 'https://e/v.mp4',
audioUrl: 'https://e/a.m4a',
),
dir: dir,
client: client,
cacheDirOverride: dir,
onProgress: (stage, value) => stages.add('$stage:$value'),
);
expect(file.path, endsWith('.flv'));
final out = await file.readAsBytes();
expect(out.sublist(0, 3), [0x46, 0x4C, 0x56]); // FLV 头
expect(stages.last, 'merge:1.0');
});
test('声音轨 403 如实失败，不产出无声文件', () async {
final dir = await Directory.systemTemp.createTemp('merged-dl');
addTearDown(() => dir.delete(recursive: true));
final bytes = mp.buildSyntheticMp4();
final client = MockClient((req) async =>
req.url.path == '/v.mp4'
? http.Response.bytes(bytes, 200)
: http.Response('no', 403));
await expectLater(
StreamDownloader.downloadMergedPair(
channel: const StreamChannel(
name: '测试合流',
url: 'https://e/v.mp4',
audioUrl: 'https://e/a.m4a',
),
dir: dir,
client: client,
cacheDirOverride: dir,
),
throwsA(anything),
);
expect(dir.listSync().where((f) => f.path.endsWith('.flv')), isEmpty);
});
});
}
