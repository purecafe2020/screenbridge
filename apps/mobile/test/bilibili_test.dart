import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/bilibili_resolver.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';

void main() {
group('WbiSigner', () {
test('mixin key matches the published WBI test vector', () {
// bilibili-API-collect 公开规范的示例密钥对
final mixin = WbiSigner.mixinKey(
'7cd084941338484aae1ad9425b84077c',
'4932caff0ff746eab6f01bf08b70ac45',
);
expect(mixin, 'ea1db124af3c7062474693fa704f4ff8');
});

test('keyFromUrl extracts the file stem', () {
expect(
WbiSigner.keyFromUrl(
'https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png'),
'7cd084941338484aae1ad9425b84077c',
);
});

test('sign produces the expected w_rid for fixed params and wts', () {
final signed = WbiSigner.sign(
{
'bvid': 'BV1GJ411x7h7',
'cid': 137649199,
'qn': 80,
'fnval': 1,
'fnver': 0,
'fourk': 1,
},
'ea1db124af3c7062474693fa704f4ff8',
wtsSeconds: 1700000000,
);
expect(signed['w_rid'], 'a9d75d644dc0e006d644dbe0c0555913');
expect(signed['wts'], '1700000000');
});
});

group('extractBvid', () {
test('from a full video URL', () {
expect(
extractBvid('https://www.bilibili.com/video/BV1GJ411x7h7/?spm=1'),
'BV1GJ411x7h7',
);
});

test('from share text', () {
expect(extractBvid(' https://b23.tv/xxxx BV1GJ411x7h7 好看'),
'BV1GJ411x7h7');
});

test('null when absent', () {
expect(extractBvid('https://example.com/video/123'), isNull);
});
});

group('parseBiliView', () {
test('multi-page view parses title and pages', () {
final view = parseBiliView({
'code': 0,
'data': {
'title': '测试视频',
'cid': 111,
'pages': [
{'cid': 111, 'part': '第一集'},
{'cid': 222, 'part': '第二集'},
],
},
});
expect(view.title, '测试视频');
expect(view.pages.length, 2);
expect(view.pages[1].cid, 222);
expect(view.pages[1].part, '第二集');
});

test('deleted video throws an honest error', () {
expect(
() => parseBiliView({'code': -404, 'data': {}}),
throwsA(isA<StreamSourceException>()),
);
});
});

group('parseBiliPlayUrl', () {
test('durl url is returned', () {
final url = parseBiliPlayUrl({
'code': 0,
'data': {
'durl': [
{'url': 'https://upos.example.com/video.mp4', 'size': 12345},
],
},
});
expect(url, 'https://upos.example.com/video.mp4');
});

test('dash-only response throws instead of faking a stream', () {
expect(
() => parseBiliPlayUrl({
'code': 0,
'data': {
'dash': {'video': [], 'audio': []},
},
}),
throwsA(isA<StreamSourceException>()),
);
});
});

group('BilibiliResolver.canHandle', () {
const r = BilibiliResolver();
test('claims bilibili and b23 links and bare BV ids', () {
expect(r.canHandle('https://www.bilibili.com/video/BV1GJ411x7h7'), isTrue);
expect(r.canHandle('https://b23.tv/abcd'), isTrue);
expect(r.canHandle('BV1GJ411x7h7'), isTrue);
});
test('ignores unrelated links', () {
expect(r.canHandle('https://example.com/list.m3u8'), isFalse);
});
});
}
