import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/l10n.dart';
import 'package:screenbridge_mobile/core/live_room_guide.dart';

void main() {
group('直播间指南条目', () {
test('七个常用平台齐全，步骤与示例非空', () {
expect(liveRoomGuideEntries.map((e) => e.id),
['youtube', 'bilibili', 'douyin', 'kuaishou', 'twitch', 'tiktok', 'x']);
for (final e in liveRoomGuideEntries) {
expect(e.example, contains('.'), reason: e.id);
expect(e.steps.length, greaterThanOrEqualTo(2), reason: e.id);
}
});

test('全部文案有英文词条（en 环境不回退中文）', () {
S.lang = 'en';
addTearDown(() => S.lang = 'zh');
for (final e in liveRoomGuideEntries) {
expect(S.tr(e.name), isNot(e.name), reason: e.id);
for (final s in e.steps) {
expect(S.tr(s), isNot(s), reason: '${e.id}: $s');
}
if (e.note!= null) {
expect(S.tr(e.note!), isNot(e.note), reason: e.id);
}
}
});
});

group('粘贴检测 detectLiveRoomPaste', () {
test('各平台直播间地址认出平台', () {
final cases = <String, String>{
'https://www.youtube.com/live/HfgIFGbdGJ0?si=abc': 'youtube',
'https://live.bilibili.com/12345': 'bilibili',
'https://live.douyin.com/123456': 'douyin',
'https://live.kuaishou.com/u/abc': 'kuaishou',
'https://www.twitch.tv/somechannel': 'twitch',
'https://www.tiktok.com/@abc/live': 'tiktok',
'https://x.com/i/broadcasts/123': 'x',
};
cases.forEach((url, id) {
final r = detectLiveRoomPaste(url);
expect(r.kind, LiveRoomDetectKind.liveRoom, reason: url);
expect(r.entry?.id, id, reason: url);
expect(r.url, url, reason: url);
});
});

test('整段分享文案先截网址再检测', () {
final r = detectLiveRoomPaste(
'https://live.douyin.com/123456 复制打开抖音，看看直播');
expect(r.kind, LiveRoomDetectKind.liveRoom);
expect(r.entry?.id, 'douyin');
expect(r.url, 'https://live.douyin.com/123456');
});

test('平台点播/主页/短链判 platformOther，不冒充直播间', () {
for (final url in [
'https://www.youtube.com/watch?v=abc',
'https://www.bilibili.com/video/BV1GJ411x7h7',
'https://b23.tv/abc123',
'https://www.twitch.tv/videos/123',
'https://x.com/someuser/status/123',
]) {
final r = detectLiveRoomPaste(url);
expect(r.kind, LiveRoomDetectKind.platformOther, reason: url);
expect(r.entry, isNotNull, reason: url);
}
});

test('直链/播单/未知站点判 unknown', () {
for (final url in [
'https://example.com/live.m3u8',
'https://example.com/playlist.m3u',
'not a url',
]) {
final r = detectLiveRoomPaste(url);
expect(r.kind, LiveRoomDetectKind.unknown, reason: url);
expect(r.entry, isNull, reason: url);
}
});
});
}
