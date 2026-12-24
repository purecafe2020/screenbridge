import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'hls_recorder.dart';
import 'l10n.dart';
import 'stream_resolver.dart';

/// 哔哩哔哩解析器：把用户贴的 B 站视频链接 / BV 号解析成可播放的单文件 MP4 流。
///
/// 实现路线与开源生态一致（BBDown、yt-dlp 同路线）：公开的 web-interface
/// 接口 + WBI 签名。只用游客身份（buvid 由 B 站自己的公开指纹接口下发，
/// 仅存内存、不落盘），不要求、不读取、更不保存用户的 B 站登录态。
///
/// 合规底线（与 docs/parsing-compliance.md 对应，代码层面强制）：
/// - 只解析用户主动粘贴的公开视频链接，不批量抓取、不爬频道/搜索；
/// - 付费、大会员、地区限定等无权播放的内容，接口不给流就如实报错，
///   不尝试任何绕过（不伪造会员身份、不借用他人 Cookie）；
/// - 只取 fnval=1 的单文件流（durl）；只有 DASH 分离流时如实说明，不硬拼；
/// - 解析全程在本机直连 B 站公开接口，不经任何第三方服务器。
class BilibiliResolver implements StreamResolver {
  const BilibiliResolver();

  @override
  String get label => '哔哩哔哩';

  @override
  String get inputHint => S.tr('贴 B 站视频链接或 BV 号');

  @override
  bool canHandle(String url) {
    final u = url.toLowerCase();
    return u.contains('bilibili.com') ||
        u.contains('b23.tv') ||
        extractBvid(url) != null;
  }

  @override
  Future<ResolvedStream> resolve(String url) async {
    await refreshEgressBeforeResolve();
    try {
      return await _resolveInApp(url);
    } on StreamSourceException {
      // App 内直解失败（风控/地区/只有 DASH 等）如实报错，
      // 不转交任何解析服务。
      rethrow;
    } catch (e) {
      // 畸形 JSON/类型转换等意外错误包装成诚实错误，
      // 不让 TypeError 裸奔到 UI（P1）。
      throw StreamSourceException(S.tr('B 站解析失败：{e}', {'e': '$e'}));
    }
  }

  Future<ResolvedStream> _resolveInApp(String url) async {
    // 直播间链接（live.bilibili.com/<房间号>）：公开直播接口
    // 取 HLS/FLV 拉流地址，频道标 isLive 走直播门控。
    final roomId = extractBiliLiveRoomId(url);
    if (roomId != null) {
      final api = _BiliApi();
      final channels = await api.liveChannels(roomId);
      return ResolvedStream(channels: channels, sourceUrl: url);
    }
    var bvid = extractBvid(url);
    if (bvid == null && url.toLowerCase().contains('b23.tv')) {
      // 短链先在本机跟随跳转拿到真实地址，再提取 BV 号
      final real = await _followShortLink(url.trim());
      if (real != null) bvid = extractBvid(real);
    }
    if (bvid == null) {
      throw StreamSourceException(S.tr('没有在这条链接里找到 BV 号，请贴完整的 B 站视频链接。'));
    }
    final api = _BiliApi();
    final targetBvid = bvid;
    final view = await api.view(targetBvid);
    // 长合集（>20 集）：全集占位、点选按需解析，不再截断
    // 前 20 集（真机 140 集只解析前 20）。只预解析第 1 集
    // 保证即点即播，其余集名+时长占位，UI 点击时走
    // ?p=N 单集路径解析替换。显式 p= 仍只解该集。
    if (biliExplicitPart(url) == null && view.pages.length > 20) {
      final channels = <StreamChannel>[];
      var firstPartDiagnostics = '';
      try {
        final first = await collectBiliPartChannels(
          title: view.title,
          pages: [view.pages.first],
          totalParts: view.pages.length,
          fetch: (page) => api.playStream(
              page.bvid.isEmpty ? targetBvid : page.bvid, page.cid),
          explicitPart: true,
        );
        channels.addAll(first.channels);
        firstPartDiagnostics = first.diagnostics;
      } catch (_) {
        channels.add(biliPendingChannel(
            title: view.title, bvid: targetBvid, page: view.pages.first));
      }
      for (final page in view.pages.skip(1)) {
        channels.add(biliPendingChannel(
            title: view.title, bvid: targetBvid, page: page));
      }
      final note =
          S.tr('共 {total} 集，点选任意集解析播放', {'total': '${view.pages.length}'});
      final first = channels.first;
      channels[0] = StreamChannel(
        name: first.name,
        url: first.url,
        group: '哔哩哔哩 · $note',
        headers: first.headers,
        audioUrl: first.audioUrl,
        audioHeaders: first.audioHeaders,
        fallbackUrl: first.fallbackUrl,
        fallbackAudioUrl: first.fallbackAudioUrl,
        logo: first.logo,
        tvgId: first.tvgId,
        durationSec: first.durationSec,
        pendingSourceUrl: first.pendingSourceUrl,
      );
      return ResolvedStream(
          channels: channels,
          sourceUrl: url,
          diagnostics: firstPartDiagnostics);
    }
    // 多 P 部分成功：单集失败跳过并注明，不再一集失败
    // 整单全灭；全部失败才如实抛错。
    final selected =
        selectBiliPages(view.pages, explicitPart: biliExplicitPart(url));
    final result = await collectBiliPartChannels(
      title: view.title,
      pages: selected,
      totalParts: view.pages.length,
      fetch: (page) =>
          api.playStream(page.bvid.isEmpty ? targetBvid : page.bvid, page.cid),
      explicitPart: biliExplicitPart(url) != null,
    );
    return ResolvedStream(
        channels: result.channels,
        sourceUrl: url,
        diagnostics: result.diagnostics);
  }

  /// 手动跟随 b23.tv 跳转（最多 3 跳），返回最终地址；失败返回 null。
  Future<String?> _followShortLink(String url) async {
    var current = Uri.parse(url);
    for (var i = 0; i < 3; i++) {
      try {
        final req = http.Request('GET', current)..followRedirects = false;
        final res = await http.Response.fromStream(
          await req.send().timeout(const Duration(seconds: 10)),
        );
        final loc = res.headers['location'];
        if (res.statusCode >= 300 && res.statusCode < 400 && loc != null) {
          current = current.resolve(loc);
          continue;
        }
        return current.toString();
      } catch (_) {
        return null;
      }
    }
    return current.toString();
  }
}

/// B 站 CDN 播放所需的防盗链头（公开规则，非凭据）。
const Map<String, String> biliPlaybackHeaders = {
  'Referer': 'https://www.bilibili.com',
  'User-Agent': _BiliApi.ua,
};

/// 从任意粘贴文本中提取 BV 号（链接、分享文案里都行）。
String? extractBvid(String text) {
  final m = RegExp(r'BV[0-9A-Za-z]{10}').firstMatch(text);
  return m?.group(0);
}

/// 从 B 站直播间链接提取房间号（纯函数）：
/// live.bilibili.com/12345、live.bilibili.com/blanc/12345。
int? extractBiliLiveRoomId(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return null;
  final host = uri.host.toLowerCase();
  if (host != 'live.bilibili.com' && !host.endsWith('.live.bilibili.com')) {
    return null;
  }
  for (final seg in uri.pathSegments.reversed) {
    final id = int.tryParse(seg);
    if (id != null && id > 0) return id;
  }
  return null;
}

/// 解析 getRoomPlayInfo 直播接口 JSON（纯函数，可单测）：
/// 优先 HLS(ts) AVC（mpv 自适应、音画合一），其次 FLV；
/// HEVC 档作备选。未开播/加密/锁定如实报错，不绕过。
List<StreamChannel> parseBiliLiveChannels(
    Map<String, dynamic> json, int roomId) {
  final code = json['code'] is num ? (json['code'] as num).toInt() : -1;
  if (code != 0) {
    throw StreamSourceException(S.tr('B 站直播接口返回错误（代码 {c}）。', {'c': '$code'}));
  }
  final data = json['data'] is Map
      ? (json['data'] as Map).cast<String, dynamic>()
      : null;
  if (data == null) {
    throw StreamSourceException(S.tr('B 站直播接口返回了无法识别的数据，解析停止。'));
  }
  if (data['encrypted'] == true || data['is_locked'] == true) {
    throw StreamSourceException(S.tr('这个直播间已加密或被锁定，无法播放（不绕过权限）。'));
  }
  final liveStatus =
      data['live_status'] is num ? (data['live_status'] as num).toInt() : 0;
  if (liveStatus != 1) {
    throw StreamSourceException(S.tr('这个直播间当前未开播，开播后再贴链接试试。'));
  }
  final playurlInfo = data['playurl_info'] is Map
      ? (data['playurl_info'] as Map).cast<String, dynamic>()
      : null;
  final playurl = playurlInfo?['playurl'] is Map
      ? (playurlInfo!['playurl'] as Map).cast<String, dynamic>()
      : null;
  final streams =
      playurl?['stream'] is List ? playurl!['stream'] as List : const [];
  // (优先级, 地址)：HLS ts AVC < FLV AVC < HLS fmp4 < 其余
  final found = <(int, String)>[];
  for (final st in streams) {
    if (st is! Map) continue;
    final protocol = st['protocol_name']?.toString() ?? '';
    final formats = st['format'] is List ? st['format'] as List : const [];
    for (final fm in formats) {
      if (fm is! Map) continue;
      final format = fm['format_name']?.toString() ?? '';
      final codecs = fm['codec'] is List ? fm['codec'] as List : const [];
      for (final co in codecs) {
        if (co is! Map) continue;
        final codec = co['codec_name']?.toString() ?? '';
        final base = co['base_url']?.toString() ?? '';
        final infos =
            co['url_info'] is List ? co['url_info'] as List : const [];
        for (final info in infos) {
          if (info is! Map) continue;
          final host = info['host']?.toString() ?? '';
          final extra = info['extra']?.toString() ?? '';
          if (host.isEmpty || base.isEmpty) continue;
          final prio = switch ((protocol, format, codec)) {
            ('http_hls', 'ts', 'avc') => 0,
            ('http_stream', 'flv', 'avc') => 1,
            ('http_hls', _, 'avc') => 2,
            (_, _, 'avc') => 3,
            _ => 4,
          };
          found.add((prio, '$host$base$extra'));
        }
      }
    }
  }
  if (found.isEmpty) {
    throw StreamSourceException(S.tr('这个直播间没有给出可播放的拉流地址，可能需要登录或属于付费内容。'));
  }
  found.sort((a, b) => a.$1.compareTo(b.$1));
  final urls = <String>[];
  for (final (_, u) in found) {
    if (!urls.contains(u)) urls.add(u);
  }
  return [
    StreamChannel(
      name: S.tr('B站直播 · 房间 {id}', {'id': '$roomId'}),
      url: urls.first,
      group: S.tr('哔哩哔哩 · 直播'),
      headers: const {
        'Referer': 'https://live.bilibili.com',
        'User-Agent': _BiliApi.ua,
      },
      fallbackUrl: urls.length > 1 ? urls[1] : '',
      qualityLabel: S.tr('直播'),
      isLive: true,
    ),
  ];
}

/// WBI 签名器（纯函数，可单测）：与 bilibili-API-collect 公开规范一致。
class WbiSigner {
  WbiSigner._();

  static const List<int> _mixinTab = [
    46,
    47,
    18,
    2,
    53,
    8,
    23,
    32,
    15,
    50,
    10,
    31,
    58,
    3,
    45,
    35,
    27,
    43,
    5,
    49,
    33,
    9,
    42,
    19,
    29,
    28,
    14,
    39,
    12,
    38,
    41,
    13,
    37,
    48,
    7,
    16,
    24,
    55,
    40,
    61,
    26,
    17,
    0,
    1,
    60,
    51,
    30,
    4,
    22,
    25,
    54,
    21,
    56,
    59,
    6,
    63,
    57,
    62,
    11,
    36,
    20,
    34,
    44,
    52,
  ];

  /// 由 img_key + sub_key 按置换表生成 mixin key（取前 32 字符）。
  static String mixinKey(String imgKey, String subKey) {
    final raw = imgKey + subKey;
    final sb = StringBuffer();
    for (final i in _mixinTab) {
      if (i < raw.length) sb.write(raw[i]);
    }
    final s = sb.toString();
    return s.length > 32 ? s.substring(0, 32) : s;
  }

  /// 从 nav 接口返回的 img_url / sub_url 里取密钥文件名。
  static String keyFromUrl(String url) => url.split('/').last.split('.').first;

  /// 给参数加 wts 并计算 w_rid，返回签好的参数表。
  static Map<String, String> sign(
    Map<String, Object> params,
    String mixinKey, {
    required int wtsSeconds,
  }) {
    final all = <String, String>{
      for (final e in params.entries) e.key: _filter('${e.value}'),
      'wts': '$wtsSeconds',
    };
    final keys = all.keys.toList()..sort();
    final query =
        keys.map((k) => '$k=${Uri.encodeComponent(all[k]!)}').join('&');
    final wRid = md5.convert(utf8.encode(query + mixinKey)).toString();
    return {...all, 'w_rid': wRid};
  }

  /// WBI 规范要求从参数值里剔除 !'()* 五个字符。
  static String _filter(String v) => v.replaceAll(RegExp(r"[!'()*]"), '');
}

/// view 接口解析出的视频信息（一页一条）。
class BiliView {
  const BiliView({required this.title, required this.pages});
  final String title;
  final List<BiliPage> pages;
}

class BiliPage {
  const BiliPage(
      {required this.cid,
      required this.part,
      this.page = 0,
      this.durationSec = 0,
      this.bvid = ''});
  final int cid;
  final String part;

  /// 集序号（1 起，接口 page 字段；0=未知按列表序）。
  final int page;

  /// 该集时长（秒，接口 duration；0=未知）。
  final int durationSec;

  /// 该集自己的 BV 号（合集 ugc_season 每集不同；空=用稿件 BV）。
  final String bvid;
}

/// 解析 view 接口 JSON（纯函数，可单测）。
BiliView parseBiliView(Map<String, dynamic> json) {
  final code = json['code'] is num ? (json['code'] as num).toInt() : -1;
  if (code != 0) {
    throw StreamSourceException(switch (code) {
      -404 || 62002 => S.tr('这个视频不存在或不可见，可能已被删除或设为私密。'),
      -403 => S.tr('B 站拒绝了这次访问（-403），请稍后再试。'),
      _ => S.tr('B 站接口返回错误（代码 {c}）。', {'c': '$code'}),
    });
  }
  final rawData = json['data'];
  if (rawData is! Map) {
    throw StreamSourceException(S.tr('B 站接口返回了无法识别的数据，解析停止。'));
  }
  final data = rawData.cast<String, dynamic>();
  final title = (data['title'] is String ? data['title'] as String : '').trim();
  final pagesJson = data['pages'] is List ? data['pages'] as List : const [];
  final pages = <BiliPage>[];
  for (final p in pagesJson) {
    if (p is! Map) continue;
    final m = p.cast<String, dynamic>();
    final cid = m['cid'];
    if (cid is! num) continue;
    pages.add(BiliPage(
      cid: cid.toInt(),
      part: (m['part'] is String ? m['part'] as String : '').trim(),
      page: m['page'] is num ? (m['page'] as num).toInt() : pages.length + 1,
      durationSec: m['duration'] is num ? (m['duration'] as num).toInt() : 0,
    ));
  }
  // 合集（ugc_season）：每集是独立稿件，集名/cid/BV 在
  // sections[].episodes[] 里；集数多于 pages 时以合集为准，
  // 否则合集只能看到当前一集（与 140 集截断同类问题）。
  final season = data['ugc_season'];
  if (season is Map) {
    final episodes = <BiliPage>[];
    final sections = season['sections'];
    if (sections is List) {
      for (final sec in sections) {
        if (sec is! Map) continue;
        final eps = sec['episodes'];
        if (eps is! List) continue;
        for (final ep in eps) {
          if (ep is! Map) continue;
          final m = ep.cast<String, dynamic>();
          final cid = m['cid'];
          if (cid is! num) continue;
          episodes.add(BiliPage(
            cid: cid.toInt(),
            part: (m['title'] is String ? m['title'] as String : '').trim(),
            page: episodes.length + 1,
            durationSec:
                m['duration'] is num ? (m['duration'] as num).toInt() : 0,
            bvid: m['bvid'] is String ? m['bvid'] as String : '',
          ));
        }
      }
    }
    if (episodes.length > pages.length) {
      return BiliView(title: title, pages: episodes);
    }
  }
  if (pages.isEmpty) {
    // 极少数稿件 pages 缺失时退回顶层 cid
    final cid = data['cid'] is num ? (data['cid'] as num).toInt() : null;
    if (cid == null) {
      throw StreamSourceException(S.tr('没有读到这个视频的分集信息，解析停止。'));
    }
    pages.add(BiliPage(cid: cid, part: title));
  }
  return BiliView(title: title, pages: pages);
}

/// durl 的一个分段：长视频的单文件流会被切成多段顺序
/// 播放，只取第一段等于把视频截断（旧缺陷）。
class BiliSegment {
  const BiliSegment({
    required this.order,
    required this.url,
    this.backupUrls = const [],
    this.lengthMs = 0,
    this.sizeBytes = 0,
  });

  /// 段序（接口 order 字段，缺失时按出现顺序）。
  final int order;
  final String url;

  /// 本段的全部备选地址（接口 backup_url），按接口顺序。
  final List<String> backupUrls;
  final int lengthMs;
  final int sizeBytes;

  /// 本段完整候选链：主地址 + 全部 backup 镜像（去重保序）。
  /// 探针/备选都必须看整条链，只看主地址会让 backup 成为
  /// 不可达代码（Earstash 2026-12-18 教训 1：主镜像 403、
  /// backup 206 时旧逻辑直接失败）。
  List<String> get candidates {
    final out = <String>[];
    for (final u in [url, ...backupUrls]) {
      if (u.isNotEmpty && !out.contains(u)) out.add(u);
    }
    return out;
  }
}

/// 一个分集的完整单文件流：全部 durl 分段（按段序）。
class BiliPlayStream {
  const BiliPlayStream(this.segments, {this.diagnostics = ''});
  final List<BiliSegment> segments;

  /// 候选链探针诊断（host=status 逐候选，不含签名 URL），
  /// 供复制诊断定位是哪个镜像被拒。
  final String diagnostics;

  String get firstUrl => segments.first.url;
}

/// 解析 playurl 接口 JSON，取全部 durl 分段与每段的
/// backup_url 备选（纯函数，可单测）。没有 durl（只有
/// DASH / 无权播放）时如实抛错，绝不硬拼、绝不绕过；
/// 任一段没有可用地址也抛错——缺段的视频播到一半断掉
/// 比明确失败更糟（多 P 时该集会被跳过并注明）。
BiliPlayStream parseBiliPlayStream(Map<String, dynamic> json) {
  final code = json['code'] is num ? (json['code'] as num).toInt() : -1;
  if (code != 0) {
    throw StreamSourceException(
      S.tr('B 站没有给出播放地址（代码 {c}）。', {'c': '$code'}),
    );
  }
  final data = json['data'] is Map
      ? (json['data'] as Map).cast<String, dynamic>()
      : null;
  final durl = data?['durl'] is List ? data!['durl'] as List : null;
  if (durl == null || durl.isEmpty) {
    throw StreamSourceException(S.tr(
      '这个视频没有可直接播放的单文件流：可能需要登录、大会员或属于付费/地区限定内容。本工具不绕过权限，请用你有权限的官方方式观看。',
    ));
  }
  final segments = <BiliSegment>[];
  for (var i = 0; i < durl.length; i++) {
    final entry = durl[i];
    if (entry is! Map) {
      throw StreamSourceException(S.tr('B 站返回的播放地址为空，解析停止。'));
    }
    final m = entry.cast<String, dynamic>();
    // backup_url 可能是列表，也可能是单个字符串
    final backups = <String>[];
    final rawBackup = m['backup_url'];
    if (rawBackup is List) {
      for (final b in rawBackup) {
        if (b is String && b.isNotEmpty && !backups.contains(b)) {
          backups.add(b);
        }
      }
    } else if (rawBackup is String && rawBackup.isNotEmpty) {
      backups.add(rawBackup);
    }
    var url = m['url'] is String ? m['url'] as String : null;
    if (url == null || url.isEmpty) {
      // 主地址缺失时用第一个备选顶上，其余备选保留
      if (backups.isEmpty) {
        throw StreamSourceException(S.tr('B 站返回的播放地址为空，解析停止。'));
      }
      url = backups.removeAt(0);
    }
    backups.remove(url);
    segments.add(BiliSegment(
      order: (m['order'] is num ? (m['order'] as num).toInt() : null) ?? i + 1,
      url: url,
      backupUrls: backups,
      lengthMs: m['length'] is num ? (m['length'] as num).toInt() : 0,
      sizeBytes: m['size'] is num ? (m['size'] as num).toInt() : 0,
    ));
  }
  segments.sort((a, b) => a.order.compareTo(b.order));
  return BiliPlayStream(segments);
}

/// 解析 playurl 接口 JSON，取第一段地址（兼容旧调用；
/// 完整分段见 parseBiliPlayStream）。
String parseBiliPlayUrl(Map<String, dynamic> json) =>
    parseBiliPlayStream(json).firstUrl;

/// 候选探针：返回 HTTP 状态码，0=不可达/超时。注入以便单测。
typedef BiliCandidateProbe = Future<int> Function(String url);

/// 一条候选链的探针结果：可达候选排前（保原序）、不可达
/// 排后作备选；[diagnostic] 逐候选 host=status（不可达记
/// host=unreachable），绝不含签名 URL/路径。
class BiliChainProbeResult {
  const BiliChainProbeResult({
    required this.ordered,
    required this.diagnostic,
    required this.anyReachable,
  });
  final List<String> ordered;
  final String diagnostic;
  final bool anyReachable;
}

bool _biliCandidateReachable(int status) =>
    status == 200 || status == 206 || (status >= 300 && status < 400);

/// 探整条候选链（主地址 + 全部 backup 镜像），并发探、
/// 逐 host 记诊断（教训 1）。只探主地址时主镜像被本出口
/// 403、backup 本可播也会整集失败。
Future<BiliChainProbeResult> probeBiliCandidateChain(
  List<String> candidates,
  BiliCandidateProbe probe, {
  Duration deadline = const Duration(milliseconds: 2500),
}) async {
  // 不等最慢镜像：主地址可达立即收工；已有可达备选时
  // 最多等 deadline，慢镜像（如 akamai 超时）记 timeout
  // 仍保留作备选。旧版 Future.wait 等全部候选，21 集
  // 解析被单个慢镜像拖到 12s（2026-12-19 VM 实测）。
  final statuses = List<int?>.filled(candidates.length, null);
  final done = Completer<void>();
  var pending = candidates.length;
  void finish() {
    if (!done.isCompleted) done.complete();
  }

  void check() {
    if (pending == 0) return finish();
    if (statuses.isNotEmpty &&
        statuses.first != null &&
        _biliCandidateReachable(statuses.first!)) {
      finish();
    }
  }

  for (var i = 0; i < candidates.length; i++) {
    () async {
      try {
        statuses[i] = await probe(candidates[i]);
      } catch (_) {
        statuses[i] = 0;
      }
      pending--;
      check();
    }();
  }
  if (candidates.isEmpty) finish();
  await done.future.timeout(deadline, onTimeout: () {
    // 已有可达就收工；一个可达都没有则继续等全部探完
    // （或各自超时），避免把慢但可达误判全灭触发重解析。
    if (!statuses.any((s) => s != null && _biliCandidateReachable(s))) {
      return Future.wait([
        for (var i = 0; i < candidates.length; i++)
          if (statuses[i] == null)
            Future.doWhile(() async {
              await Future<void>.delayed(const Duration(milliseconds: 50));
              return statuses[i] == null;
            }),
      ]).then((_) {});
    }
  });
  final reachable = <String>[];
  final unknown = <String>[];
  final failed = <String>[];
  final diag = <String>[];
  for (var i = 0; i < candidates.length; i++) {
    final host = Uri.tryParse(candidates[i])?.host ?? 'unknown';
    final status = statuses[i];
    if (status == null) {
      diag.add('$host=timeout');
      unknown.add(candidates[i]);
    } else {
      diag.add(status == 0 ? '$host=unreachable' : '$host=$status');
      (_biliCandidateReachable(status) ? reachable : failed).add(candidates[i]);
    }
  }
  return BiliChainProbeResult(
    ordered: [...reachable, ...unknown, ...failed],
    diagnostic: diag.join(','),
    anyReachable: reachable.isNotEmpty,
  );
}

/// 解析一集并验证候选链（教训 1+3）：
/// 1. fetch 拿 durl 分段，逐段探整条候选链，可达镜像
///    顶到主地址位、其余可达作备选；
/// 2. 任一段全候选不可达时不原样重解析（同指纹只会重摇
///    同一镜像、还招 -412）——先 [resetGuest] 丢游客指纹/
///    WBI 密钥让镜像分配可变，只重置一次、重解析一次；
/// 3. 重置已用过或重解析后仍全不可达：如实抛错，带逐
///    host/status 诊断（无签名 URL）。公开游客路线不变，
///    不绕会员/地区/付费。
Future<BiliPlayStream> resolveBiliPlayStreamChain({
  required Future<BiliPlayStream> Function() fetch,
  required BiliCandidateProbe probe,
  required bool Function() resetGuest,
}) async {
  for (var attempt = 0; attempt < 2; attempt++) {
    final stream = await fetch();
    final results = await Future.wait(stream.segments
        .map((seg) => probeBiliCandidateChain(seg.candidates, probe)));
    final diagnostic =
        'bili-chain ${results.map((r) => r.diagnostic).join(' | ')}';
    if (results.every((r) => r.anyReachable)) {
      return BiliPlayStream(
        [
          for (var i = 0; i < stream.segments.length; i++)
            BiliSegment(
              order: stream.segments[i].order,
              url: results[i].ordered.first,
              backupUrls: results[i].ordered.skip(1).toList(),
              lengthMs: stream.segments[i].lengthMs,
              sizeBytes: stream.segments[i].sizeBytes,
            ),
        ],
        diagnostics: diagnostic,
      );
    }
    // 全候选不可达：丢指纹重摇镜像只做一次；重置机会
    // 已用掉就不再原样重解析，直接如实失败。
    if (attempt == 0 && resetGuest()) continue;
    throw StreamSourceException(S.tr(
      'B 站播放地址的全部镜像都无法连接（{d}），可能是当前网络出口被拒，请换网络或稍后再试。',
      {'d': diagnostic},
    ));
  }
  throw StateError('unreachable');
}

/// 多 P 收集结果：成功频道 + 被跳过的分集说明。
class BiliMultiPartResult {
  const BiliMultiPartResult({
    required this.channels,
    required this.skippedParts,
    required this.note,
    this.diagnostics = '',
  });

  /// 逐集候选链探针诊断汇总（host=status，无签名 URL）。
  final String diagnostics;

  final List<StreamChannel> channels;

  /// 失败被跳过的分集名（按原顺序）。
  final List<String> skippedParts;

  /// 给用户看的跳过说明；无跳过为空串。已附在首个
  /// 频道的 group 上（频道模型没有备注字段）。
  final String note;
}

/// 逐集收集播放频道（纯逻辑，fetch 可注入单测）：
/// 每集的全部 durl 分段各成一个频道（多段时名字带
/// 段序 i/n），每段第一个 backup_url 作频道备选地址
/// （其余备选保留在 BiliSegment 模型里，频道模型只有
/// 一个备选位）。单集失败跳过并记录，不拖垮整单；
/// 全部失败才抛错（带逐集原因）。
/// URL 里显式指定的分集 p=（纯函数）：p=25 表示只要
/// 第 25 集，即使超出默认前 20 集上限也要解析到。
int? biliExplicitPart(String url) {
  final uri = Uri.tryParse(url.trim());
  final p = int.tryParse(uri?.queryParameters['p'] ?? '');
  return (p != null && p > 0) ? p : null;
}

/// 分集选择（纯函数）：显式 p 只取该集（越界取空由
/// 调用方报错）；无显式取前 20 集封顶。
List<BiliPage> selectBiliPages(List<BiliPage> pages,
    {int? explicitPart, int cap = 20}) {
  if (explicitPart != null) {
    if (explicitPart > pages.length) return const [];
    return [pages[explicitPart - 1]];
  }
  return pages.take(cap).toList();
}

Future<BiliMultiPartResult> collectBiliPartChannels({
  required String title,
  required List<BiliPage> pages,
  required Future<BiliPlayStream> Function(BiliPage page) fetch,
  int? totalParts,
  int concurrency = 4,
  Duration deadline = const Duration(seconds: 45),
  bool explicitPart = false,
}) async {
  final multiPart = (totalParts ?? pages.length) > 1;
  // 并发封顶 + 总时限（P1）：20 集串行各 15s 最坏
  // 300s；并发 4 路、45s 到点未完成的集按跳过注明。
  final streams = List<BiliPlayStream?>.filled(pages.length, null);
  final errors = List<Object?>.filled(pages.length, null);
  final startedAt = DateTime.now();
  var nextIndex = 0;
  Future<void> worker() async {
    while (nextIndex < pages.length) {
      if (DateTime.now().difference(startedAt) > deadline) return;
      final i = nextIndex++;
      try {
        final remaining = deadline - DateTime.now().difference(startedAt);
        streams[i] = await fetch(pages[i])
            .timeout(remaining > Duration.zero ? remaining : Duration.zero);
      } catch (e) {
        errors[i] = e;
      }
    }
  }

  await Future.wait(List.generate(concurrency.clamp(1, 8), (_) => worker()));
  final channels = <StreamChannel>[];
  final skipped = <String>[];
  final failures = <String>[];
  for (var idx = 0; idx < pages.length; idx++) {
    final page = pages[idx];
    final stream = streams[idx];
    if (stream == null) {
      final partName = page.part.isEmpty ? 'cid ${page.cid}' : page.part;
      skipped.add(partName);
      final e = errors[idx];
      failures.add(e == null
          ? '$partName: ${S.tr('解析超时，已跳过')}'
          : '$partName: ${e is StreamSourceException ? e.message : e}');
      continue;
    }
    final baseName = multiPart ? '$title · ${page.part}' : title;
    for (var i = 0; i < stream.segments.length; i++) {
      final segment = stream.segments[i];
      channels.add(StreamChannel(
        name: stream.segments.length > 1
            ? '$baseName · ${i + 1}/${stream.segments.length}'
            : baseName,
        url: segment.url,
        group: '哔哩哔哩',
        headers: biliPlaybackHeaders,
        fallbackUrl: segment.backupUrls.isEmpty ? '' : segment.backupUrls.first,
        durationSec: page.durationSec,
      ));
    }
  }
  if (channels.isEmpty) {
    throw StreamSourceException(
        failures.isEmpty ? S.tr('没有读到这个视频的分集信息，解析停止。') : failures.join('；'));
  }
  final notes = <String>[];
  if (skipped.isNotEmpty) {
    notes.add(S.tr('已跳过 {n} 个分集：{parts}',
        {'n': '${skipped.length}', 'parts': skipped.join('、')}));
  }
  final total = totalParts ?? pages.length;
  if (total > pages.length && !explicitPart) {
    notes.add(S.tr(
        '共 {total} 集，只解析前 {n} 集', {'total': '$total', 'n': '${pages.length}'}));
  }
  final note = notes.join('；');
  if (note.isNotEmpty) {
    final first = channels.first;
    channels[0] = StreamChannel(
      name: first.name,
      url: first.url,
      group: '哔哩哔哩 · $note',
      headers: first.headers,
      audioUrl: first.audioUrl,
      audioHeaders: first.audioHeaders,
      fallbackUrl: first.fallbackUrl,
      fallbackAudioUrl: first.fallbackAudioUrl,
      logo: first.logo,
      tvgId: first.tvgId,
      durationSec: first.durationSec,
    );
  }
  final diagnostics = streams
      .whereType<BiliPlayStream>()
      .map((st) => st.diagnostics)
      .where((d) => d.isNotEmpty)
      .join('; ');
  return BiliMultiPartResult(
      channels: channels,
      skippedParts: skipped,
      note: note,
      diagnostics: diagnostics);
}

/// 长合集占位频道（纯函数）：集名+时长先行，源链接带
/// ?p=N，UI 点选时按需解析该集替换占位。
StreamChannel biliPendingChannel({
  required String title,
  required String bvid,
  required BiliPage page,
}) {
  final partNo = page.page > 0 ? page.page : 1;
  return StreamChannel(
    name: page.part.isEmpty ? '$title · 第 $partNo 集' : '$title · ${page.part}',
    url: '',
    group: '哔哩哔哩',
    headers: biliPlaybackHeaders,
    durationSec: page.durationSec,
    pendingSourceUrl:
        'https://www.bilibili.com/video/${page.bvid.isEmpty ? bvid : page.bvid}?p=$partNo',
  );
}

/// B 站公开接口的薄封装：游客指纹与 WBI 密钥只存内存、按需刷新。
class _BiliApi {
  static const String ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  String? _buvid3;
  String? _buvid4;
  String? _mixinKey;
  DateTime? _keyAt;

  /// 游客指纹重置只做一次（教训 3）：全候选不可达时丢
  /// buvid/WBI 密钥让镜像分配可变；多 P 共用本实例，
  /// 重置后其余集下次请求自动重新取指纹，已发出的请求
  /// 头不受影响。
  bool _guestResetDone = false;

  bool _resetGuestOnce() {
    if (_guestResetDone) return false;
    _guestResetDone = true;
    _buvid3 = null;
    _buvid4 = null;
    _mixinKey = null;
    _keyAt = null;
    return true;
  }

  Map<String, String> get _headers => {
        'User-Agent': ua,
        'Referer': 'https://www.bilibili.com',
        if (_buvid3 != null)
          'Cookie': 'buvid3=$_buvid3; buvid4=${_buvid4 ?? ''}',
      };

  Future<Map<String, dynamic>> _getJson(Uri uri) async {
    final res = await http
        .get(uri, headers: _headers)
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw StreamSourceException(
        S.tr('B 站接口请求失败：HTTP {c}。', {'c': '${res.statusCode}'}),
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(res.body);
    } catch (_) {
      throw StreamSourceException(S.tr('B 站接口返回了无法识别的数据，解析停止。'));
    }
    if (decoded is! Map<String, dynamic>) {
      throw StreamSourceException(S.tr('B 站接口返回了无法识别的数据，解析停止。'));
    }
    return decoded;
  }

  /// 游客指纹：B 站公开 spi 接口下发，仅内存保存（不落盘、不跨启动）。
  Future<void> _ensureBuvid() async {
    if (_buvid3 != null) return;
    try {
      final json = await _getJson(
        Uri.parse('https://api.bilibili.com/x/frontend/finger/spi'),
      );
      final data = json['data'] is Map
          ? (json['data'] as Map).cast<String, dynamic>()
          : null;
      _buvid3 = data?['b_3'] is String ? data!['b_3'] as String : null;
      _buvid4 = data?['b_4'] is String ? data!['b_4'] as String : null;
    } catch (_) {
      // 指纹拿不到不阻断：部分网络环境下无 buvid 也能读公开信息
    }
  }

  Future<String> _ensureMixinKey() async {
    final at = _keyAt;
    if (_mixinKey != null &&
        at != null &&
        DateTime.now().difference(at) < const Duration(hours: 3)) {
      return _mixinKey!;
    }
    await _ensureBuvid();
    final json = await _getJson(
      Uri.parse('https://api.bilibili.com/x/web-interface/nav'),
    );
    final data = json['data'] is Map
        ? (json['data'] as Map).cast<String, dynamic>()
        : null;
    final wbi = data?['wbi_img'] is Map
        ? (data!['wbi_img'] as Map).cast<String, dynamic>()
        : null;
    final imgUrl = wbi?['img_url'] is String ? wbi!['img_url'] as String : null;
    final subUrl = wbi?['sub_url'] is String ? wbi!['sub_url'] as String : null;
    if (imgUrl == null || subUrl == null) {
      throw StreamSourceException(S.tr('没有拿到 B 站的签名密钥，解析停止。'));
    }
    _mixinKey = WbiSigner.mixinKey(
      WbiSigner.keyFromUrl(imgUrl),
      WbiSigner.keyFromUrl(subUrl),
    );
    _keyAt = DateTime.now();
    return _mixinKey!;
  }

  Future<BiliView> view(String bvid) async {
    await _ensureBuvid();
    final json = await _getJson(Uri.https(
      'api.bilibili.com',
      '/x/web-interface/view',
      {'bvid': bvid},
    ));
    return parseBiliView(json);
  }

  Future<List<StreamChannel>> liveChannels(int roomId) async {
    await _ensureBuvid();
    final json = await _getJson(Uri.https(
      'api.live.bilibili.com',
      '/xlive/web-room/v2/index/getRoomPlayInfo',
      {
        'room_id': '$roomId',
        'protocol': '0,1',
        'format': '0,1,2',
        'codec': '0,1',
        'qn': '10000',
        'platform': 'web',
        'ptype': '8',
      },
    ));
    return parseBiliLiveChannels(json, roomId);
  }

  /// 候选镜像探针：与播放同头（Referer/UA 一致，教训 2）
  /// 的有界 Range 首字节请求，只回状态码（0=不可达）。
  Future<int> _probeCandidate(String url) async {
    try {
      final req = http.Request('GET', Uri.parse(url))
        ..followRedirects = false
        ..headers.addAll({...biliPlaybackHeaders, 'Range': 'bytes=0-4095'});
      final res = await req.send().timeout(const Duration(milliseconds: 2500));
      final status = res.statusCode;
      try {
        await res.stream.first.timeout(const Duration(seconds: 1));
      } catch (_) {
        // 空体/已取消：状态码已拿到即可
      }
      return status;
    } catch (_) {
      return 0;
    }
  }

  Future<BiliPlayStream> playStream(String bvid, int cid) {
    return resolveBiliPlayStreamChain(
      fetch: () => _fetchPlayStream(bvid, cid),
      probe: _probeCandidate,
      resetGuest: _resetGuestOnce,
    );
  }

  Future<BiliPlayStream> _fetchPlayStream(String bvid, int cid) async {
    final mixin = await _ensureMixinKey();
    final signed = WbiSigner.sign(
      {'bvid': bvid, 'cid': cid, 'qn': 80, 'fnval': 1, 'fnver': 0, 'fourk': 1},
      mixin,
      wtsSeconds: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    final json = await _getJson(Uri.https(
      'api.bilibili.com',
      '/x/player/wbi/playurl',
      signed,
    ));
    return parseBiliPlayStream(json);
  }
}
