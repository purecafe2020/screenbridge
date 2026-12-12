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
    try {
      return await _resolveInApp(url);
    } on StreamSourceException catch (e) {
      // App 内直解失败（风控/地区/只有 DASH 等）→ 转交用户自己的
      // 解析服务再试；没有配置或同样失败才抛原始诚实错误。
      return resolveViaBackendOrThrow(url, e);
    }
  }

  Future<ResolvedStream> _resolveInApp(String url) async {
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
    final view = await api.view(bvid);
    final channels = <StreamChannel>[];
    for (final page in view.pages.take(20)) {
      final playUrl = await api.playUrl(bvid, page.cid);
      channels.add(StreamChannel(
        name: view.pages.length > 1 ? '${view.title} · ${page.part}' : view.title,
        url: playUrl,
        group: '哔哩哔哩',
        headers: biliPlaybackHeaders,
      ));
    }
    return ResolvedStream(channels: channels, sourceUrl: url);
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

/// WBI 签名器（纯函数，可单测）：与 bilibili-API-collect 公开规范一致。
class WbiSigner {
  WbiSigner._();

  static const List<int> _mixinTab = [
    46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35, 27, 43, 5,
    49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13, 37, 48, 7, 16, 24,
    55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4, 22, 25, 54, 21, 56, 59, 6, 63,
    57, 62, 11, 36, 20, 34, 44, 52,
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
  static String keyFromUrl(String url) =>
      url.split('/').last.split('.').first;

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
  static String _filter(String v) =>
      v.replaceAll(RegExp(r"[!'()*]"), '');
}

/// view 接口解析出的视频信息（一页一条）。
class BiliView {
  const BiliView({required this.title, required this.pages});
  final String title;
  final List<BiliPage> pages;
}

class BiliPage {
  const BiliPage({required this.cid, required this.part});
  final int cid;
  final String part;
}

/// 解析 view 接口 JSON（纯函数，可单测）。
BiliView parseBiliView(Map<String, dynamic> json) {
  final code = json['code'] as int? ?? -1;
  if (code != 0) {
    throw StreamSourceException(switch (code) {
      -404 || 62002 => S.tr('这个视频不存在或不可见，可能已被删除或设为私密。'),
      -403 => S.tr('B 站拒绝了这次访问（-403），请稍后再试。'),
      _ => S.tr('B 站接口返回错误（代码 {c}）。', {'c': '$code'}),
    });
  }
  final data = json['data'] as Map<String, dynamic>;
  final title = (data['title'] as String? ?? '').trim();
  final pagesJson = (data['pages'] as List?) ?? const [];
  final pages = <BiliPage>[];
  for (final p in pagesJson) {
    final m = p as Map<String, dynamic>;
    pages.add(BiliPage(
      cid: (m['cid'] as num).toInt(),
      part: (m['part'] as String? ?? '').trim(),
    ));
  }
  if (pages.isEmpty) {
    // 极少数稿件 pages 缺失时退回顶层 cid
    final cid = (data['cid'] as num?)?.toInt();
    if (cid == null) {
      throw StreamSourceException(S.tr('没有读到这个视频的分集信息，解析停止。'));
    }
    pages.add(BiliPage(cid: cid, part: title));
  }
  return BiliView(title: title, pages: pages);
}

/// 解析 playurl 接口 JSON，取单文件流地址（纯函数，可单测）。
/// 没有 durl（只有 DASH / 无权播放）时如实抛错，绝不硬拼、绝不绕过。
String parseBiliPlayUrl(Map<String, dynamic> json) {
  final code = json['code'] as int? ?? -1;
  if (code != 0) {
    throw StreamSourceException(
      S.tr('B 站没有给出播放地址（代码 {c}）。', {'c': '$code'}),
    );
  }
  final data = json['data'] as Map<String, dynamic>?;
  final durl = data?['durl'] as List?;
  if (durl == null || durl.isEmpty) {
    throw StreamSourceException(S.tr(
      '这个视频没有可直接播放的单文件流：可能需要登录、大会员或属于付费/地区限定内容。本工具不绕过权限，请用你有权限的官方方式观看。',
    ));
  }
  final first = durl.first as Map<String, dynamic>;
  final url = first['url'] as String?;
  if (url == null || url.isEmpty) {
    throw StreamSourceException(S.tr('B 站返回的播放地址为空，解析停止。'));
  }
  return url;
}

/// B 站公开接口的薄封装：游客指纹与 WBI 密钥只存内存、按需刷新。
class _BiliApi {
  static const String ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  String? _buvid3;
  String? _buvid4;
  String? _mixinKey;
  DateTime? _keyAt;

  Map<String, String> get _headers => {
        'User-Agent': ua,
        'Referer': 'https://www.bilibili.com',
        if (_buvid3 != null) 'Cookie': 'buvid3=$_buvid3; buvid4=${_buvid4 ?? ''}',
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
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  /// 游客指纹：B 站公开 spi 接口下发，仅内存保存（不落盘、不跨启动）。
  Future<void> _ensureBuvid() async {
    if (_buvid3 != null) return;
    try {
      final json = await _getJson(
        Uri.parse('https://api.bilibili.com/x/frontend/finger/spi'),
      );
      final data = json['data'] as Map<String, dynamic>?;
      _buvid3 = data?['b_3'] as String?;
      _buvid4 = data?['b_4'] as String?;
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
    final data = json['data'] as Map<String, dynamic>?;
    final wbi = data?['wbi_img'] as Map<String, dynamic>?;
    final imgUrl = wbi?['img_url'] as String?;
    final subUrl = wbi?['sub_url'] as String?;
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

  Future<String> playUrl(String bvid, int cid) async {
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
    return parseBiliPlayUrl(json);
  }
}
