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
/// - 只缓存成功结果：空频道列表不缓存；put 是「替换」语义，
///   新结果不可缓存（已过期/超大/为空）时旧条目一并移除，
///   不让旧直链在新解析之后继续被返回。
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

const Set<String> _trackingParams = {'fbclid', 'gclid', 'spm'};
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
  final host = uri.host.toLowerCase();
  if (host.isEmpty) return '';

  final youtubeId = _youtubeVideoId(uri, host);
  if (youtubeId != null) return 'youtube:$youtubeId';

  final params = <(String, String)>[];
  uri.queryParametersAll.forEach((name, values) {
    final lower = name.toLowerCase();
    if (lower.startsWith('utm_') || _trackingParams.contains(lower)) return;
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
  buf.write(uri.path.isEmpty ? '/' : uri.path);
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
Duration? cacheTtlFor(List<StreamChannel> channels, {required DateTime now}) {
  if (channels.isEmpty) return null;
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

  /// 查缓存：命中且未过期返回结果（并刷新 LRU 新近度），
  /// 未命中/已过期/链接不可缓存返回 null。
  Future<CachedResolvedStream?> get(String url) {
    return _serialized(() async {
      final key = normalizeCacheKey(url);
      if (key.isEmpty) return null;
      await _ensureLoaded();
      final entry = _entries[key];
      if (entry == null) return null;
      if (entry.expiresAtMs <= _clock().millisecondsSinceEpoch) {
        _entries.remove(key);
        await _persist();
        return null;
      }
      // 刷新新近度：移到 MRU 端并落盘，重启后 LRU 顺序不丢。
      _entries.remove(key);
      _entries[key] = entry;
      await _persist();
      return CachedResolvedStream(
        channels: entry.channels,
        sourceUrl: entry.sourceUrl,
        diagnostics: entry.diagnostics,
      );
    });
  }

  /// 存入一次成功解析（替换同键旧条目）。结果已过期、频道
  /// 为空或单条超容量时不缓存，并移除同键旧条目。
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
      final sourceUrl = result.sourceUrl.isNotEmpty ? result.sourceUrl : url;
      Duration? ttl;
      if (result.channels.isNotEmpty) {
        final expiry = streamExpiryOf([
          ...result.channels,
          StreamChannel(name: '', url: url),
          if (sourceUrl != url) StreamChannel(name: '', url: sourceUrl),
        ]);
        ttl = _ttlFor(
          channelCount: result.channels.length,
          expiry: expiry,
          now: now,
        );
      }
      final hadOld = _entries.remove(key) != null;
      if (ttl == null) {
        if (hadOld) await _persist();
        return;
      }
      _entries[key] = _CacheEntry(
        key: key,
        sourceUrl: sourceUrl,
        diagnostics: result.diagnostics,
        storedAtMs: now.millisecondsSinceEpoch,
        expiresAtMs: now.add(ttl).millisecondsSinceEpoch,
        channels: List<StreamChannel>.unmodifiable(
            result.channels.map(_sanitizedChannel)),
      );
      _enforceCaps();
      await _persist();
    });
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
        if (entry == null || entry.expiresAtMs <= nowMs) continue;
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
  );
}

class _CacheEntry {
  const _CacheEntry({
    required this.key,
    required this.sourceUrl,
    this.diagnostics = '',
    required this.storedAtMs,
    required this.expiresAtMs,
    required this.channels,
  });

  final String key;
  final String sourceUrl;
  final String diagnostics;
  final int storedAtMs;
  final int expiresAtMs;
  final List<StreamChannel> channels;

  Map<String, dynamic> toJson() => {
        'key': key,
        if (sourceUrl.isNotEmpty) 'sourceUrl': sourceUrl,
        if (diagnostics.isNotEmpty) 'diagnostics': diagnostics,
        'storedAt': storedAtMs,
        'expiresAt': expiresAtMs,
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
    return _CacheEntry(
      key: key,
      diagnostics:
          raw['diagnostics'] is String ? raw['diagnostics'] as String : '',
      sourceUrl: raw['sourceUrl'] is String ? raw['sourceUrl'] as String : '',
      storedAtMs: storedAt is num ? storedAt.toInt() : 0,
      expiresAtMs: expiresAt.toInt(),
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
  );
}
