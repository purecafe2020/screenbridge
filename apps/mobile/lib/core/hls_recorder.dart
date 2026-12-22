import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import '../core/l10n.dart';
import 'app_data.dart';
import 'hls_playlist.dart';
import 'ts_muxer.dart';

/// 从播放列表里解析出的一个频道。
class StreamChannel {
  const StreamChannel({
    required this.name,
    required this.url,
    this.group = '',
    this.logo = '',
    this.tvgId = '',
    this.headers = const {},
    this.audioUrl = '',
    this.audioHeaders = const {},
    this.fallbackUrl = '',
    this.fallbackAudioUrl = '',
    this.durationSec = 0,
    this.pendingSourceUrl = '',
    this.qualityLabel = '',
    this.isLive = false,
  });

  final String name;
  final String url;
  final String group;

  /// 播放该频道时要附带的 HTTP 头（如防盗链 Referer）。
  /// 由解析器按来源填写，播放器透传；不含任何用户凭据。
  final Map<String, String> headers;

  /// 合流播放的独立声音轨地址（真合流）：平台只给分离音视频流时
  /// （如 YouTube adaptiveFormats），[url] 是纯画面流、这里是纯声音流，
  /// 播放器以外挂音轨方式同播。为空表示 [url] 本身音画合一。
  final String audioUrl;

  /// 声音轨要附带的 HTTP 头（与 [headers] 合并后透传给播放器）。
  final Map<String, String> audioHeaders;

  /// 是否合流频道（画面/声音分离，播放时需外挂音轨）。
  bool get hasSeparateAudio => audioUrl.isNotEmpty;

  /// 备选播放地址：[url] 在播放器里加载失败时自动改播这个
  /// （如抖音派生无水印变体验证可达却被播放器请求拒绝时，
  /// 回退页面原样暴露的带水印地址）。为空表示无备选。
  final String fallbackUrl;

  /// 备选地址的独立声音轨：备选是合流配对时非空（如 YouTube
  /// HLS 清单打不开时回退同响应里的 adaptive 画面+声音配对）。
  final String fallbackAudioUrl;

  /// 台标地址（EXTINF 的 tvg-logo），可空。
  final String logo;

  /// EPG 关联 id（EXTINF 的 tvg-id），可空。
  final String tvgId;

  /// 解析器已知的目标时长（秒，0=未知）：预览流识别
  /// （实际可播时长远小于目标）与列表展示用。
  final int durationSec;

  /// 未解析占位频道的源链接（B站长合集全集占位、点选
  /// 时按需解析该集）：非空表示 url 尚不可播，UI 点击
  /// 必须先解析替换，绝不能直接播占位。
  final String pendingSourceUrl;

  bool get isPending => pendingSourceUrl.isNotEmpty;

  /// 清晰度标签（如 1080p，空=未知）：播放器内清晰度
  /// 切换与列表展示用，不再只拼进 name。
  final String qualityLabel;

  /// 直播频道：HLS 清单音画合一自适应，播放时不做独立
  /// 音轨探测/外挂（探针在直播 master 上误报独立音轨，
  /// 外挂等待拖死出画，2026-12-16 YouTube 直播真机）。
  final bool isLive;

  /// 有效直播判定：解析器显式标记，或播放地址本身是直播形态
  /// （.flv 直播流 / 平台直播 CDN 路径）。播放层所有直播门控
  /// （独立音轨探测、看门狗降质/range 中转重试）都应看这个，
  /// 不能只看 [isLive]——后端/直链/旧缓存频道没有显式标记，
  /// 2026-12-16 全平台直播审计补齐。
  bool get effectiveIsLive =>
      isLive || isLiveStreamUrl(url) || isLiveStreamUrl(fallbackUrl);

  Map<String, dynamic> toJson() => {
        'name': name,
        'url': url,
        if (group.isNotEmpty) 'group': group,
        if (logo.isNotEmpty) 'logo': logo,
        if (tvgId.isNotEmpty) 'tvgId': tvgId,
        if (headers.isNotEmpty) 'headers': headers,
        if (audioUrl.isNotEmpty) 'audioUrl': audioUrl,
        if (audioHeaders.isNotEmpty) 'audioHeaders': audioHeaders,
        if (fallbackUrl.isNotEmpty) 'fallbackUrl': fallbackUrl,
        if (fallbackAudioUrl.isNotEmpty)
          'fallbackAudioUrl': fallbackAudioUrl,
        if (durationSec > 0) 'durationSec': durationSec,
        if (pendingSourceUrl.isNotEmpty)
          'pendingSourceUrl': pendingSourceUrl,
        if (qualityLabel.isNotEmpty) 'qualityLabel': qualityLabel,
        if (isLive) 'isLive': true,
      };

  /// 容错反序列化（最近播放列表快照用）：形状不对返回 null。
  static StreamChannel? fromJson(Object? raw) {
    if (raw is! Map) return null;
    String str(String k) => raw[k] is String ? raw[k] as String : '';
    Map<String, String> hdrs(String k) {
      final v = raw[k];
      if (v is! Map) return const {};
      return v.map((a, b) => MapEntry('$a', '$b'));
    }

    if (str('name').isEmpty && str('url').isEmpty) return null;
    return StreamChannel(
      name: str('name'),
      url: str('url'),
      group: str('group'),
      logo: str('logo'),
      tvgId: str('tvgId'),
      headers: hdrs('headers'),
      audioUrl: str('audioUrl'),
      audioHeaders: hdrs('audioHeaders'),
      fallbackUrl: str('fallbackUrl'),
      fallbackAudioUrl: str('fallbackAudioUrl'),
      durationSec:
          raw['durationSec'] is num ? (raw['durationSec'] as num).toInt() : 0,
      pendingSourceUrl: str('pendingSourceUrl'),
      qualityLabel: str('qualityLabel'),
      isLive: raw['isLive'] == true,
    );
  }

  StreamChannel copyWith({String? url, String? audioUrl}) => StreamChannel(
        name: name,
        url: url ?? this.url,
        group: group,
        logo: logo,
        tvgId: tvgId,
        headers: headers,
        audioUrl: audioUrl ?? this.audioUrl,
        audioHeaders: audioHeaders,
        fallbackUrl: fallbackUrl,
        fallbackAudioUrl: fallbackAudioUrl,
        durationSec: durationSec,
        pendingSourceUrl: pendingSourceUrl,
        qualityLabel: qualityLabel,
        isLive: isLive,
      );
}

/// 源链接是否是平台直播页（纯函数）：B站/抖音/快手/Twitch/
/// TikTok/YouTube/微博/X/Facebook 等直播间地址。各解析器据此
/// 给频道标 isLive，播放层跳过独立音轨探测与降质重解析。
bool isLiveSourceUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  final host = uri.host.toLowerCase();
  final path = uri.path.toLowerCase();
  bool hostIs(String d) => host == d || host.endsWith('.$d');
  if (hostIs('live.bilibili.com') || hostIs('live.douyin.com')) return true;
  if (hostIs('youtube.com') && path.startsWith('/live/')) return true;
  if (hostIs('douyin.com') &&
      (path.startsWith('/live/') || path.contains('/webcast/'))) {
    return true;
  }
  if ((hostIs('kuaishou.com') || hostIs('gifshow.com')) &&
      (path.contains('/live') || host.startsWith('live.'))) {
    return true;
  }
  if (hostIs('tiktok.com') && path.contains('/live')) return true;
  if (hostIs('twitch.tv')) {
    // twitch.tv/<频道> 是直播间；/videos/、/clip/ 是点播。
    final seg = path.split('/').where((e) => e.isNotEmpty).toList();
    return seg.length == 1 &&
        !const {'videos', 'directory', 'settings', 'subscriptions'}
            .contains(seg.first);
  }
  if ((hostIs('weibo.com') || hostIs('weibo.cn')) &&
      (path.contains('/live') || host.startsWith('live.'))) {
    return true;
  }
  if ((hostIs('x.com') || hostIs('twitter.com')) &&
      path.contains('/broadcasts/')) {
    return true;
  }
  // 韩国直播：CHZZK 直播间 /live/<id>（/video/ 是点播）；
  // SOOP 直播在 play 子域，vod 子域是点播。
  if (hostIs('chzzk.naver.com') && path.startsWith('/live/')) return true;
  if (host.startsWith('play.') &&
      (hostIs('sooplive.co.kr') ||
          hostIs('sooplive.com') ||
          hostIs('afreecatv.com'))) {
    return true;
  }
  // ABEMA 直播频道 /now-on-air/，ニコ生 live 子域。
  if (hostIs('abema.tv') && path.startsWith('/now-on-air/')) return true;
  if (hostIs('live.nicovideo.jp')) return true;
  // 第2批直播页：meWATCH/TrueID/LiTV 的 /live 路径段；
  // 点播路径不误判（具体形态待当地实测，只认明确 live 段）。
  if ((hostIs('mewatch.sg') || hostIs('trueid.net') || hostIs('litv.tv')) &&
      (path.startsWith('/live/') || path.contains('/live/'))) {
    return true;
  }
  if (hostIs('facebook.com') && path.contains('/live')) return true;
  if (hostIs('instagram.com') && path.contains('/live')) return true;
  return false;
}

/// 播放直链本身是否是直播形态（纯函数）：.flv 是各平台直播
/// 推流/拉流的典型形态（B站/抖音/快手/微博直播 CDN），
/// rtmp/rtsp/udp 亦然；HLS .m3u8 点播也用，不单独判直播，
/// 靠源链接/解析器标记。误判代价仅是跳过独立音轨探测，
/// 音画合一的 FLV 本就不需要探测。
bool isLiveStreamUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  if (const {'rtmp', 'rtmps', 'rtsp', 'udp', 'rtp'}
      .contains(uri.scheme.toLowerCase())) {
    return true;
  }
  final path = uri.path.toLowerCase();
  // YouTube 直播清单直链（旧最近播放快照无 isLive 标记时
  // 靠它判直播）：manifest 主机只发直播 HLS 清单，点播
  // googlevideo 文件在 rr* 主机，不误判。
  if (uri.host.toLowerCase() == 'manifest.googlevideo.com' ||
      path.contains('/api/manifest/')) {
    return true;
  }
  return path.endsWith('.flv') || path.contains('/live/');
}

/// parseM3uFull 的结果：频道列表 + 列表头声明的 EPG 地址（x-tvg-url）。
class M3uParseResult {
  const M3uParseResult(this.channels, {this.epgUrl});
  final List<StreamChannel> channels;
  final String? epgUrl;
}

/// 把 #EXTINF 行的「属性段」与「显示名」分开：显示名从第一个不在
/// 引号内的逗号之后开始（属性值里可以带逗号，旧实现用 lastIndexOf
/// 会在频道名或属性值含逗号时切错）。返回 (属性原文, 显示名)。
(String, String) _splitExtinf(String rest) {
  var inQuotes = false;
  for (var i = 0; i < rest.length; i++) {
    final ch = rest[i];
    if (ch == '"') inQuotes = !inQuotes;
    if (ch == ',' && !inQuotes) {
      return (rest.substring(0, i), rest.substring(i + 1).trim());
    }
  }
  return (rest, '');
}

/// 解析 M3U/M3U8 文本（完整版）：频道（含 tvg-logo / tvg-id / 分组）
/// + 列表头声明的 EPG 地址。
///
/// 支持两种形态：
/// 1. #EXTINF 频道列表（IPTV 服务商给的播放列表）
/// 2. #EXT-X-STREAM-INF master playlist（单个视频的多码率清单）
M3uParseResult parseM3uFull(String body, String baseUrl) {
  if (body.startsWith('\uFEFF')) body = body.substring(1);
  // 单个 media playlist 不是频道列表：分段不能变成一排频道
  // （2026-12-14 审计 #12）。
  if (body.contains('#EXT-X-TARGETDURATION') ||
      body.contains('#EXT-X-MEDIA-SEQUENCE')) {
    return M3uParseResult(
        [StreamChannel(name: S.tr('主视频'), url: baseUrl)]);
  }
  final lines = body
      .split(RegExp(r'\r?\n'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList(growable: false);

  String? epgUrl;
  final channels = <StreamChannel>[];
  String? pendingName;
  var pendingGroup = '';
  var pendingLogo = '';
  var pendingTvgId = '';
  var pendingExtGrp = '';
  var pendingHeaders = <String, String>{};

  for (final line in lines) {
    if (line.startsWith('#EXTM3U')) {
      final attrs = parseTagAttributes(line.substring('#EXTM3U'.length));
      epgUrl = attrs['x-tvg-url'] ?? attrs['url-tvg'];
      continue;
    }
    if (line.startsWith('#EXTINF:')) {
      // 上一条 EXTINF 没等到地址就来了新条目：它攒的
      // EXTVLCOPT/EXTHTTP 头属于上一条，不能串到这一条。
      if (pendingName != null) {
        pendingHeaders = <String, String>{};
        pendingExtGrp = '';
      }
      final rest = line.substring('#EXTINF:'.length);
      final (attrText, name) = _splitExtinf(rest);
      final attrs = parseTagAttributes(attrText);
      pendingName = name.isNotEmpty ? name : (attrs['tvg-name'] ?? '');
      pendingGroup = attrs['group-title'] ?? '';
      pendingLogo = attrs['tvg-logo'] ?? '';
      pendingTvgId = attrs['tvg-id'] ?? '';
      continue;
    }
    if (line.startsWith('#EXTGRP:')) {
      pendingExtGrp = line.substring('#EXTGRP:'.length).trim();
      continue;
    }
    if (line.startsWith('#EXTVLCOPT:')) {
      // IPTV 防盗链头（审计 #2）：http-user-agent / http-referrer
      final kv = line.substring('#EXTVLCOPT:'.length);
      final eq = kv.indexOf('=');
      if (eq > 0) {
        final k = kv.substring(0, eq).trim().toLowerCase();
        final v = kv.substring(eq + 1).trim();
        if (k == 'http-user-agent') pendingHeaders['User-Agent'] = v;
        if (k == 'http-referrer' || k == 'http-referer') {
          pendingHeaders['Referer'] = v;
        }
      }
      continue;
    }
    if (line.startsWith('#EXTHTTP:')) {
      try {
        final decoded = jsonDecode(line.substring('#EXTHTTP:'.length));
        if (decoded is Map) {
          decoded.forEach((k, v) => pendingHeaders['$k'] = '$v');
        }
      } catch (_) {}
      continue;
    }
    if (line.startsWith('#')) continue;
    if (pendingName == null) continue;

    final (cleanUrl, pipeHeaders) = splitPipeHeaders(line);
    channels.add(StreamChannel(
      name: pendingName,
      url: resolveUrl(baseUrl, cleanUrl),
      headers: {...pendingHeaders, ...pipeHeaders},
      group: pendingGroup.isNotEmpty ? pendingGroup : pendingExtGrp,
      logo: pendingLogo.isEmpty ? '' : resolveUrl(baseUrl, pendingLogo),
      tvgId: pendingTvgId,
      // M3U/TXT 播单频道按直播处理：跳过独立音轨探测，
      // 看门狗走直播重连而非降质重解析。
      isLive: true,
    ));
    pendingName = null;
    pendingGroup = '';
    pendingLogo = '';
    pendingTvgId = '';
    pendingExtGrp = '';
    pendingHeaders = <String, String>{};
  }

  if (channels.isEmpty && lines.any((l) => l.startsWith('#EXT-X-STREAM-INF'))) {
    // 单个视频的 master playlist：交给录制时选最高码率
    channels.add(StreamChannel(name: S.tr('主视频'), url: ''));
  }

  return M3uParseResult(channels, epgUrl: epgUrl);
}

/// 解析 M3U/M3U8 文本（兼容旧签名，只取频道列表）。
List<StreamChannel> parseM3u(String body, String baseUrl) =>
    parseM3uFull(body, baseUrl).channels;

/// 解析国内 IPTV 圈通用的 TXT 播单：
///   分组名,#genre#
///   频道名,http://...
/// 也兼容无分组的「名称,地址」逐行列表。逗号取第一个（名称不含逗号，
/// 地址整体保留，因为地址里可能带逗号参数）。
List<StreamChannel> parseTxtPlaylist(String body, String baseUrl) {
  final channels = <StreamChannel>[];
  var group = '';
  for (final raw in body.split(RegExp(r'\r?\n'))) {
    final line = raw.trim();
    if (line.isEmpty || line.startsWith('#EXT')) continue;
    if (line.endsWith(',#genre#')) {
      group = line.substring(0, line.length - ',#genre#'.length).trim();
      continue;
    }
    final comma = line.indexOf(',');
    if (comma <= 0) continue;
    final name = line.substring(0, comma).trim();
    final url = line.substring(comma + 1).trim();
    if (name.isEmpty || !_looksLikeStreamUrl(url)) continue;
    final (cleanUrl, pipeHeaders) = splitPipeHeaders(url);
    channels.add(StreamChannel(
      name: name,
      url: resolveUrl(baseUrl, cleanUrl),
      group: group,
      headers: pipeHeaders,
      isLive: true,
    ));
  }
  return channels;
}

/// IPTV pipe 头：`http://…/live.m3u8|User-Agent=X&Referer=Y`
/// 拆出干净 URL 与头（审计 #2）。无 pipe 原样返回。
String _safeDecodeComponent(String s) {
  try {
    return Uri.decodeComponent(s);
  } catch (_) {
    return s; // 畸形 % 转义：原样保留，不拖垮整份播单
  }
}

(String, Map<String, String>) splitPipeHeaders(String raw) {
  final i = raw.indexOf('|');
  if (i < 0) return (raw, const <String, String>{});
  final headers = <String, String>{};
  for (final pair in raw.substring(i + 1).split('&')) {
    final eq = pair.indexOf('=');
    if (eq > 0) {
      headers[_safeDecodeComponent(pair.substring(0, eq).trim())] =
          _safeDecodeComponent(pair.substring(eq + 1).trim());
    }
  }
  return (raw.substring(0, i), headers);
}

bool _looksLikeStreamUrl(String url) {
  final lower = url.toLowerCase();
  return lower.startsWith('http://') ||
      lower.startsWith('https://') ||
      lower.startsWith('rtmp://') ||
      lower.startsWith('rtsp://') ||
      lower.startsWith('udp://') ||
      lower.startsWith('rtp://');
}

/// 按内容嗅探播单格式：以 #EXTM3U/#EXTINF 开头走 M3U，否则试 TXT。
/// 返回空列表表示两种格式都不像。
List<StreamChannel> parseAnyPlaylist(String body, String baseUrl) {
  final head = body.trimLeft().replaceFirst('\uFEFF', '');
  if (head.startsWith('#EXTM3U') || head.startsWith('#EXTINF')) {
    return parseM3u(body, baseUrl);
  }
  final txt = parseTxtPlaylist(body, baseUrl);
  if (txt.isNotEmpty) return txt;
  return parseM3u(body, baseUrl);
}

/// 批量探测频道可用性与延迟（健康检查）：返回 url → 延迟毫秒，
/// 不可用为 null。只发 HEAD（个别服务器拒绝 HEAD 时回退到 GET 只读响应头），
/// 并发 [concurrency] 路，单路超时 [timeout]。不下载媒体内容。
Future<Map<String, int?>> probeChannels(
  List<StreamChannel> channels, {
  int concurrency = 6,
  Duration timeout = const Duration(seconds: 6),
  http.Client? client,
}) async {
  final own = client ?? http.Client();
  final result = <String, int?>{};
  final queue = channels.where((c) => c.url.isNotEmpty).toList();
  var index = 0;

  Future<void> worker() async {
    while (index < queue.length) {
      final ch = queue[index++];
      result[ch.url] = await _probeOne(own, ch.url, timeout, ch.headers);
    }
  }

  await Future.wait(List.generate(
    concurrency.clamp(1, 16),
    (_) => worker(),
  ));
  if (client == null) own.close();
  return result;
}

Future<int?> _probeOne(http.Client client, String url, Duration timeout,
    [Map<String, String> headers = const {}]) async {
  final uri = Uri.tryParse(url);
  if (uri == null) return null;
  final sw = Stopwatch()..start();
  try {
    final head = await client.head(uri, headers: headers).timeout(timeout);
    if (head.statusCode < 400) return sw.elapsedMilliseconds;
    if (head.statusCode == 405 || head.statusCode == 501 || head.statusCode == 403) {
      final get = await client
          .get(uri, headers: {...headers, 'Range': 'bytes=0-0'}).timeout(timeout);
      return get.statusCode < 400 ? sw.elapsedMilliseconds : null;
    }
    return null;
  } catch (_) {
    return null;
  }
}

/// 从 master playlist 中选出带宽最高的变体。
String pickBestVariant(String body, String baseUrl) {
  // 复用 master 解析（旧正则会把 AVERAGE-BANDWIDTH 当 BANDWIDTH，
  // 审计 #7）；选源含音轨可用性与 codec 惩罚。
  final selection = selectHlsSource(body, baseUrl);
  if (selection == null) {
    throw StreamSourceException(S.tr('这个播放列表里没有可用的视频流'));
  }
  return selection.videoUrl;
}

String resolveUrl(String base, String ref) {
  final lower = ref.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) return ref;
  try {
    return Uri.parse(base).resolve(ref).toString();
  } catch (_) {
    return ref; // 坏行不拖垮整份列表（审计 #18）
  }
}

class StreamSourceException implements Exception {
  const StreamSourceException(this.message);

  final String message;

  @override
  String toString() => message;
}

class StreamSegmentStats {
  const StreamSegmentStats({
    required this.segments,
    required this.bytes,
    required this.isLive,
    this.failedSegments = 0,
    this.discontinuities = 0,
    this.partial = false,
  });

  final int segments;
  final int bytes;
  final bool isLive;

  /// 下载/解密失败被跳过的分段数（缺陷 2：单段失败不再
  /// 作废整段录像，跳过并如实计数）。
  final int failedSegments;

  /// 直播 media-sequence 回退（源重启/换流）次数：按
  /// 不连续处理继续录，不再卡死等永远不会来的序号。
  final int discontinuities;

  /// 产物是否不完整（有分段被跳过，或出错后提前收尾
  /// 交付的部分文件）。调用方必须如实提示，不能把
  /// partial 当完整录像/下载交付。
  final bool partial;
}

/// 部分交付说明（纯函数，缺陷 2 的 UI 接线）：[stats] 不
/// 完整时如实说清已交付多少、缺了什么；完整时返回空串，
/// 调用方照常报完成。绝不让 partial 冒充完整文件。
String formatPartialDeliveryNote(StreamSegmentStats stats,
    {String diagnostic = ''}) {
  if (!stats.partial) return '';
  final parts = <String>[
    S.tr('已交付部分文件（{seg} 段 · {kb} KB），内容不完整', {
      'seg': '${stats.segments}',
      'kb': '${stats.bytes ~/ 1024}',
    }),
    if (stats.failedSegments > 0)
      S.tr('跳过 {n} 个失败分段，缺失处播放会跳变', {'n': '${stats.failedSegments}'}),
    if (stats.discontinuities > 0)
      S.tr('源重启不连续 {n} 处', {'n': '${stats.discontinuities}'}),
    if (diagnostic.trim().isNotEmpty) diagnostic.trim(),
  ];
  return parts.join('；');
}

/// 录制收尾状态文案（纯函数）：完整才说「录制完成」，
/// 部分交付明确说「部分完成」并附缺失说明。
String formatRecordingDoneStatus(StreamSegmentStats stats,
    {String diagnostic = ''}) {
  if (!stats.partial) {
    return S.tr('录制完成，共 {kb} KB', {'kb': '${stats.bytes ~/ 1024}'});
  }
  return S.tr('录制部分完成：{note}',
      {'note': formatPartialDeliveryNote(stats, diagnostic: diagnostic)});
}

/// 下一轮分段抓取计划（纯函数结果）。
class SequencePlan {
  const SequencePlan({required this.cursor, required this.discontinuity});

  /// 本轮从该序号（含）开始抓新分段。
  final int cursor;

  /// 是否检测到序号回退/同序号换 URL（源重启不连续）。
  final bool discontinuity;
}

/// 决定本轮抓取游标（纯函数，缺陷 2）。
///
/// 正常直播：游标 = 上次最后序号+1，只抓更新的分段；
/// 窗口滑过游标（序号前跳）时整窗都是新段，照抓。
/// 异常：源重启后 media-sequence 回退（如游标 500、
/// 新清单只有 0..5），旧实现永远等不到 >=500 的分段，
/// 录像假死。本函数识别两种回退并把游标重置到新清单
/// 起点继续录（不连续，产物里会有一处跳变，如实计数）：
/// 1. 整窗序号都落在游标之后一位之前（lastSeq < cursor-1；
///    等于 cursor-1 只是暂无新段，正常等待）；
/// 2. 与上一轮重叠的序号 URL 变了（同序号换了内容，
///    [knownSegmentUrls] 为上一轮清单的序号→URL）。
SequencePlan planNextSequence({
  required int nextSeq,
  required MediaPlaylist playlist,
  Map<int, String> knownSegmentUrls = const {},
}) {
  if (playlist.segments.isEmpty) {
    return SequencePlan(
        cursor: nextSeq < 0 ? playlist.mediaSequence : nextSeq,
        discontinuity: false);
  }
  if (nextSeq < 0) {
    return SequencePlan(
        cursor: playlist.mediaSequence, discontinuity: false);
  }
  final lastSeq = playlist.segments.last.sequence;
  if (lastSeq < nextSeq - 1) {
    return SequencePlan(
        cursor: playlist.mediaSequence, discontinuity: true);
  }
  for (final seg in playlist.segments) {
    if (seg.sequence >= nextSeq) break;
    final known = knownSegmentUrls[seg.sequence];
    if (known != null && known != seg.url) {
      return SequencePlan(
          cursor: playlist.mediaSequence, discontinuity: true);
    }
  }
  return SequencePlan(cursor: nextSeq, discontinuity: false);
}


/// HLS 源流录制器（v3）。
///
/// 做什么：把媒体播放列表的分段按顺序无重编码拼成一个文件。
/// - TS 分段 → stream.ts（字节拼接即合法 TS）
/// - fMP4/CMAF → stream.mp4（EXT-X-MAP 初始化段在最前，其后 m4s 顺序拼接）
/// - AES-128 加密分段 → 下载密钥（按 URI 缓存）后逐段解密再拼接；
///   SAMPLE-AES 等其它加密方式如实报错
/// - 独立音频 rendition（X 等平台声音不在视频变体里）→ 双路下载，
///   TS 包级合流（ts_muxer.dart）后落盘，录出来音画合一；
///   fMP4 分离音轨暂无法无损合并，如实报错，绝不静默存无声文件。
///
/// 其它：按 #EXT-X-MEDIA-SEQUENCE 跟踪直播分段；分段并发预取；
/// 支持 #EXT-X-BYTERANGE；请求透传频道 headers（Referer/UA）。
class HlsRecorder {
  HlsRecorder({
    this.pollInterval = const Duration(seconds: 3),
    this.concurrency = 4,
    this.maxSegmentAttempts = 2,
    this.segmentRetryDelay = const Duration(milliseconds: 300),
    this.maxPlaylistFailures = 5,
    http.Client? client,
  }) : _client = client ?? http.Client();

  final Duration pollInterval;
  final int concurrency;

  /// 单个分段最多尝试次数（含首次）：试满仍失败则跳过
  /// 该段继续录其余部分，不作废整段录像（缺陷 2）。
  final int maxSegmentAttempts;
  final Duration segmentRetryDelay;

  /// 已录到内容后清单抓取连续失败的容忍轮数：容忍内
  /// 继续轮询，超限则提前收尾交付部分文件而非抛错丢弃。
  final int maxPlaylistFailures;

  bool _running = false;
  IOSink? _sink;
  int _segments = 0;
  int _bytes = 0;
  bool _isLive = true;
  File? _output;
  Directory? _workDir;
  bool _initWritten = false;
  final Map<String, List<int>> _keyCache = {};
  final http.Client _client;

  Map<String, String> _headers = const {};
  String _videoUrl = '';
  String _audioUrl = '';
  bool _resolved = false;
  int _nextVideoSeq = -1;
  double _startOffsetSec = 0;
  int _nextAudioSeq = -1;
  bool _audioChecked = false;
  bool _videoMuxedAudio = false;
  final TsMuxState _muxState = TsMuxState();
  int _failedSegments = 0;
  int _discontinuities = 0;
  bool _endedWithError = false;
  String _lastFailureDiagnostic = '';
  Completer<void>? _stopSignal;

  /// 上一轮清单的序号→URL（画面/声音各一份），供
  /// planNextSequence 识别同序号换内容的不连续。
  final Map<int, String> _knownVideoUrls = {};
  final Map<int, String> _knownAudioUrls = {};

  bool get isRunning => _running;

  /// 是否有分段被跳过/提前收尾：产物不完整，必须提示。
  bool get hasPartialFailure => _failedSegments > 0 || _endedWithError;

  /// 最近一次失败诊断（分段序号/清单错误摘要），空 = 无。
  String get lastFailureDiagnostic => _lastFailureDiagnostic;

  StreamSegmentStats get stats => StreamSegmentStats(
        segments: _segments,
        bytes: _bytes,
        isLive: _isLive,
        failedSegments: _failedSegments,
        discontinuities: _discontinuities,
        partial: hasPartialFailure,
      );

  void _recordFailure(String diagnostic) {
    _lastFailureDiagnostic = diagnostic;
  }

  Future<File> start(
    String playlistUrl, {
    Map<String, String> headers = const {},
    void Function(StreamSegmentStats stats)? onProgress,
    double startOffsetSec = 0,
  }) async {
    _startOffsetSec = startOffsetSec;
    if (_running) throw StreamSourceException(S.tr('已经在录制中'));

    _workDir = await AppData.createTemp('screenbridge_hls_');
    _segments = 0;
    _bytes = 0;
    _isLive = true;
    _initWritten = false;
    _keyCache.clear();
    _headers = headers;
    _videoUrl = playlistUrl;
    _audioUrl = '';
    _resolved = false;
    _nextVideoSeq = -1;
    _nextAudioSeq = -1;
    _audioChecked = false;
    _videoMuxedAudio = false;
    _failedSegments = 0;
    _discontinuities = 0;
    _endedWithError = false;
    _lastFailureDiagnostic = '';
    _knownVideoUrls.clear();
    _knownAudioUrls.clear();
    _stopSignal = Completer<void>();
    _running = true;

    var consecutivePlaylistFailures = 0;
    try {
      while (_running) {
        try {
          if (!_resolved) {
            final (text, finalUrl) = await _fetchText(playlistUrl);
            final selection = selectHlsSource(text, finalUrl);
            if (selection != null) {
              _videoUrl = selection.videoUrl;
              _audioUrl = selection.audioUrl;
            }
            _resolved = true;
          }

          final (videoText, videoFinal) = await _fetchText(_videoUrl);
          final video = parseMediaPlaylist(videoText, videoFinal);
          MediaPlaylist? audio;
          if (_audioUrl.isNotEmpty) {
            final (audioText, audioFinal) = await _fetchText(_audioUrl);
            audio = parseMediaPlaylist(audioText, audioFinal);
          }
          _isLive = !video.endList;
          // 点播从当前播放点录：首轮清单按累计时长跳段；
          // 直播忽略偏移（从直播边缘录）。
          if (_nextVideoSeq < 0 && video.endList && _startOffsetSec > 0) {
            _nextVideoSeq =
                hlsSequenceAtOffset(video.segments, _startOffsetSec);
            if (audio != null) {
              _nextAudioSeq =
                  hlsSequenceAtOffset(audio.segments, _startOffsetSec);
            }
          }
          if (_audioUrl.isNotEmpty &&
              (video.isFmp4 || (audio?.isFmp4 ?? false))) {
            throw StreamSourceException(S.tr(
                '这个源的声音是独立轨道且为 fMP4 格式，录像暂无法无损合并音画，已拦下避免存出无声文件。可用「下载」保存完整文件，或配置自建解析服务后重新解析。'));
          }
          await _openOutput(video.isFmp4);
          await _consume(video, audio);
          consecutivePlaylistFailures = 0;
          onProgress?.call(stats);

          final done = video.endList && (audio == null || audio.endList);
          if (done) break;
        } catch (e) {
          // 缺陷 2：已经录到内容后清单/网络出错，不作废
          // 整段录像——先容忍几轮轮询（直播源短暂抖动），
          // 超限提前收尾交付部分文件（stats.partial=true，
          // 诊断在 lastFailureDiagnostic）。一个字节都没
          // 录到时无可交付，如实抛错。格式类拦截（独立
          // 音轨 fMP4）在录到内容前触发，同样走抛错。
          if (_bytes == 0) rethrow;
          consecutivePlaylistFailures++;
          _recordFailure('$e');
          onProgress?.call(stats);
          if (consecutivePlaylistFailures > maxPlaylistFailures) {
            _endedWithError = true;
            break;
          }
        }
        await _sleepInterruptible(pollInterval);
      }
    } finally {
      await _sink?.close();
      _sink = null;
      _running = false;
      _client.close();
    }

    final output = _output;
    if (output == null || !output.existsSync() || output.lengthSync() == 0) {
      throw StreamSourceException(_lastFailureDiagnostic.isNotEmpty
          ? S.tr('录制没有拿到任何分段：{e}', {'e': _lastFailureDiagnostic})
          : S.tr('录制没有拿到任何分段'));
    }
    return output;
  }

  Future<void> stop() async {
    _running = false;
    final signal = _stopSignal;
    if (signal != null && !signal.isCompleted) signal.complete();
  }

  /// 轮询等待可被 stop() 立即打断（旧实现停录后还要
  /// 干等一个 pollInterval 才收尾交付）。
  Future<void> _sleepInterruptible(Duration d) async {
    if (d <= Duration.zero) return;
    final signal = _stopSignal;
    if (signal == null) {
      await Future<void>.delayed(d);
      return;
    }
    await Future.any([Future<void>.delayed(d), signal.future]);
  }

  Future<File?> result() async {
    if (_output == null || !_output!.existsSync()) return null;
    if (_output!.lengthSync() == 0) return null;
    return _output;
  }

  Future<void> _openOutput(bool isFmp4) async {
    if (_output != null) return;
    final name = isFmp4 ? 'stream.mp4' : 'stream.ts';
    _output = File('${_workDir!.path}${Platform.pathSeparator}$name');
    _sink = _output!.openWrite(mode: FileMode.writeOnlyAppend);
  }

  Future<void> _consume(MediaPlaylist video, MediaPlaylist? audio) async {
    // fMP4 单路：初始化段只写一次，且必须在所有媒体分段之前。
    // init 段失败则媒体段无从解码，带重试仍失败如实抛错
    // （此时尚无可交付内容，不算单段跳过场景）。
    if (video.initSegment != null && !_initWritten) {
      final initBytes = await _fetchSegmentWithRetry(video.initSegment!);
      if (initBytes == null) {
        throw StreamSourceException(
            S.tr('获取 fMP4 初始化段失败：{e}', {'e': _lastFailureDiagnostic}));
      }
      _sink!.add(initBytes);
      _bytes += initBytes.length;
      _initWritten = true;
    }

    final videoResult =
        await _downloadNew(video, _nextVideoSeq, _knownVideoUrls);
    _nextVideoSeq = videoResult.nextSeq;
    final videoBytes = videoResult.bytes;
    final videoCount = videoResult.count;

    List<int> audioBytes = const [];
    final prevNextAudioSeq = _nextAudioSeq;
    if (audio != null) {
      final audioResult =
          await _downloadNew(audio, _nextAudioSeq, _knownAudioUrls);
      audioBytes = audioResult.bytes;
      _nextAudioSeq = audioResult.nextSeq;
    }

    if (videoBytes.isEmpty && audioBytes.isEmpty) return;

    // 变体分段本身已含声音时（部分平台 master 带音频 rendition
    // 但变体仍音画合一），以变体为准，不再叠加独立音轨。
    if (!_audioChecked && videoBytes.isNotEmpty) {
      _videoMuxedAudio = tsHasAudioStream(videoBytes);
      _audioChecked = true;
    }

    final List<int> out;
    if (audio == null || _videoMuxedAudio || audioBytes.isEmpty) {
      out = videoBytes;
    } else if (videoBytes.isEmpty) {
      // 只有声音新段（直播两路节奏差）：先攒着等画面？直接合流会
      // 产生无画面段；这里丢弃纯声音批次的风险是丢音——改为把
      // 声音字节经合流器与空画面处理：muxer 对空画面原样返回，
      // 会写出纯音频 TS 混在文件里。更稳妥：本轮不写，序号回退，
      // 下轮与画面一起合流。
      _nextAudioSeq = prevNextAudioSeq;
      return;
    } else {
      out = muxTsAudioVideo(videoBytes, audioBytes, state: _muxState);
    }
    _sink!.add(out);
    _segments += videoCount;
    _bytes += out.length;
    await _sink!.flush();
  }

  /// 下载新分段并按序拼接字节。游标经 [planNextSequence]
  /// 决定：序号回退按不连续重置游标继续录（缺陷 2），
  /// 不再假死。单个分段下载/解密失败重试后仍失败则
  /// 跳过该段（计数 + 诊断，stats.partial），其余分段
  /// 照常交付；游标越过失败段，避免每轮重复撞同一段。
  Future<({List<int> bytes, int count, int nextSeq})> _downloadNew(
      MediaPlaylist playlist,
      int nextSeq,
      Map<int, String> knownUrls) async {
    final plan = planNextSequence(
        nextSeq: nextSeq, playlist: playlist, knownSegmentUrls: knownUrls);
    if (plan.discontinuity) {
      _discontinuities++;
      _recordFailure(S.tr('直播序号回退（源可能已重启），已按不连续继续录制'));
    }
    // knownUrls 只保留本轮清单，供下一轮重叠比对。
    knownUrls
      ..clear()
      ..addEntries(
          playlist.segments.map((s) => MapEntry(s.sequence, s.url)));
    var next = plan.cursor;
    final fresh =
        playlist.segments.where((s) => s.sequence >= next).toList();
    if (fresh.isEmpty) return (bytes: <int>[], count: 0, nextSeq: next);

    final builder = BytesBuilder();
    var index = 0;
    var count = 0;
    while (index < fresh.length) {
      final batch = fresh.skip(index).take(concurrency).toList();
      final results = await Future.wait(batch.map((seg) async {
        final bytes = await _fetchSegmentWithRetry(seg);
        if (bytes == null) {
          _failedSegments++;
        }
        return bytes;
      }));
      for (var i = 0; i < batch.length; i++) {
        final bytes = results[i];
        if (bytes != null) {
          builder.add(bytes);
          count++;
        }
        next = batch[i].sequence + 1;
      }
      index += batch.length;
      if (!_running) break;
    }
    return (bytes: builder.toBytes(), count: count, nextSeq: next);
  }

  /// 下载并（按需）解密一个分段，失败重试至
  /// [maxSegmentAttempts] 次；最终失败返回 null 并记录
  /// 诊断，由调用方跳过该段。绝不把单段失败抛成整段
  /// 录像失败（缺陷 2）。
  Future<List<int>?> _fetchSegmentWithRetry(HlsSegment seg) async {
    Object? lastError;
    for (var attempt = 1; attempt <= maxSegmentAttempts; attempt++) {
      try {
        var bytes = await _fetchSegmentBytes(seg);
        if (seg.key != null) {
          bytes = await _decrypt(seg, bytes);
        }
        return bytes;
      } catch (e) {
        lastError = e;
        if (attempt < maxSegmentAttempts && segmentRetryDelay > Duration.zero) {
          await Future<void>.delayed(segmentRetryDelay);
        }
      }
    }
    _recordFailure(
        S.tr('分段 {seq} 获取失败已跳过：{e}', {'seq': '${seg.sequence}', 'e': '$lastError'}));
    return null;
  }

  Future<File> _prefetch(HlsSegment seg) async {
    final tmp = File(
        '${_workDir!.path}${Platform.pathSeparator}seg_${seg.sequence}_${seg.url.hashCode}.part');
    final sink = tmp.openWrite();
    try {
      final req = http.Request('GET', Uri.parse(seg.url));
      req.headers.addAll(_headers);
      if (seg.byteRangeLength != null) {
        final start = seg.byteRangeOffset ?? 0;
        req.headers['range'] =
            'bytes=$start-${start + seg.byteRangeLength! - 1}';
      }
      final res = await _client.send(req).timeout(const Duration(seconds: 30));
      if (res.statusCode != 200 && res.statusCode != 206) {
        throw StreamSourceException(
            S.tr('下载分段失败：HTTP {c}', {'c': '${res.statusCode}'}));
      }
      // 服务器忽略 Range 回 200 全文件时按 offset 切片，避免
      // BYTERANGE 分段重复拼接损坏（审计 #13）。
      var skip = (seg.byteRangeLength != null && res.statusCode == 200)
          ? (seg.byteRangeOffset ?? 0)
          : 0;
      var remaining = seg.byteRangeLength;
      await for (final chunk
          in res.stream.timeout(const Duration(seconds: 30))) {
        var data = chunk;
        if (skip > 0) {
          if (data.length <= skip) {
            skip -= data.length;
            continue;
          }
          data = data.sublist(skip);
          skip = 0;
        }
        if (remaining != null) {
          if (data.length > remaining) data = data.sublist(0, remaining);
          remaining -= data.length;
        }
        sink.add(data);
        if (remaining != null && remaining <= 0) break;
      }
    } catch (_) {
      await sink.close();
      await tmp.delete().catchError((_) => tmp);
      rethrow;
    }
    await sink.close();
    return tmp;
  }

  Future<List<int>> _fetchSegmentBytes(HlsSegment seg) async {
    final f = await _prefetch(seg);
    try {
      return await f.readAsBytes();
    } finally {
      await f.delete().catchError((_) => f);
    }
  }

  Future<List<int>> _decrypt(HlsSegment seg, List<int> cipherBytes) async {
    final key = seg.key!;
    if (key.method == 'NONE') return cipherBytes;
    if (!key.isAes128) {
      throw StreamSourceException(
          S.tr('这个流用的是 {m} 加密，当前只支持 AES-128', {'m': key.method}));
    }
    if (key.uri == null) {
      throw StreamSourceException(S.tr('加密流缺少密钥地址'));
    }
    final keyBytes = await _keyFor(key.uri!);
    return decryptAes128Segment(cipherBytes, keyBytes, key, seg.sequence);
  }

  Future<List<int>> _keyFor(String uri) async {
    final cached = _keyCache[uri];
    if (cached != null) return cached;
    final res = await _client
        .get(Uri.parse(uri), headers: _headers)
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw StreamSourceException(
          S.tr('获取密钥失败：HTTP {c}', {'c': '${res.statusCode}'}));
    }
    _keyCache[uri] = res.bodyBytes;
    return res.bodyBytes;
  }

  /// 返回 (清单文本, 重定向后最终 URL)：相对分段必须以最终
  /// URL 为基准，IPTV/CDN 302 到签名路径时旧基准全错（审计 #1）。
  Future<(String, String)> _fetchText(String url) async {
    final res = await _client
        .get(Uri.parse(url), headers: _headers)
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw StreamSourceException(S.tr('获取播放列表失败：HTTP {c}', {'c': '${res.statusCode}'}));
    }
    return (res.body, res.request?.url.toString() ?? url);
  }
}
