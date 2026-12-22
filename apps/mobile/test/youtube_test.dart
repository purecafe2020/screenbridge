import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/stream_resolver.dart';
import 'package:screenbridge_mobile/core/youtube_resolver.dart';

void main() {
group('extractYoutubeVideoId', () {
test('from a watch URL with extra params', () {
expect(
extractYoutubeVideoId(
'https://www.youtube.com/watch?v=zSKxseO-hto&list=PL123&t=42s'),
'zSKxseO-hto',
);
});

test('from a youtu.be short link', () {
expect(
extractYoutubeVideoId('https://youtu.be/zSKxseO-hto?si=zFBcHL-Y6EIQRMyL'),
'zSKxseO-hto',
);
});

test('from shorts / live / embed paths', () {
expect(
extractYoutubeVideoId(
'https://www.youtube.com/shorts/zSKxseO-hto'),
'zSKxseO-hto',
);
expect(
extractYoutubeVideoId(
'https://www.youtube.com/live/zSKxseO-hto?feature=share'),
'zSKxseO-hto',
);
expect(
extractYoutubeVideoId(
'https://www.youtube.com/embed/zSKxseO-hto'),
'zSKxseO-hto',
);
});

test('from music.youtube.com and a bare id', () {
expect(
extractYoutubeVideoId(
'https://music.youtube.com/watch?v=zSKxseO-hto'),
'zSKxseO-hto',
);
expect(extractYoutubeVideoId('zSKxseO-hto'), 'zSKxseO-hto');
});

test('from share text containing a link', () {
expect(
extractYoutubeVideoId('好看，分享给你 https://youtu.be/zSKxseO-hto'),
'zSKxseO-hto',
);
});

test('null when absent or malformed', () {
expect(extractYoutubeVideoId('https://example.com/video/123'), isNull);
expect(
extractYoutubeVideoId('https://www.youtube.com/watch?v=too-short'),
isNull);
expect(extractYoutubeVideoId(''), isNull);
});
});

group('channel live url', () {
test('@handle/live 与 channel/c/user 形态识别', () {
expect(isYoutubeChannelLiveUrl('https://www.youtube.com/@LofiGirl/live'), isTrue);
expect(isYoutubeChannelLiveUrl('https://www.youtube.com/channel/UC123/live'), isTrue);
expect(isYoutubeChannelLiveUrl('https://www.youtube.com/c/name/live'), isTrue);
expect(isYoutubeChannelLiveUrl('https://www.youtube.com/@LofiGirl'), isFalse);
expect(isYoutubeChannelLiveUrl('https://www.youtube.com/live/zSKxseO-hto'), isFalse);
expect(isYoutubeChannelLiveUrl('https://example.com/@x/live'), isFalse);
});
test('只认 canonical/og:url，不取推荐位 videoId', () {
expect(
extractYoutubeChannelLiveVideoId(
'<link rel="canonical" href="https://www.youtube.com/watch?v=4t4AQ15yj1M">'
'"videoId":"aaaaaaaaaaa"'),
'4t4AQ15yj1M');
expect(extractYoutubeChannelLiveVideoId('"videoId":"aaaaaaaaaaa"'), isNull);
});
});

group('channel live pre-check（未直播不刷客户端）', () {
test('预告页：主视频同段 isUpcoming 被识别为明确预告', () {
final c = parseYoutubeChannelLiveCheck(
'<link rel="canonical" href="https://www.youtube.com/watch?v=0r04z-2-MKc">'
'<title>現場直播 - YouTube</title>'
'"videoId":"0r04z-2-MKc","isLiveNow":false,"isUpcoming":true');
expect(c.videoId, '0r04z-2-MKc');
expect(c.isLiveNow, isFalse);
expect(c.isUpcoming, isTrue);
expect(c.definitelyUpcoming, isTrue);
expect(c.title, '現場直播');
});
test('canonical=undefined 的 24h 直播页取页内主 videoId 不误拦', () {
// 東森/TVBS/中天实测形态（2026-12-22）：canonical 为
// undefined，ID 与 isLive 只在页内 JSON。
final c = parseYoutubeChannelLiveCheck(
'<link rel="canonical" href="undefined">'
'"videoId":"aaaaaaaaaaa","isLive":true');
expect(c.videoId, 'aaaaaaaaaaa');
expect(c.isLiveNow, isTrue);
expect(c.definitelyUpcoming, isFalse);
});
test('推荐位预告标记不串扰主直播', () {
final filler = 'x' * 2000;
final c = parseYoutubeChannelLiveCheck(
'<link rel="canonical" href="https://www.youtube.com/watch?v=aaaaaaaaaaa">'
'"videoId":"aaaaaaaaaaa","isLiveNow":true'
'$filler"videoId":"bbbbbbbbbbb","isUpcoming":true');
expect(c.videoId, 'aaaaaaaaaaa');
expect(c.isLiveNow, isTrue);
expect(c.isUpcoming, isFalse);
expect(c.definitelyUpcoming, isFalse);
});
test('无 ID 无标记不冒充未直播', () {
final c = parseYoutubeChannelLiveCheck('<html>hi</html>');
expect(c.videoId, isNull);
expect(c.definitelyUpcoming, isFalse);
});
test('正在直播与无标记 24h 页不误拦', () {
final live = parseYoutubeChannelLiveCheck(
'<link rel="canonical" href="https://www.youtube.com/watch?v=aaaaaaaaaaa">'
'"videoId":"aaaaaaaaaaa","isLiveNow":true');
expect(live.isLiveNow, isTrue);
expect(live.isUpcoming, isFalse);
final bare = parseYoutubeChannelLiveCheck(
'<link rel="canonical" href="https://www.youtube.com/watch?v=aaaaaaaaaaa">');
expect(bare.isLiveNow, isNull);
expect(bare.isUpcoming, isFalse);
});
test('未直播提示带直播列表与最近视频入口', () {
final m = youtubeNotLiveMessage('https://www.youtube.com/@RTHK/live',
upcomingTitle: '現場直播');
expect(m, contains('当前未直播'));
expect(m, contains('https://www.youtube.com/@RTHK/streams'));
expect(m, contains('https://www.youtube.com/@RTHK/videos'));
});
test('player 预告 reason 分类 notLive，不报解析失败', () {
final o = tryParseYoutubePlayerResponse({
'playabilityStatus': {
'status': 'LIVE_STREAM_OFFLINE',
'reason': 'This live event will begin in a few moments.'
}
});
expect(o.failureKind, YoutubeFailureKind.notLive);
expect(o.failureMessage, contains('当前未直播'));
expect(isYoutubeLiveNotStarted('This live event will begin soon'), isTrue);
expect(isYoutubeLiveNotStarted('Video unavailable'), isFalse);
});
});

group('channel live candidate validation（不播错频道）', () {
test('候选收集：canonical 在前、标记去重、无标记不收', () {
final c = parseYoutubeChannelLiveCheck(
'<link rel="canonical" href="undefined">'
'"videoId":"aaaaaaaaaaa","isLive":true'
'"videoId":"bbbbbbbbbbb","isLive":true'
'"videoId":"aaaaaaaaaaa","isLive":true'
'"videoId":"ccccccccccc"');
expect(c.canonicalVideoId, isNull);
expect(c.candidateIds, ['aaaaaaaaaaa', 'bbbbbbbbbbb']);
final withCanonical = parseYoutubeChannelLiveCheck(
'<link rel="canonical" href="https://www.youtube.com/watch?v=ddddddddddd">'
'"videoId":"aaaaaaaaaaa","isLive":true');
expect(withCanonical.canonicalVideoId, 'ddddddddddd');
expect(withCanonical.candidateIds.first, 'ddddddddddd');
});
test('player 校验：本频道直播/别家/预告/点播/校验不了', () {
Map<String, dynamic> resp(String channelId, String status,
{bool liveStreamability = false, bool offlineSlate = false}) =>
{
'playabilityStatus': {
'status': status,
if (liveStreamability)
'liveStreamability': {
'liveStreamabilityRenderer': {
'videoId': 'aaaaaaaaaaa',
if (offlineSlate) 'offlineSlate': {},
}
},
},
'videoDetails': {'channelId': channelId, 'author': 'x'},
};
const own = 'UC5nwNW4KdC0SzrhF9BXEYOQ';
expect(
youtubeLiveCandidateVerdict(
resp(own, 'OK', liveStreamability: true), own),
YoutubeLiveCandidateVerdict.live);
// TVBS 页取到東森直播的形态：别家 channelId 必须跳过
expect(
youtubeLiveCandidateVerdict(
resp('UCR3asjvr_WAaxwJYEDV_Bfw', 'OK', liveStreamability: true),
own),
YoutubeLiveCandidateVerdict.wrongChannel);
expect(
youtubeLiveCandidateVerdict(
resp(own, 'LIVE_STREAM_OFFLINE',
liveStreamability: true, offlineSlate: true),
own),
YoutubeLiveCandidateVerdict.ownNotLive);
expect(youtubeLiveCandidateVerdict(resp(own, 'OK'), own),
YoutubeLiveCandidateVerdict.ownNotLiveContent);
expect(
youtubeLiveCandidateVerdict(
{'playabilityStatus': {'status': 'LOGIN_REQUIRED'}}, own),
YoutubeLiveCandidateVerdict.inconclusive);
});
test('resolve_url 解析：browseId 与 legacy 重定向', () {
final a = parseYoutubeResolveUrlResponse({
'endpoint': {
'browseEndpoint': {'browseId': 'UC5nwNW4KdC0SzrhF9BXEYOQ'}
}
});
expect(a.channelId, 'UC5nwNW4KdC0SzrhF9BXEYOQ');
final b = parseYoutubeResolveUrlResponse({
'endpoint': {
'urlEndpoint': {'url': 'https://www.youtube.com/newsebc'}
}
});
expect(b.channelId, isNull);
expect(b.redirectUrl, 'https://www.youtube.com/newsebc');
});
test('browse 直播候选：只收 watching/LIVE 的 11 位条目', () {
final ids = parseYoutubeBrowseLiveCandidateIds({
'contents': [
{
'lockupViewModel': {
'contentId': 'aaaaaaaaaaa',
'metadata': '1.2K watching'
}
},
{
'lockupViewModel': {'contentId': 'bbbbbbbbbbb', 'metadata': '3 days ago'}
},
{
'lockupViewModel': {
'contentId': 'PLuwJy35eAVaKatJihkQPmFSzWNia1oY8J',
'metadata': 'watching'
}
},
{
'lockupViewModel': {
'contentId': 'aaaaaaaaaaa',
'metadata': 'watching'
}
},
]
});
expect(ids, ['aaaaaaaaaaa']);
});
});

group('parseYoutubePlayerResponse', () {
test('picks the best muxed mp4 stream (720p) and skips ciphered ones',
() {
final stream = parseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {
'title': '测试视频',
'author': '测试频道',
'lengthSeconds': '303',
'isLiveContent': false,
},
'streamingData': {
'formats': [
{
'itag': 247,
'mimeType': 'video/webm; codecs="vp9"',
'height': 720,
'qualityLabel': '720p',
'url': 'https://example.com/720p.webm',
},
{
'itag': 22,
'mimeType': 'video/mp4; codecs="avc1.64001F, mp4a.40.2"',
'height': 720,
'qualityLabel': '720p',
'url': 'https://example.com/720p.mp4',
},
{
'itag': 18,
'mimeType': 'video/mp4; codecs="avc1.42001E, mp4a.40.2"',
'height': 360,
'qualityLabel': '360p',
'url': 'https://example.com/360p.mp4',
},
{
// 只有 signatureCipher 的不解密、不取
'itag': 133,
'mimeType': 'video/mp4; codecs="avc1.4D4015"',
'height': 240,
'qualityLabel': '240p',
'signatureCipher': 's=abc&url=https%3A%2F%2Fexample.com%2F240p.mp4',
},
],
},
});
expect(stream.title, '测试视频');
expect(stream.url, 'https://example.com/720p.mp4');
expect(stream.qualityLabel, '720p');
});

test('real WEB-client shape for 告五人《好不容易》: no muxed url -> honest error',
() {
// 2026-12-09 从 www.youtube.com/watch?v=zSKxseO-hto 实取的
// ytInitialPlayerResponse 结构（仅保留解析相关字段）：WEB 端只给
// 分离流，且 adaptiveFormats 既无 url 也无 signatureCipher
// （走 serverAbrStreamingUrl），所以 v1 必须如实报错而不是硬拼。
expect(
() => parseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {
'title': '告五人《好不容易》爱是想触碰又缩回的手｜2023腾讯音乐娱乐盛典TMEA｜腾讯音乐云频道',
'author': '腾讯音乐发行',
'lengthSeconds': '303',
'isLiveContent': false,
},
'streamingData': {
'formats': [],
'adaptiveFormats': [
{
'itag': 137,
'mimeType': 'video/mp4; codecs="avc1.640028"',
'bitrate': 5041828,
'width': 1920,
'height': 1080,
'qualityLabel': '1080p',
'contentLength': '139602604',
},
{
'itag': 140,
'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
'bitrate': 130734,
'audioQuality': 'AUDIO_QUALITY_MEDIUM',
'contentLength': '4899898',
},
],
'expiresInSeconds': '21540',
},
}),
throwsA(isA<StreamSourceException>()),
);
});

test('LOGIN_REQUIRED throws the access-control message', () {
expect(
() => parseYoutubePlayerResponse({
'playabilityStatus': {
'status': 'LOGIN_REQUIRED',
'reason': 'Sign in to confirm your age',
},
'videoDetails': {'title': '受限视频', 'isLiveContent': false},
}),
throwsA(predicate((e) =>
e is StreamSourceException &&
e.message.contains('年龄验证'))),
);
});

test('unplayable video surfaces YouTube reason', () {
expect(
() => parseYoutubePlayerResponse({
'playabilityStatus': {
'status': 'ERROR',
'reason': 'Video unavailable',
},
'videoDetails': {'title': '', 'isLiveContent': false},
}),
throwsA(predicate((e) =>
e is StreamSourceException &&
e.message.contains('Video unavailable'))),
);
});

test('live stream throws instead of faking a stream', () {
expect(
() => parseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {'title': '直播中', 'isLiveContent': true},
'streamingData': {'formats': []},
}),
throwsA(predicate((e) =>
e is StreamSourceException && e.message.contains('直播'))),
);
});

test('missing streamingData throws instead of returning nothing', () {
expect(
() => parseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {'title': '无流视频', 'isLiveContent': false},
}),
throwsA(isA<StreamSourceException>()),
);
});
});

group('YoutubeResolver.canHandle and detect priority', () {
const r = YoutubeResolver();
test('claims youtube watch / short / music links and bare ids', () {
expect(r.canHandle('https://www.youtube.com/watch?v=zSKxseO-hto'),
isTrue);
expect(r.canHandle('https://youtu.be/zSKxseO-hto'), isTrue);
expect(
r.canHandle('https://www.youtube.com/shorts/zSKxseO-hto'), isTrue);
expect(
r.canHandle('https://music.youtube.com/watch?v=zSKxseO-hto'),
isTrue);
expect(r.canHandle('zSKxseO-hto'), isTrue);
});

test('ignores unrelated links', () {
expect(r.canHandle('https://www.bilibili.com/video/BV1GJ411x7h7'),
isFalse);
expect(r.canHandle('https://example.com/list.m3u8'), isFalse);
});

test('detect routes a YouTube link to the in-app resolver, not remote',
() {
expect(
StreamResolvers.detect('https://www.youtube.com/watch?v=zSKxseO-hto'),
isA<YoutubeResolver>(),
);
});
});

group('multi-client outcome classification', () {
test('no muxed but adaptive pair with urls -> merged A/V stream', () {
final outcome = tryParseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {'title': 'x', 'isLiveContent': false},
'streamingData': {
'formats': [],
'adaptiveFormats': [
{'mimeType': 'video/mp4; codecs="avc1.640028"', 'height': 1080, 'qualityLabel': '1080p', 'url': 'https://e/v.mp4'},
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'url': 'https://e/a.m4a'},
],
},
});
expect(outcome.failureKind, isNull);
expect(outcome.stream!.isPair, isTrue);
expect(outcome.stream!.url, 'https://e/v.mp4');
expect(outcome.stream!.audioUrl, 'https://e/a.m4a');
expect(outcome.stream!.height, 1080);
expect(outcome.stream!.qualityLabel, contains('1080p'));
});

test('adaptive formats without urls (ciphered) -> noMuxed, no deciphering',
() {
final outcome = tryParseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {'title': 'x', 'isLiveContent': false},
'streamingData': {
'formats': [],
'adaptiveFormats': [
{'mimeType': 'video/mp4; codecs="avc1.640028"', 'height': 1080, 'signatureCipher': 's=abc&url=https%3A%2F%2Fe%2Fv.mp4'},
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'signatureCipher': 's=def&url=https%3A%2F%2Fe%2Fa.m4a'},
],
},
});
expect(outcome.stream, isNull);
expect(outcome.failureKind, YoutubeFailureKind.noMuxed);
});

test('adaptive pair missing audio side -> noMuxed', () {
final outcome = tryParseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {'title': 'x', 'isLiveContent': false},
'streamingData': {
'formats': [],
'adaptiveFormats': [
{'mimeType': 'video/mp4; codecs="avc1.640028"', 'height': 720, 'url': 'https://e/v.mp4'},
],
},
});
expect(outcome.failureKind, YoutubeFailureKind.noMuxed);
});

test('video-only entry inside formats is not taken as muxed', () {
final outcome = tryParseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {'title': 'x', 'isLiveContent': false},
'streamingData': {
'formats': [
{'mimeType': 'video/mp4; codecs="avc1.640028"', 'height': 720, 'url': 'https://e/vonly.mp4'},
],
},
});
expect(outcome.failureKind, YoutubeFailureKind.noMuxed);
});

test('only >720p muxed available -> still plays (lowest above cap)', () {
final stream = parseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {'title': 'x', 'isLiveContent': false},
'streamingData': {
'formats': [
{'mimeType': 'video/mp4; codecs="avc1.640028, mp4a.40.2"', 'height': 1080, 'qualityLabel': '1080p', 'url': 'https://e/1080.mp4'},
{'mimeType': 'video/mp4; codecs="avc1.640028, mp4a.40.2"', 'height': 1440, 'qualityLabel': '1440p', 'url': 'https://e/1440.mp4'},
],
},
});
expect(stream.url, 'https://e/1080.mp4');
expect(stream.height, 1080);
});

test('live with hlsManifestUrl returns the HLS stream', () {
final stream = parseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {'title': '直播', 'isLiveContent': true},
'streamingData': {'hlsManifestUrl': 'https://e/live.m3u8'},
});
expect(stream.url, 'https://e/live.m3u8');
});

test('login required and unavailable classify distinctly', () {
expect(
tryParseYoutubePlayerResponse({
'playabilityStatus': {'status': 'LOGIN_REQUIRED'},
}).failureKind,
YoutubeFailureKind.loginRequired);
expect(
tryParseYoutubePlayerResponse({
'playabilityStatus': {'status': 'ERROR', 'reason': 'Video unavailable'},
}).failureKind,
YoutubeFailureKind.unavailable);
// 机器人检查独立分类（熔断按分类不按中文文案子串，
// 英文界面同样生效）；年龄验证不能误判为机器人检查。
expect(
tryParseYoutubePlayerResponse({
'playabilityStatus': {
'status': 'LOGIN_REQUIRED',
'reason': "Sign in to confirm you're not a bot"
},
}).failureKind,
YoutubeFailureKind.botCheck);
expect(
tryParseYoutubePlayerResponse({
'playabilityStatus': {
'status': 'LOGIN_REQUIRED',
'reason': 'Sign in to confirm your age'
},
}).failureKind,
YoutubeFailureKind.loginRequired);
});

test('client user agent travels with muxed and pair streams', () {
final muxed = parseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {'title': 'x', 'isLiveContent': false},
'streamingData': {
'formats': [
{'mimeType': 'video/mp4; codecs="avc1.640028, mp4a.40.2"', 'height': 720, 'qualityLabel': '720p', 'url': 'https://e/720.mp4'},
],
},
}, userAgent: 'client-ua');
expect(muxed.userAgent, 'client-ua');
final pair = selectAdaptivePair({
'adaptiveFormats': [
{'mimeType': 'video/mp4; codecs="avc1.640028"', 'height': 1080, 'qualityLabel': '1080p', 'url': 'https://e/v.mp4'},
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'bitrate': 128000, 'url': 'https://e/a.m4a'},
],
}, 'x', userAgent: 'vr-ua');
expect(pair?.userAgent, 'vr-ua');
expect(pair?.isPair, isTrue);
});

test('client profiles cover the no-PO-token fallbacks in order', () {
// VISIONOS 首选（无 n 限速、地址认 open-ended 请求）；
// ANDROID_VR 垫底（地址只认有界 Range，播放器拉流易黑屏缓冲）
expect(youtubeClientProfiles.map((c) => c.clientName).toList(),
['VISIONOS', 'ANDROID', 'IOS', 'TVHTML5', 'MWEB', 'WEB_EMBEDDED_PLAYER', 'ANDROID_VR']);
expect(youtubeClientProfiles.first.clientId, '101');
});

test('VOD adaptive pair preferred over hlsManifestUrl (merge first)', () {
final stream = parseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {'title': 'x', 'isLiveContent': false},
'streamingData': {
'hlsManifestUrl': 'https://e/index.m3u8',
'adaptiveFormats': [
{'mimeType': 'video/mp4; codecs="avc1.640028"', 'height': 1080, 'url': 'https://e/v.mp4'},
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'url': 'https://e/a.m4a'},
],
},
});
// 合流配对首选（下载合并），HLS 清单降为备选：清单在 mpv
// 里 avformat_open 失败是真机实测，旧顺序先黑屏后备选。
expect(stream.url, 'https://e/v.mp4');
expect(stream.audioUrl, 'https://e/a.m4a');
expect(stream.isPair, isTrue);
expect(stream.fallbackUrl, 'https://e/index.m3u8');
expect(stream.fallbackAudioUrl, '');
});

test('capped resolve skips HLS and caps pair height', () {
final stream = parseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {'title': 'x', 'isLiveContent': false},
'streamingData': {
'hlsManifestUrl': 'https://e/index.m3u8',
'adaptiveFormats': [
{'mimeType': 'video/mp4; codecs="avc1.640028"', 'height': 1080, 'url': 'https://e/1080.mp4'},
{'mimeType': 'video/mp4; codecs="avc1.64001f"', 'height': 480, 'url': 'https://e/480.mp4'},
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'url': 'https://e/a.m4a'},
],
},
}, maxHeight: 480);
expect(stream.url, 'https://e/480.mp4');
expect(stream.height, 480);
});
});

group('selectYoutubePlaybackCandidates 候选排序', () {
test('双轨流式：720 配对首选，HLS 名义720 不压过配对', () {
  const hls = YoutubeStream(title: 'x', url: 'https://manifest.googlevideo.com/api/manifest/hls/y', qualityLabel: 'auto', height: 720, userAgent: 'ua');
  const pair = YoutubeStream(title: 'x', url: 'https://e/v.mp4', audioUrl: 'https://e/a.m4a', qualityLabel: '720p', height: 720, userAgent: 'ua');
  const muxed = YoutubeStream(title: 'x', url: 'https://e/m.mp4', qualityLabel: '360p', height: 360, userAgent: 'ua');
  expect(selectYoutubePlaybackCandidates([hls, pair])!.primary, pair);
  expect(selectYoutubePlaybackCandidates([pair, muxed])!.primary, pair);
  expect(selectYoutubePlaybackCandidates([hls])!.primary, hls);
});
test('可下载客户端 720 配对压过 ANDROID 1080 配对（整下 403）', () {
  const vision = YoutubeStream(title: 'x', url: 'https://rr1.googlevideo.com/v', audioUrl: 'https://rr1.googlevideo.com/a', qualityLabel: '720p', height: 720, userAgent: 'ua-v', clientName: 'VISIONOS');
  const android = YoutubeStream(title: 'x', url: 'https://rr2.googlevideo.com/v', audioUrl: 'https://rr2.googlevideo.com/a', qualityLabel: '1080p60', height: 1080, userAgent: 'ua-a', clientName: 'ANDROID');
  expect(selectYoutubePlaybackCandidates([android, vision])!.primary, vision);
  expect(youtubeClientDownloadRank('VISIONOS'),
      lessThan(youtubeClientDownloadRank('ANDROID')));
  expect(youtubeClientDownloadRank('ANDROID_VR'),
      greaterThan(youtubeClientDownloadRank('ANDROID')));
});
});

group('selectAdaptivePair 合流配对选择', () {
Map<String, dynamic> sd(List<Map<String, dynamic>> adaptive) =>
{'adaptiveFormats': adaptive};

test('caps video at 1080p, prefers avc over vp9/av01 at same height', () {
final pair = selectAdaptivePair(sd([
{'mimeType': 'video/webm; codecs="vp9"', 'height': 2160, 'url': 'https://e/2160.webm'},
{'mimeType': 'video/webm; codecs="vp9"', 'height': 1080, 'url': 'https://e/1080vp9.webm'},
{'mimeType': 'video/mp4; codecs="av01.0.08M.08"', 'height': 1080, 'url': 'https://e/1080av1.mp4'},
{'mimeType': 'video/mp4; codecs="avc1.640028"', 'height': 1080, 'url': 'https://e/1080avc.mp4'},
{'mimeType': 'video/mp4; codecs="avc1.64001f"', 'height': 720, 'url': 'https://e/720.mp4'},
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'bitrate': 128000, 'url': 'https://e/a.m4a'},
]), 'x');
expect(pair!.url, 'https://e/1080avc.mp4');
expect(pair.height, 1080);
});

test('only >1080p video -> lowest above cap', () {
final pair = selectAdaptivePair(sd([
{'mimeType': 'video/mp4; codecs="avc1.640033"', 'height': 2160, 'url': 'https://e/2160.mp4'},
{'mimeType': 'video/mp4; codecs="avc1.64002a"', 'height': 1440, 'url': 'https://e/1440.mp4'},
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'url': 'https://e/a.m4a'},
]), 'x');
expect(pair!.url, 'https://e/1440.mp4');
});

test('audio prefers original track, then mp4a, then bitrate', () {
final pair = selectAdaptivePair(sd([
{'mimeType': 'video/mp4; codecs="avc1.640028"', 'height': 720, 'url': 'https://e/v.mp4'},
// AI 配音轨码率更高也不取
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'bitrate': 256000, 'url': 'https://e/dub.m4a', 'audioTrack': {'id': 'zh.1', 'isDefault': false}},
{'mimeType': 'audio/webm; codecs="opus"', 'bitrate': 160000, 'url': 'https://e/a.webm'},
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'bitrate': 128000, 'url': 'https://e/a.m4a'},
]), 'x');
expect(pair!.audioUrl, 'https://e/a.m4a');
});

test('usable avc beats higher vp9 (soft-decode stall guard)', () {
final pair = selectAdaptivePair(sd([
{'mimeType': 'video/webm; codecs="vp9"', 'height': 1080, 'url': 'https://e/1080vp9.webm'},
{'mimeType': 'video/mp4; codecs="avc1.64001f"', 'height': 720, 'url': 'https://e/720avc.mp4'},
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'url': 'https://e/a.m4a'},
]), 'x');
expect(pair!.url, 'https://e/720avc.mp4');
});

test('no usable avc -> vp9 capped at 720p', () {
final pair = selectAdaptivePair(sd([
{'mimeType': 'video/webm; codecs="vp9"', 'height': 1080, 'url': 'https://e/1080vp9.webm'},
{'mimeType': 'video/webm; codecs="vp9"', 'height': 720, 'url': 'https://e/720vp9.webm'},
{'mimeType': 'video/mp4; codecs="avc1.64000c"', 'height': 144, 'url': 'https://e/144avc.mp4'},
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'url': 'https://e/a.m4a'},
]), 'x');
expect(pair!.url, 'https://e/720vp9.webm');
});

test('maxHeight caps pair selection', () {
final pair = selectAdaptivePair(sd([
{'mimeType': 'video/mp4; codecs="avc1.640028"', 'height': 1080, 'url': 'https://e/1080.mp4'},
{'mimeType': 'video/mp4; codecs="avc1.64001e"', 'height': 360, 'url': 'https://e/360.mp4'},
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'url': 'https://e/a.m4a'},
]), 'x', maxHeight: 480);
expect(pair!.url, 'https://e/360.mp4');
});

test('muxed preferred over pair when both present', () {
final stream = parseYoutubePlayerResponse({
'playabilityStatus': {'status': 'OK'},
'videoDetails': {'title': 'x', 'isLiveContent': false},
'streamingData': {
'formats': [
{'mimeType': 'video/mp4; codecs="avc1.64001f, mp4a.40.2"', 'height': 720, 'qualityLabel': '720p', 'url': 'https://e/muxed.mp4'},
],
'adaptiveFormats': [
{'mimeType': 'video/mp4; codecs="avc1.640028"', 'height': 1080, 'url': 'https://e/v.mp4'},
{'mimeType': 'audio/mp4; codecs="mp4a.40.2"', 'url': 'https://e/a.m4a'},
],
},
});
expect(stream.isPair, isFalse);
expect(stream.url, 'https://e/muxed.mp4');
});
});
}
