import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'hls_recorder.dart' show StreamChannel;

/// 解析结果缓存：成功解析出的频道列表按源链接缓存，重复打开
/// 同一链接时不必重新解析（平台直链常带签名、几小时内有效，
/// 重新解析既慢又可能撞平台限流）。
///
/// 为什么不直接缓存 stream_resolver.dart 的 ResolvedStream：
/// stream_resolver 导入全部平台解析器（且它们反向导入它，
/// 已是循环导入），本模块若再导入它会把整条解析链拖进来，
/// 且日后把缓存接进 stream_resolver 时必成新环。故本模块只
/// 依赖 hls_recorder 的 StreamChannel，自带同形的
/// [CachedResolvedStream]；接线处一行互转即可：
/// `ResolvedStream(channels: c.channels, sourceUrl: c.sourceUrl)`。
///
/// 边界与取舍：
/// - 只缓存成功结果：空频道列表不缓存。put 不降级：旧条目
///   仍新鲜时，新结果不可缓存（已过期/为空）或质量明显更差
///   （如这次只拿到 360p、上次是已验证可播的 1080p）都不
///   覆盖旧条目——解析本身有波动，缓存的意义就是不让一次
///   坏运气毁掉已证明可用的结果（2026-12-15 真机反馈：
///   这次成功下次失败、感觉不稳定，根因之一即此）。
/// - 已证明可播（proven，位置真实推进过）的条目受保护：
///   瞬时播放错误（网络/代理/解码）不失效它；只有直链
///   明确已死（403/404/410）且连续两次才失效。
/// - 无过期信息的默认 TTL 到期不直接删除：保留一段宽限期
///   作 stale 兜底——重新解析失败时宁可用可能仍活的旧
///   直链，也不要直接报错。带签名过期的条目到期即真死，
///   不作兜底。临近到期（nearExpiry）同样先重解析、失败
///   回退缓存。
/// - TTL 跟随直链自身过期时间（见 [cacheTtlFor]）：签名直链
///   过期后缓存绝不返回；无过期信息的默认 30 分钟、IPTV
///   播单（多频道）10 分钟；最长 6 小时。
/// - 不落盘任何凭据头：Cookie / Set-Cookie / Authorization /
///   Proxy-Authorization 在存入与读入时都剥掉（Referer / UA
///   等防盗链头保留）。源链接与频道地址本身原样保存（与
///   play_history 一致），内嵌凭据的播单地址请知悉这一点。
/// - 持久化：应用支持目录单个 JSON 文件，原子写（临时文件
///   + rename）；文件损坏/形状不对时按空缓存处理，绝不抛错。
/// - 容量：最多 [kResolvedCacheMaxEntries] 条、序列化后约
///   [kResolvedCacheMaxBytes] 字节，超限按 LRU 淘汰（get
///   命中会刷新新近度并落盘）；单条本身超限则不缓存。
/// - 全部方法 best-effort：IO 失败只降级为未命中/未保存，
///   不向调用方抛错——缓存坏了不能拖垮解析主流程。

/// 缓存条目上限。
const int kResolvedCacheMaxEntries = 50;

/// 缓存文件序列化字节上限（约 2 MB）。
const int kResolvedCacheMaxBytes = 2 * 1024 * 1024;

/// 无过期信息时的默认 TTL（单视频解析结果）。
const Duration kResolvedCacheDefaultTtl = Duration(minutes: 30);

/// 无过期信息时 IPTV 播单的默认 TTL（播单内容变得快）。
const Duration kResolvedCachePlaylistTtl = Duration(minutes: 10);

/// 频道数达到此值视为播单（单视频解析通常只有 1 条频道）。
const int kResolvedCachePlaylistThreshold = 5;

/// TTL 上限：直链有效期再长也只缓存这么久。
const Duration kResolvedCacheMaxTtl = Duration(hours: 6);

/// 过期安全余量：直链到期前这么久就停止返回，避免
/// 刚打开就过期、播放中途断流。
const Duration kResolvedCacheExpirySafety = Duration(seconds: 60);

/// 临近到期窗口：剩余有效期短于此值时先尝试重新解析，
/// 失败再回退用缓存（stale-while-revalidate）。
const Duration kResolvedCacheNearExpiryWindow = Duration(minutes: 10);

/// 默认 TTL（无签名过期信息）到期后的 stale 宽限期：
/// 期间条目保留作重解析失败时的兜底，之后才真正删除。
const Duration kResolvedCacheStaleGrace = Duration(hours: 24);

/// 缓存条目新鲜度。
enum CacheFreshness {
  /// 新鲜，直接用。
  fresh,

  /// 临近到期：先重解析，失败回退用它。
  nearExpiry,

  /// 默认 TTL 已到期但在宽限期内：先重解析，失败回退用它。
  stale,
}

/// [ResolvedStreamCache.lookup] 的结果。
class CacheLookup {
  const CacheLookup(this.result, this.freshness, {this.proven = false});
  final CachedResolvedStream result;
  final CacheFreshness freshness;

  /// 该条目是否已被真实播放证明可用。
  final bool proven;
}

/// 播放错误是否证明直链已死（纯函数）：只有明确的
/// 403/404/410 才算；超时/握手/解码/缓冲类瞬时错误
/// 不算——那些多是网络或出口问题，直链本身可能完好，
/// 据此失效缓存只会让下次被迫重新解析、放大不稳定。
bool isStreamDeadError(String error) {
  final e = error.toLowerCase();
  return e.contains('403') ||
      e.contains('forbidden') ||
      e.contains('404') ||
      e.contains('not found') ||
      e.contains('410') ||
      e.contains('gone');
}

/// 地址带已知水印标记（纯函数）：playwm/logo_name/
/// wm_video。带水印缓存条目降级重解析（无水印优先），
/// 重解析失败仍可作兜底，不直接删除。
bool hasWatermarkMarker(String url) {
  final u = url.toLowerCase();
  return u.contains('/playwm/') ||
      u.contains('playwm?') ||
      u.contains('logo_name=') ||
      u.contains('wm_video');
}

/// 频道列表质量分（纯函数，越大越好）：最高清晰度为主，
/// 频道数/合流/备选为辅。put 防降级与备选合并用。
int channelQualityScore(List<StreamChannel> channels) {
  var bestHeight = 0;
  var bonus = 0;
  for (final c in channels) {
    for (final m in RegExp(r'(\d{3,4})\s*p', caseSensitive: false)
        .allMatches(c.name)) {
      final h = int.tryParse(m.group(1)!) ?? 0;
      if (h > bestHeight) bestHeight = h;
    }
    if (c.hasSeparateAudio) bonus += 2;
    if (c.fallbackUrl.isNotEmpty) bonus += 2;
    // 带水印主址重罚：新解析的无水印结果必须能覆盖
    // 旧带水印条目，哪怕清晰度略低。
    if (hasWatermarkMarker(c.url)) bonus -= 100000;
  }
  final countBonus = channels.length > 20 ? 20 : channels.length;
  return bestHeight * 100 + countBonus + bonus;
}

/// 一次成功解析的结果（与 ResolvedStream 同形，见文件头说明）。
class CachedResolvedStream {
  const CachedResolvedStream(
      {required this.channels, this.sourceUrl = '', this.diagnostics = ''});

  final List<StreamChannel> channels;
  final String sourceUrl;

  /// 解析诊断（逐客户端结果等）：缓存命中时也要能进复制
  /// 日志，否则命中后失败无从定位是哪家客户端签发的地址。
  final String diagnostics;
}

final RegExp _youtubeIdPattern = RegExp(r'^[A-Za-z0-9_-]{11}$');

const Set<String> _trackingParams = {
  'fbclid', 'gclid', 'spm', 'igsh', 'igshid', 'mibextid',
  'share_id', 'share_source', 'share_medium', 'share_plat',
  'share_session_id', 'share_tag', 'vd_source', 'unique_k',
  'ref_src', 'ref_url', 'si', 'feature',
};
const Set<String> _expiryParams = {'expire', 'expires', 'exp', 'deadline'};
const Set<String> _sensitiveHeaders = {
  'cookie',
  'set-cookie',
  'authorization',
  'proxy-authorization',
};
const Set<String> _cacheableSchemes = {'http', 'https', 'rtmp', 'rtsp'};

/// 把源链接规范化成缓存键（纯函数）。
///
/// - scheme / host 小写、默认端口去掉、fragment 去掉；
/// - 跟踪参数去掉（utm_*、fbclid、gclid、spm），其余查询
///   参数保留并按名排序（参数顺序不同视为同一链接）；
/// - YouTube 视频链接（watch / youtu.be / shorts / live /
///   embed / v，含 m. / music. 等子域）统一成 `youtube:<id>`，
///   分享时带的参数（si、list、t 等）不影响命中；
/// - 非 http/https/rtmp/rtsp 或无 host 的输入（粘贴的清单
///   文本、裸 ID 等）返回空串，表示不可缓存。
String normalizeCacheKey(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return '';
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return '';
  final scheme = uri.scheme.toLowerCase();
  if (!_cacheableSchemes.contains(scheme)) return '';
  var host = uri.host.toLowerCase();
  if (host.isEmpty) return '';
  if (host.startsWith('www.')) host = host.substring(4);

  final youtubeId = _youtubeVideoId(uri, host);
  if (youtubeId != null) return 'youtube:$youtubeId';

  // X/Twitter: /user/status/ID/video/1 与 /user/status/ID 同一视频
  var path = uri.path;
  if (host == 'x.com' || host == 'twitter.com' || host.endsWith('.x.com')) {
    final m = RegExp(r'^(/[^/]+/status/\d+)(?:/.*)?$').firstMatch(path);
    if (m != null) path = m.group(1)!;
  }
  if (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }

  final params = <(String, String)>[];
  uri.queryParametersAll.forEach((name, values) {
    final lower = name.toLowerCase();
    if (lower.startsWith('utm_') || _trackingParams.contains(lower)) return;
    // B 站默认分 P p=1 与不带 p 同一视频；p>1 是不同内容保留
    if (host.endsWith('bilibili.com') &&
        lower == 'p' &&
        values.every((v) => v == '1')) {
      return;
    }
    // X 分享参数 s/t 不改变视频身份
    if ((host == 'x.com' || host == 'twitter.com') &&
        (lower == 's' || lower == 't')) {
      return;
    }
    for (final value in values) {
      params.add((name, value));
    }
  });
  params.sort((a, b) {
    final byName = a.$1.compareTo(b.$1);
    return byName != 0 ? byName : a.$2.compareTo(b.$2);
  });

  final buf = StringBuffer('$scheme://');
  if (uri.userInfo.isNotEmpty) buf.write('${uri.userInfo}@');
  buf.write(host.contains(':') ? '[$host]' : host);
  if (uri.hasPort) buf.write(':${uri.port}');
  buf.write(path.isEmpty ? '/' : path);
  if (params.isNotEmpty) {
    buf.write('?');
    buf.write(params
        .map((p) =>
            '${Uri.encodeQueryComponent(p.$1)}=${Uri.encodeQueryComponent(p.$2)}')
        .join('&'));
  }
  return buf.toString();
}

/// 只认 YouTube 域名下的视频 ID（其它站点 ?v= 不冒充，
/// 避免跨站撞键）。本地实现，不导入 youtube_resolver。
String? _youtubeVideoId(Uri uri, String host) {
  final isShort = host == 'youtu.be' || host.endsWith('.youtu.be');
  final isYoutube = host == 'youtube.com' ||
      host.endsWith('.youtube.com') ||
      host == 'youtube-nocookie.com' ||
      host.endsWith('.youtube-nocookie.com');
  if (!isShort && !isYoutube) return null;
  bool valid(String? s) => s != null && _youtubeIdPattern.hasMatch(s);
  final segments = uri.pathSegments;
  if (isShort) {
    return segments.isNotEmpty && valid(segments.first) ? segments.first : null;
  }
  final v = uri.queryParameters['v'];
  if (valid(v)) return v;
  if (segments.length >= 2 &&
      const {'shorts', 'live', 'embed', 'v'}.contains(segments[0]) &&
      valid(segments[1])) {
    return segments[1];
  }
  return null;
}

/// 频道列表里所有直链（主址 / 声音轨 / 备选 / 备选声音轨）
/// 中最早的过期时刻（纯函数）；找不到返回 null。
///
/// 识别查询参数 expire / expires / exp / deadline（B 站
/// playurl 用 deadline），值为 epoch 秒或毫秒。明显不是
/// epoch 的值（相对秒数、年份离谱）忽略，避免把
/// `expires=3600` 这类相对时长误判成 1970 年已过期。
DateTime? streamExpiryOf(List<StreamChannel> channels) {
  DateTime? earliest;
  for (final channel in channels) {
    for (final raw in [
      channel.url,
      channel.audioUrl,
      channel.fallbackUrl,
      channel.fallbackAudioUrl,
    ]) {
      if (raw.isEmpty) continue;
      final uri = Uri.tryParse(raw);
      if (uri == null) continue;
      uri.queryParametersAll.forEach((name, values) {
        final lower = name.toLowerCase();
        // fbcdn 签名地址过期在 oe=（十六进制 epoch 秒）
        if (lower == 'oe') {
          for (final value in values) {
            final secs = int.tryParse(value.trim(), radix: 16);
            if (secs == null) continue;
            final expiry = _parseEpoch('$secs');
            if (expiry != null &&
                (earliest == null || expiry.isBefore(earliest!))) {
              earliest = expiry;
            }
          }
          return;
        }
        if (!_expiryParams.contains(lower)) return;
        for (final value in values) {
          final expiry = _parseEpoch(value);
          if (expiry == null) continue;
          if (earliest == null || expiry.isBefore(earliest!)) {
            earliest = expiry;
          }
        }
      });
    }
  }
  return earliest;
}

/// epoch 秒/毫秒 → 时刻；只接受 2000–2100 年之间的值。
DateTime? _parseEpoch(String raw) {
  final n = num.tryParse(raw.trim());
  if (n == null) return null;
  // 2000-01-01 ~ 2100-01-01 的 epoch 秒 / 毫秒区间不重叠，
  // 按量级区分单位。
  if (n >= 946684800000 && n <= 4102444800000) {
    return DateTime.fromMillisecondsSinceEpoch(n.toInt(), isUtc: true);
  }
  if (n >= 946684800 && n <= 4102444800) {
    return DateTime.fromMillisecondsSinceEpoch(n.toInt() * 1000, isUtc: true);
  }
  return null;
}

/// 这批频道能缓存多久（纯函数）；返回 null 表示不要缓存。
///
/// - 直链带过期时间：TTL = 最早过期 − [kResolvedCacheExpirySafety]
///   − now，已过期（或只剩安全余量内）不缓存，上限
///   [kResolvedCacheMaxTtl]；
/// - 无过期信息：播单（频道数 ≥ [kResolvedCachePlaylistThreshold]）
///   [kResolvedCachePlaylistTtl]，否则 [kResolvedCacheDefaultTtl]；
/// - 空频道列表不缓存。
/// 直播频道缓存上限：直播直链签名/房间状态变得快，
/// 长缓存会播到已结束/已换址的直播。
const Duration kResolvedCacheLiveTtl = Duration(minutes: 5);

Duration? cacheTtlFor(List<StreamChannel> channels, {required DateTime now}) {
  if (channels.isEmpty) return null;
  if (channels.any((c) => c.effectiveIsLive)) {
    final ttl = _ttlFor(
      channelCount: channels.length,
      expiry: streamExpiryOf(channels),
      now: now,
    );
    if (ttl == null) return null;
    return ttl > kResolvedCacheLiveTtl ? kResolvedCacheLiveTtl : ttl;
  }
  return _ttlFor(
    channelCount: channels.length,
    expiry: streamExpiryOf(channels),
    now: now,
  );
}

Duration? _ttlFor({
  required int channelCount,
  required DateTime? expiry,
  required DateTime now,
}) {
  if (expiry != null) {
    final ttl = expiry.subtract(kResolvedCacheExpirySafety).difference(now);
    if (ttl <= Duration.zero) return null;
    return ttl > kResolvedCacheMaxTtl ? kResolvedCacheMaxTtl : ttl;
  }
  return channelCount >= kResolvedCachePlaylistThreshold
      ? kResolvedCachePlaylistTtl
      : kResolvedCacheDefaultTtl;
}

/// 解析结果缓存本体。时钟与目录可注入（测试用）；默认存
/// 应用支持目录。所有操作串行化，进程内并发调用安全。
class ResolvedStreamCache {
  ResolvedStreamCache({
    DateTime Function()? clock,
    Future<Directory> Function()? directoryProvider,
    this.maxEntries = kResolvedCacheMaxEntries,
    this.maxBytes = kResolvedCacheMaxBytes,
  })  : _clock = clock ?? DateTime.now,
        _directoryProvider =
            directoryProvider ?? getApplicationSupportDirectory {
    assert(maxEntries > 0);
    assert(maxBytes > 0);
  }

  /// 全局单例（接线时用）；测试请自建实例注入时钟/目录。
  static final ResolvedStreamCache instance = ResolvedStreamCache();

  static const String fileName = '.sb_resolved_stream_cache.json';

  final int maxEntries;
  final int maxBytes;
  final DateTime Function() _clock;
  final Future<Directory> Function() _directoryProvider;

  /// key → 条目，迭代顺序即 LRU → MRU。
  final LinkedHashMap<String, _CacheEntry> _entries = LinkedHashMap();
  bool _loaded = false;
  int _writeSeq = 0;
  Future<void> _tail = Future<void>.value();

  /// 查缓存并报告新鲜度：fresh 直接用；nearExpiry/stale
  /// 应先重解析、失败回退用它；未命中/真死/超宽限返回 null。
  Future<CacheLookup?> lookup(String url) {
    return _serialized(() async {
      final key = normalizeCacheKey(url);
      if (key.isEmpty) return null;
      await _ensureLoaded();
      final entry = _entries[key];
      if (entry == null) return null;
      final nowMs = _clock().millisecondsSinceEpoch;
      final freshness = entry.freshnessAt(nowMs);
      if (freshness == null) {
        _entries.remove(key);
        await _persist();
        return null;
      }
      _entries.remove(key);
      _entries[key] = entry;
      await _persist();
      // 带水印条目不算 fresh：先重解析找无水印档，
      // 失败回退用它（nearExpiry 语义）。
      final effectiveFreshness =
          freshness == CacheFreshness.fresh &&
                  entry.channels.any((c) => hasWatermarkMarker(c.url))
              ? CacheFreshness.nearExpiry
              : freshness;
      return CacheLookup(
        CachedResolvedStream(
          channels: entry.channels,
          sourceUrl: entry.sourceUrl,
          diagnostics: entry.diagnostics,
        ),
        effectiveFreshness,
        proven: entry.proven,
      );
    });
  }

  /// 查缓存：只返回新鲜（含临近到期）条目；stale 兜底请用
  /// [lookup]。未命中/已过期/不可缓存返回 null。
  Future<CachedResolvedStream?> get(String url) async {
    final hit = await lookup(url);
    if (hit == null || hit.freshness == CacheFreshness.stale) return null;
    return hit.result;
  }

  /// 存入一次成功解析。防降级：旧条目仍新鲜时，新结果
  /// 不可缓存（已过期/为空）或质量明显更差都不覆盖旧条目；
  /// 新旧主址不同且新结果无备选时，旧主址降为备选保留
  /// （alternates 不丢）。旧条目已 stale/真死则正常替换。
  ///
  /// TTL 的过期扫描除频道直链外还看 [url] 与
  /// [CachedResolvedStream.sourceUrl] 本身：单流 HLS 占位
  /// 频道（url 为空、播源地址）时，签名过期在源地址上。
  Future<void> put(String url, CachedResolvedStream result) {
    return _serialized(() async {
      final key = normalizeCacheKey(url);
      if (key.isEmpty) return;
      await _ensureLoaded();
      final now = _clock();
      final nowMs = now.millisecondsSinceEpoch;
      final sourceUrl = result.sourceUrl.isNotEmpty ? result.sourceUrl : url;
      Duration? ttl;
      var hardExpiry = false;
      if (result.channels.isNotEmpty) {
        final expiry = streamExpiryOf([
          ...result.channels,
          StreamChannel(name: '', url: url),
          if (sourceUrl != url) StreamChannel(name: '', url: sourceUrl),
        ]);
        hardExpiry = expiry != null;
        ttl = _ttlFor(
          channelCount: result.channels.length,
          expiry: expiry,
          now: now,
        );
      }
      final old = _entries[key];
      final oldFresh =
          old != null && old.freshnessAt(nowMs) == CacheFreshness.fresh;
      if (ttl == null) {
        // 新结果不可缓存：旧条目还新鲜就留着（一次坏解析
        // 不毁好缓存）；旧条目也已死才清掉。
        if (old != null && !oldFresh && old.freshnessAt(nowMs) == null) {
          _entries.remove(key);
          await _persist();
        }
        return;
      }
      var channels =
          result.channels.map(_sanitizedChannel).toList(growable: false);
      var proven = false;
      if (old != null && oldFresh) {
        final oldScore = channelQualityScore(old.channels);
        final newScore = channelQualityScore(channels);
        if (old.proven && newScore < oldScore) {
          // 已验证可播的好条目不被更差的新解析降级；
          // 新主址若不同，补进旧条目备选（若备选为空）。
          final merged = _withAlternate(old.channels, channels);
          if (merged != null) {
            _entries.remove(key);
            _entries[key] = old.copyWith(channels: merged);
            await _persist();
          }
          return;
        }
        proven = old.proven &&
            channels.isNotEmpty &&
            old.channels.isNotEmpty &&
            channels.first.url == old.channels.first.url;
        // alternates 合并：新结果无备选、旧主址不同 → 旧主址作备选
        channels = _withAlternate(channels, old.channels) ?? channels;
      }
      _entries.remove(key);
      _entries[key] = _CacheEntry(
        key: key,
        sourceUrl: sourceUrl,
        diagnostics: result.diagnostics,
        storedAtMs: nowMs,
        expiresAtMs: now.add(ttl).millisecondsSinceEpoch,
        hardExpiry: hardExpiry,
        proven: proven,
        channels: List<StreamChannel>.unmodifiable(channels),
      );
      _enforceCaps();
      await _persist();
    });
  }

  /// 把 [alternate] 的首频道主址补进 [base] 首频道的备选位
  /// （base 备选为空且主址不同时）；无需合并返回 null。
  List<StreamChannel>? _withAlternate(
      List<StreamChannel> base, List<StreamChannel> alternate) {
    if (base.isEmpty || alternate.isEmpty) return null;
    final first = base.first;
    final alt = alternate.first;
    if (first.fallbackUrl.isNotEmpty ||
        alt.url.isEmpty ||
        alt.url == first.url) {
      return null;
    }
    return List<StreamChannel>.unmodifiable([
      StreamChannel(
        name: first.name,
        url: first.url,
        group: first.group,
        logo: first.logo,
        tvgId: first.tvgId,
        headers: first.headers,
        audioUrl: first.audioUrl,
        audioHeaders: first.audioHeaders,
        fallbackUrl: alt.url,
        fallbackAudioUrl: alt.audioUrl,
        durationSec: first.durationSec,
        pendingSourceUrl: first.pendingSourceUrl,
        qualityLabel: first.qualityLabel,
      ),
      ...base.skip(1),
    ]);
  }

  /// 标记该链接的缓存条目已被真实播放证明可用（位置推进）。
  /// proven 条目受失效保护；无签名过期的条目顺带续期
  /// （播放成功证明直链此刻还活着）。
  Future<void> markProven(String url) {
    return _serialized(() async {
      final key = normalizeCacheKey(url);
      if (key.isEmpty) return;
      await _ensureLoaded();
      final entry = _entries[key];
      if (entry == null) return;
      final nowMs = _clock().millisecondsSinceEpoch;
      var expiresAtMs = entry.expiresAtMs;
      if (!entry.hardExpiry) {
        final ttl = entry.channels.length >= kResolvedCachePlaylistThreshold
            ? kResolvedCachePlaylistTtl
            : kResolvedCacheDefaultTtl;
        final extended = nowMs + ttl.inMilliseconds;
        if (extended > expiresAtMs) expiresAtMs = extended;
      }
      if (entry.proven && entry.deadFailures == 0 &&
          expiresAtMs == entry.expiresAtMs) {
        return;
      }
      _entries.remove(key);
      _entries[key] = entry.copyWith(
          proven: true, deadFailures: 0, expiresAtMs: expiresAtMs);
      await _persist();
    });
  }

  /// 记录一次播放失败。瞬时错误（[streamDead] 为 false）
  /// 绝不失效——网络/代理/解码问题与直链死活无关。
  /// 直链明确已死（403/404/410）：未证明条目直接失效；
  /// proven 条目容忍一次（403 常是出口 IP 临时被拒），
  /// 连续第二次才失效。
  Future<void> notePlaybackFailure(String url,
      {required bool streamDead}) {
    return _serialized(() async {
      if (!streamDead) return;
      final key = normalizeCacheKey(url);
      if (key.isEmpty) return;
      await _ensureLoaded();
      final entry = _entries[key];
      if (entry == null) return;
      if (entry.proven && entry.deadFailures < 1) {
        _entries.remove(key);
        _entries[key] = entry.copyWith(deadFailures: entry.deadFailures + 1);
        await _persist();
        return;
      }
      _entries.remove(key);
      await _persist();
    });
  }

  final Map<String, Future<dynamic>> _inflight = {};

  /// 同一链接并发解析去重：进行中的解析未完成时，后来的
  /// 调用直接等同一结果，不重复打平台（双击/恢复路径与
  /// 手动重试撞车时，后完成者覆盖先完成者的竞态也随之消失）。
  Future<T> dedupe<T>(String url, Future<T> Function() loader) {
    final key = normalizeCacheKey(url);
    if (key.isEmpty) return loader();
    final existing = _inflight[key];
    if (existing != null) return existing as Future<T>;
    final future = loader();
    _inflight[key] = future;
    future.then<void>((_) {
      if (identical(_inflight[key], future)) _inflight.remove(key);
    }, onError: (_) {
      if (identical(_inflight[key], future)) _inflight.remove(key);
    });
    return future;
  }

  /// 移除一条（播放失败时调用，让下次重新解析）。
  Future<void> invalidate(String url) {
    return _serialized(() async {
      final key = normalizeCacheKey(url);
      if (key.isEmpty) return;
      await _ensureLoaded();
      if (_entries.remove(key) != null) await _persist();
    });
  }

  /// 清空全部缓存并删掉落盘文件。
  Future<void> clear() {
    return _serialized(() async {
      await _ensureLoaded();
      _entries.clear();
      try {
        final file = await _file();
        if (await file.exists()) await file.delete();
      } catch (_) {}
    });
  }

  /// 当前有效条目数（设置页展示/测试用）。
  Future<int> entryCount() {
    return _serialized(() async {
      await _ensureLoaded();
      final nowMs = _clock().millisecondsSinceEpoch;
      _entries.removeWhere((_, e) => e.freshnessAt(nowMs) == null);
      return _entries.length;
    });
  }

  Future<T> _serialized<T>(Future<T> Function() op) {
    final result = _tail.then((_) => op());
    _tail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  Future<File> _file() async {
    final dir = await _directoryProvider();
    return File('${dir.path}${Platform.pathSeparator}$fileName');
  }

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final file = await _file();
      if (!await file.exists()) return;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return;
      final rawEntries = decoded['entries'];
      if (rawEntries is! List) return;
      final nowMs = _clock().millisecondsSinceEpoch;
      for (final raw in rawEntries) {
        final entry = _CacheEntry.tryFromJson(raw);
        if (entry == null || entry.freshnessAt(nowMs) == null) continue;
        _entries.remove(entry.key);
        _entries[entry.key] = entry;
      }
      _enforceCaps();
    } catch (_) {
      // 文件损坏/读不了：按空缓存，下次 put 原子覆盖。
      _entries.clear();
    }
  }

  /// 条数与序列化字节双上限，超限从 LRU 端淘汰。单条本身
  /// 超字节上限时会被淘汰到空，等于不缓存。
  void _enforceCaps() {
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    while (_entries.isNotEmpty && utf8.encode(_serialize()).length > maxBytes) {
      _entries.remove(_entries.keys.first);
    }
  }

  String _serialize() => jsonEncode({
        'v': 1,
        'entries': _entries.values.map((e) => e.toJson()).toList(),
      });

  /// 原子写：同目录临时文件写满后 rename 覆盖，进程被杀
  /// 也不会留下半截 JSON。失败静默（内存缓存仍可用）。
  Future<void> _persist() async {
    File? tmp;
    try {
      final target = await _file();
      await target.parent.create(recursive: true);
      tmp = File('${target.path}.tmp.$pid.${_writeSeq++}');
      await tmp.writeAsString(_serialize(), flush: true);
      try {
        await tmp.rename(target.path);
      } on FileSystemException {
        // 个别平台 rename 不覆盖已存在文件：删旧再改名。
        if (await target.exists()) await target.delete();
        await tmp.rename(target.path);
      }
      tmp = null;
    } catch (_) {
      try {
        await tmp?.delete();
      } catch (_) {}
    }
  }
}

/// 复制频道并剥掉凭据头；返回的头表不可变，调用方事后
/// 改原表不影响缓存，缓存返回的表也改不动。
StreamChannel _sanitizedChannel(StreamChannel channel) {
  Map<String, String> clean(Map<String, String> headers) =>
      Map<String, String>.unmodifiable({
        for (final e in headers.entries)
          if (!_sensitiveHeaders.contains(e.key.toLowerCase())) e.key: e.value,
      });
  return StreamChannel(
    name: channel.name,
    url: channel.url,
    group: channel.group,
    logo: channel.logo,
    tvgId: channel.tvgId,
    headers: clean(channel.headers),
    audioUrl: channel.audioUrl,
    audioHeaders: clean(channel.audioHeaders),
    fallbackUrl: channel.fallbackUrl,
    fallbackAudioUrl: channel.fallbackAudioUrl,
    durationSec: channel.durationSec,
    pendingSourceUrl: channel.pendingSourceUrl,
    qualityLabel: channel.qualityLabel,
  );
}

class _CacheEntry {
  const _CacheEntry({
    required this.key,
    required this.sourceUrl,
    this.diagnostics = '',
    required this.storedAtMs,
    required this.expiresAtMs,
    this.hardExpiry = false,
    this.proven = false,
    this.deadFailures = 0,
    required this.channels,
  });

  final String key;
  final String sourceUrl;
  final String diagnostics;
  final int storedAtMs;
  final int expiresAtMs;

  /// 到期时刻来自直链签名过期（真死）还是默认 TTL（可 stale 兜底）。
  final bool hardExpiry;

  /// 已被真实播放证明可用。
  final bool proven;

  /// proven 后连续「直链已死」失败次数（成功播放清零）。
  final int deadFailures;
  final List<StreamChannel> channels;

  /// 此刻新鲜度；null 表示真死/超宽限，应删除。
  CacheFreshness? freshnessAt(int nowMs) {
    if (nowMs < expiresAtMs) {
      return expiresAtMs - nowMs <=
              kResolvedCacheNearExpiryWindow.inMilliseconds
          ? CacheFreshness.nearExpiry
          : CacheFreshness.fresh;
    }
    if (hardExpiry) return null;
    return nowMs - expiresAtMs <= kResolvedCacheStaleGrace.inMilliseconds
        ? CacheFreshness.stale
        : null;
  }

  _CacheEntry copyWith({
    List<StreamChannel>? channels,
    bool? proven,
    int? deadFailures,
    int? expiresAtMs,
  }) =>
      _CacheEntry(
        key: key,
        sourceUrl: sourceUrl,
        diagnostics: diagnostics,
        storedAtMs: storedAtMs,
        expiresAtMs: expiresAtMs ?? this.expiresAtMs,
        hardExpiry: hardExpiry,
        proven: proven ?? this.proven,
        deadFailures: deadFailures ?? this.deadFailures,
        channels: channels ?? this.channels,
      );

  Map<String, dynamic> toJson() => {
        'key': key,
        if (sourceUrl.isNotEmpty) 'sourceUrl': sourceUrl,
        if (diagnostics.isNotEmpty) 'diagnostics': diagnostics,
        'storedAt': storedAtMs,
        'expiresAt': expiresAtMs,
        if (hardExpiry) 'hardExpiry': true,
        if (proven) 'proven': true,
        if (deadFailures > 0) 'deadFailures': deadFailures,
        'channels': channels.map(_channelToJson).toList(),
      };

  /// 容错解析：形状不对的条目返回 null 跳过，不拖垮整份缓存。
  static _CacheEntry? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final key = raw['key'];
    final expiresAt = raw['expiresAt'];
    final rawChannels = raw['channels'];
    if (key is! String || key.isEmpty) return null;
    if (expiresAt is! num || expiresAt <= 0) return null;
    if (rawChannels is! List || rawChannels.isEmpty) return null;
    final channels = <StreamChannel>[];
    for (final rawChannel in rawChannels) {
      final channel = _channelFromJson(rawChannel);
      if (channel == null) return null;
      channels.add(_sanitizedChannel(channel));
    }
    final storedAt = raw['storedAt'];
    final dead = raw['deadFailures'];
    return _CacheEntry(
      key: key,
      diagnostics:
          raw['diagnostics'] is String ? raw['diagnostics'] as String : '',
      sourceUrl: raw['sourceUrl'] is String ? raw['sourceUrl'] as String : '',
      storedAtMs: storedAt is num ? storedAt.toInt() : 0,
      expiresAtMs: expiresAt.toInt(),
      hardExpiry: raw['hardExpiry'] == true,
      proven: raw['proven'] == true,
      deadFailures: dead is num ? dead.toInt() : 0,
      channels: List<StreamChannel>.unmodifiable(channels),
    );
  }
}

/// 空的可选字段不落盘，省字节（播单频道多时尤其明显）。
Map<String, dynamic> _channelToJson(StreamChannel channel) => {
      'name': channel.name,
      'url': channel.url,
      if (channel.group.isNotEmpty) 'group': channel.group,
      if (channel.logo.isNotEmpty) 'logo': channel.logo,
      if (channel.tvgId.isNotEmpty) 'tvgId': channel.tvgId,
      if (channel.headers.isNotEmpty) 'headers': channel.headers,
      if (channel.audioUrl.isNotEmpty) 'audioUrl': channel.audioUrl,
      if (channel.audioHeaders.isNotEmpty) 'audioHeaders': channel.audioHeaders,
      if (channel.fallbackUrl.isNotEmpty) 'fallbackUrl': channel.fallbackUrl,
      if (channel.fallbackAudioUrl.isNotEmpty)
        'fallbackAudioUrl': channel.fallbackAudioUrl,
      if (channel.durationSec > 0) 'durationSec': channel.durationSec,
      if (channel.pendingSourceUrl.isNotEmpty)
        'pendingSourceUrl': channel.pendingSourceUrl,
      if (channel.qualityLabel.isNotEmpty)
        'qualityLabel': channel.qualityLabel,
    };

StreamChannel? _channelFromJson(Object? raw) {
  if (raw is! Map) return null;
  String str(String name) => raw[name] is String ? raw[name] as String : '';
  Map<String, String> headers(String name) {
    final value = raw[name];
    if (value is! Map) return const {};
    return value.map((k, v) => MapEntry('$k', '$v'));
  }

  return StreamChannel(
    name: str('name'),
    url: str('url'),
    group: str('group'),
    logo: str('logo'),
    tvgId: str('tvgId'),
    headers: headers('headers'),
    audioUrl: str('audioUrl'),
    audioHeaders: headers('audioHeaders'),
    fallbackUrl: str('fallbackUrl'),
    fallbackAudioUrl: str('fallbackAudioUrl'),
    durationSec: raw['durationSec'] is num
        ? (raw['durationSec'] as num).toInt()
        : 0,
    pendingSourceUrl: str('pendingSourceUrl'),
    qualityLabel: str('qualityLabel'),
  );
}
