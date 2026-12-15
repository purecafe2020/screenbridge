import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'hls_recorder.dart' show StreamChannel;
import 'playback_probe.dart' show probeHttpClient, resolvePlaybackProxy;

/// IPTV 频道健康检查核心（批量探活）。
///
/// 只探用户自己导入的播放列表里的频道地址，判断每条频道
/// 现在是「能播 / 慢 / 已失效」，供列表过滤、排序与标记使用。
/// 不内置任何源、不绕 DRM/付费墙；探针只发 HEAD 或 Range
/// 首字节 GET，读到少量字节即断开，绝不整流下载。
///
/// 探活策略（每频道一个总时限，见 [ChannelHealthChecker]）：
/// 1. 先 HEAD：2xx 且 Content-Type 是明确的流形态
///    （video/*、audio/*、*mpegurl*、*mp2t* 等）直接判活；
///    2xx 但 Content-Type 是 text/html 直接判失效（HTML 错误页）。
/// 2. HEAD 不被支持（405/501）、被拒（403 等）、网络错误、
///    HEAD 子时限内无响应，或 Content-Type 含糊（缺失 /
///    application/octet-stream 等，无法排除 HTML 错误页）时，
///    回退 Range GET 读首字节，以 GET 结果为准分类
///    （含 HTML 首字节嗅探）。很多 IPTV 服务器拒 HEAD 却
///    正常供流，只认 HEAD 会把活频道误判为死。
/// 3. 总时限耗尽判 timeout；GET 也失败按 GET 的失败分类。
///
/// 默认 fetcher 与播放器共用同一出口决策
/// （[resolvePlaybackProxy] + [probeHttpClient]，缺陷 8 的
/// 出口一致性）：探针说活、播放器却因代理差异打不开的
/// 误判要避免。测试可注入假 fetcher，完全不碰网络。

/// 频道健康状态：能播 / 能播但慢 / 已失效。
enum ChannelHealthStatus { ok, slow, dead }

/// 判定原因。[ChannelHealthStatus.ok]/[ChannelHealthStatus.slow]
/// 时为 [none]；dead 时区分失效形态，供 UI 如实呈现。
enum ChannelHealthReason {
  none,

  /// HTTP 错误状态（4xx/5xx，或未跟随的 3xx）。
  httpError,

  /// 总时限内无完整响应。
  timeout,

  /// 返回的是 HTML 页面（错误页/登录页/防盗链提示页），不是流。
  html,

  /// DNS/连接/TLS 等传输层失败。
  networkError,

  /// GET 返回 2xx 但一个字节都没有，没有可播内容。
  emptyBody,

  /// 地址本身不合法（空、缺 host 等），未发请求。
  invalidUrl,

  /// 非 http(s) 地址（rtmp/udp/rtp 等），HTTP 探针测不了。
  /// 状态记 dead 只是三态归类，UI 应按此原因显示「未检测」，
  /// 不能当作已失效过滤掉。
  unsupportedScheme,
}

/// 纯分类结论：状态 + 原因。
typedef ChannelHealthVerdict = ({
  ChannelHealthStatus status,
  ChannelHealthReason reason,
});

/// 一条频道的健康检查结果（可 JSON 序列化，供缓存持久化）。
class ChannelHealthResult {
  const ChannelHealthResult({
    required this.url,
    required this.name,
    required this.status,
    required this.reason,
    required this.latency,
    required this.checkedAt,
    this.statusCode,
    this.contentType = '',
    this.method = '',
  });

  /// 频道地址（缓存键）。与 [StreamChannel.url] 原样一致。
  final String url;

  /// 检查时的频道名（同 URL 多频道时各自的名字）。
  final String name;

  final ChannelHealthStatus status;
  final ChannelHealthReason reason;

  /// 最终判定所依据的 HTTP 状态码；未发请求/传输失败时为 null。
  final int? statusCode;

  /// 从开始探活到得出结论的耗时（含 HEAD→GET 回退）。
  final Duration latency;

  /// 得出结论的时刻。
  final DateTime checkedAt;

  /// 最终响应的 Content-Type 原文（可空）。
  final String contentType;

  /// 最终判定所用的请求方法：'HEAD' / 'GET' / ''（未发请求）。
  final String method;

  /// 能播（ok 或 slow）。
  bool get isAlive => status != ChannelHealthStatus.dead;

  int get latencyMs => latency.inMilliseconds;

  ChannelHealthResult copyWith({String? name}) {
    return ChannelHealthResult(
      url: url,
      name: name ?? this.name,
      status: status,
      reason: reason,
      latency: latency,
      checkedAt: checkedAt,
      statusCode: statusCode,
      contentType: contentType,
      method: method,
    );
  }

  Map<String, Object?> toJson() => {
        'url': url,
        'name': name,
        'status': status.name,
        'reason': reason.name,
        'statusCode': statusCode,
        'latencyMs': latencyMs,
        'checkedAtMs': checkedAt.millisecondsSinceEpoch,
        'contentType': contentType,
        'method': method,
      };

  /// 容错解析：未知枚举名降级（status→dead、reason→none），
  /// 缺字段给默认值；只有 url 缺失/为空才抛 [FormatException]
  /// （缓存层据此跳过坏条目，不让一条坏数据毁掉整份缓存）。
  factory ChannelHealthResult.fromJson(Map<String, Object?> json) {
    final url = json['url'];
    if (url is! String || url.isEmpty) {
      throw const FormatException('ChannelHealthResult: missing url');
    }
    final checkedAtMs = json['checkedAtMs'];
    final latencyMs = json['latencyMs'];
    final statusCode = json['statusCode'];
    return ChannelHealthResult(
      url: url,
      name: json['name'] is String ? json['name'] as String : '',
      status: ChannelHealthStatus.values.firstWhere(
        (s) => s.name == json['status'],
        orElse: () => ChannelHealthStatus.dead,
      ),
      reason: ChannelHealthReason.values.firstWhere(
        (r) => r.name == json['reason'],
        orElse: () => ChannelHealthReason.none,
      ),
      latency: Duration(milliseconds: latencyMs is num ? latencyMs.toInt() : 0),
      checkedAt: DateTime.fromMillisecondsSinceEpoch(
          checkedAtMs is num ? checkedAtMs.toInt() : 0),
      statusCode: statusCode is num ? statusCode.toInt() : null,
      contentType:
          json['contentType'] is String ? json['contentType'] as String : '',
      method: json['method'] is String ? json['method'] as String : '',
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ChannelHealthResult &&
      other.url == url &&
      other.name == name &&
      other.status == status &&
      other.reason == reason &&
      other.statusCode == statusCode &&
      other.latency == latency &&
      other.checkedAt == checkedAt &&
      other.contentType == contentType &&
      other.method == method;

  @override
  int get hashCode => Object.hash(url, name, status, reason, statusCode,
      latency, checkedAt, contentType, method);

  @override
  String toString() =>
      'ChannelHealthResult($name, ${status.name}/${reason.name}, '
      'HTTP $statusCode, ${latencyMs}ms, $url)';
}

/// 一次探针请求（注入 fetcher 的入参）。
class ChannelProbeRequest {
  const ChannelProbeRequest({
    required this.uri,
    required this.method,
    required this.headers,
    required this.maxBytes,
    required this.timeout,
  });

  final Uri uri;

  /// 'HEAD' 或 'GET'。
  final String method;

  /// 频道播放头（Referer 等）+ 探针头（GET 时含 Range）。
  final Map<String, String> headers;

  /// 最多读多少首字节（GET 时）；读满即断开。
  final int maxBytes;

  /// 本次请求的时限（总时限的剩余量，HEAD 时为子时限）。
  /// 默认 fetcher 据此真正断开连接；检查器另有超时兜底，
  /// 注入的 fetcher 可以忽略它。
  final Duration timeout;
}

/// 一次探针响应。[bodyBytes] 为已读的首字节（至多
/// [ChannelProbeRequest.maxBytes]；HEAD 与错误状态时为空）。
class ChannelProbeResponse {
  const ChannelProbeResponse({
    required this.statusCode,
    this.headers = const {},
    this.bodyBytes = const [],
  });

  final int statusCode;
  final Map<String, String> headers;
  final List<int> bodyBytes;

  /// Content-Type 原文（键大小写不敏感），缺失为 ''。
  String get contentType {
    for (final e in headers.entries) {
      if (e.key.toLowerCase() == 'content-type') return e.value;
    }
    return '';
  }
}

/// 探针传输层：发一次请求、返回状态/头/首字节。
/// 传输失败应抛异常（超时抛 [TimeoutException]），
/// 检查器据此分类；测试注入假实现。
typedef ChannelProbeFetcher = Future<ChannelProbeResponse> Function(
    ChannelProbeRequest request);

/// Content-Type 的 MIME 部分（去参数、小写）。
String _mimeOf(String contentType) =>
    contentType.split(';').first.trim().toLowerCase();

/// 是否明确的流 Content-Type（纯函数）。
///
/// 只认无歧义的形态：video/*、audio/*、HLS 清单
/// （*mpegurl*）、TS（*mp2t*）、DASH（dash+xml）、
/// Smooth Streaming（sstr+xml）。application/octet-stream
/// 与缺失都算含糊——HTML 错误页也常这么标，必须 GET
/// 嗅探首字节才能排除。
bool isStreamContentType(String contentType) {
  final mime = _mimeOf(contentType);
  if (mime.startsWith('video/') || mime.startsWith('audio/')) return true;
  return mime.contains('mpegurl') ||
      mime.contains('mp2t') ||
      mime.contains('dash+xml') ||
      mime.contains('sstr+xml');
}

/// 响应是否 HTML 页面（纯函数）：Content-Type 标了
/// text/html，或首字节嗅探像 HTML（容忍 BOM/前导空白，
/// 大小写不敏感）。HLS 清单（#EXTM3U）、TS 同步字节、
/// DASH 的 <MPD 都不会命中。
bool looksLikeHtmlContent({
  String contentType = '',
  List<int> headBytes = const [],
}) {
  if (_mimeOf(contentType) == 'text/html') return true;
  var bytes = headBytes;
  if (bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF) {
    bytes = bytes.sublist(3);
  }
  final text = utf8
      .decode(bytes.take(512).toList(), allowMalformed: true)
      .trimLeft()
      .toLowerCase();
  return text.startsWith('<!doctype html') ||
      text.startsWith('<html') ||
      text.startsWith('<head') ||
      text.startsWith('<body');
}

/// 探针结论分类（纯函数）。
///
/// - [timedOut] / [networkError] 优先于状态码；
/// - 2xx（含 206）：HTML→dead/html；[bodyChecked]（GET 已读
///   首字节）且零字节→dead/emptyBody；其余按 [latency]
///   与 [slowThreshold] 分 ok/slow（严格大于才算 slow）；
/// - 非 2xx（含未跟随的 3xx）→dead/httpError；
/// - [statusCode] 为 null 且无传输错误标记→dead/networkError。
ChannelHealthVerdict classifyChannelHealth({
  int? statusCode,
  String contentType = '',
  List<int> headBytes = const [],
  bool bodyChecked = false,
  Duration latency = Duration.zero,
  Duration slowThreshold = ChannelHealthChecker.defaultSlowThreshold,
  bool timedOut = false,
  bool networkError = false,
}) {
  if (timedOut) {
    return (
      status: ChannelHealthStatus.dead,
      reason: ChannelHealthReason.timeout
    );
  }
  if (networkError || statusCode == null) {
    return (
      status: ChannelHealthStatus.dead,
      reason: ChannelHealthReason.networkError
    );
  }
  if (statusCode < 200 || statusCode >= 300) {
    return (
      status: ChannelHealthStatus.dead,
      reason: ChannelHealthReason.httpError
    );
  }
  if (looksLikeHtmlContent(contentType: contentType, headBytes: headBytes)) {
    return (status: ChannelHealthStatus.dead, reason: ChannelHealthReason.html);
  }
  if (bodyChecked && headBytes.isEmpty) {
    return (
      status: ChannelHealthStatus.dead,
      reason: ChannelHealthReason.emptyBody
    );
  }
  return (
    status: latency > slowThreshold
        ? ChannelHealthStatus.slow
        : ChannelHealthStatus.ok,
    reason: ChannelHealthReason.none,
  );
}

/// 批量结果汇总（纯函数），供 UI 显示「活 X / 慢 Y / 死 Z」。
class ChannelHealthSummary {
  const ChannelHealthSummary({
    required this.ok,
    required this.slow,
    required this.dead,
  });

  final int ok;
  final int slow;
  final int dead;

  int get total => ok + slow + dead;
  int get alive => ok + slow;
}

ChannelHealthSummary summarizeChannelHealth(
    Iterable<ChannelHealthResult> results) {
  var ok = 0, slow = 0, dead = 0;
  for (final r in results) {
    switch (r.status) {
      case ChannelHealthStatus.ok:
        ok++;
      case ChannelHealthStatus.slow:
        slow++;
      case ChannelHealthStatus.dead:
        dead++;
    }
  }
  return ChannelHealthSummary(ok: ok, slow: slow, dead: dead);
}

/// 结果缓存：按 URL 存判定，TTL 过期自动失效，
/// 可 JSON 序列化持久化（存入时刻一并保存，重启后
/// TTL 不刷新）。时钟可注入供测试。
class ChannelHealthCache {
  ChannelHealthCache({
    this.ttl = defaultTtl,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    if (ttl <= Duration.zero) {
      throw ArgumentError.value(ttl, 'ttl', 'must be positive');
    }
  }

  static const Duration defaultTtl = Duration(minutes: 10);

  final Duration ttl;
  final DateTime Function() _now;
  final Map<String, ({ChannelHealthResult result, DateTime storedAt})>
      _entries = {};

  bool _expired(DateTime storedAt) => _now().difference(storedAt) >= ttl;

  /// 未过期的缓存结果；过期条目顺手清掉并返回 null。
  ChannelHealthResult? get(String url) {
    final entry = _entries[url];
    if (entry == null) return null;
    if (_expired(entry.storedAt)) {
      _entries.remove(url);
      return null;
    }
    return entry.result;
  }

  void put(ChannelHealthResult result) {
    _entries[result.url] = (result: result, storedAt: _now());
  }

  void remove(String url) => _entries.remove(url);

  void clear() => _entries.clear();

  /// 清掉全部过期条目，返回清掉的条数。
  int prune() {
    final before = _entries.length;
    _entries.removeWhere((_, e) => _expired(e.storedAt));
    return before - _entries.length;
  }

  /// 未过期条目数（会先 prune）。
  int get length {
    prune();
    return _entries.length;
  }

  /// 序列化（只含未过期条目）。
  Map<String, Object?> toJson() {
    prune();
    return {
      'v': 1,
      'entries': [
        for (final e in _entries.values)
          {
            'storedAtMs': e.storedAt.millisecondsSinceEpoch,
            'result': e.result.toJson(),
          },
      ],
    };
  }

  /// 反序列化：坏条目/已过期条目跳过，不抛错。
  factory ChannelHealthCache.fromJson(
    Map<String, Object?> json, {
    Duration ttl = defaultTtl,
    DateTime Function()? now,
  }) {
    final cache = ChannelHealthCache(ttl: ttl, now: now);
    final entries = json['entries'];
    if (entries is! List) return cache;
    for (final raw in entries) {
      if (raw is! Map) continue;
      final resultJson = raw['result'];
      if (resultJson is! Map) continue;
      try {
        final result = ChannelHealthResult.fromJson(
            resultJson.map((k, v) => MapEntry(k.toString(), v)));
        final storedAtMs = raw['storedAtMs'];
        final storedAt = DateTime.fromMillisecondsSinceEpoch(storedAtMs is num
            ? storedAtMs.toInt()
            : result.checkedAt.millisecondsSinceEpoch);
        if (!cache._expired(storedAt)) {
          cache._entries[result.url] = (result: result, storedAt: storedAt);
        }
      } catch (_) {
        // 坏条目跳过，缓存是可丢弃数据。
      }
    }
    return cache;
  }

  String encode() => jsonEncode(toJson());

  /// 解码持久化字符串；内容损坏时返回空缓存（缓存可丢弃，
  /// 不该让一份坏缓存挡住探活）。
  static ChannelHealthCache decode(
    String text, {
    Duration ttl = defaultTtl,
    DateTime Function()? now,
  }) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        return ChannelHealthCache.fromJson(
          decoded.map((k, v) => MapEntry(k.toString(), v)),
          ttl: ttl,
          now: now,
        );
      }
    } catch (_) {
      // 落到空缓存。
    }
    return ChannelHealthCache(ttl: ttl, now: now);
  }
}

/// 批量频道健康检查器：有界并发 + 每频道总时限 + 结果缓存。
///
/// 缓存只存「定论」：ok/slow 与服务器明确拒绝的 dead
/// （httpError/html/emptyBody）。timeout/networkError 是
/// 瞬态（可能只是本地网络抖动），不缓存，下次检查重试；
/// invalidUrl/unsupportedScheme 不发请求，也不缓存。
/// 强制重查传 useCache: false。
class ChannelHealthChecker {
  ChannelHealthChecker({
    ChannelProbeFetcher? fetcher,
    int concurrency = defaultConcurrency,
    Duration perChannelTimeout = defaultPerChannelTimeout,
    Duration slowThreshold = defaultSlowThreshold,
    Duration? headTimeout,
    int maxHeadBytes = defaultMaxHeadBytes,
    ChannelHealthCache? cache,
    DateTime Function()? now,
  })  : _fetcher = fetcher ?? defaultChannelProbeFetcher,
        concurrency = _requirePositiveInt(concurrency, 'concurrency'),
        perChannelTimeout =
            _requirePositiveDuration(perChannelTimeout, 'perChannelTimeout'),
        slowThreshold =
            _requireNonNegativeDuration(slowThreshold, 'slowThreshold'),
        headTimeout = headTimeout == null
            ? null
            : _requirePositiveDuration(headTimeout, 'headTimeout'),
        maxHeadBytes = _requirePositiveInt(maxHeadBytes, 'maxHeadBytes'),
        cache = cache ?? ChannelHealthCache(),
        _now = now ?? DateTime.now;

  static const int defaultConcurrency = 8;
  static const Duration defaultPerChannelTimeout = Duration(seconds: 6);
  static const Duration defaultSlowThreshold = Duration(seconds: 2);
  static const int defaultMaxHeadBytes = 1024;

  final ChannelProbeFetcher _fetcher;

  /// 同时探活的频道上限（默认 8）。
  final int concurrency;

  /// 每频道总时限（HEAD+GET 回退合计，默认 6s）。
  final Duration perChannelTimeout;

  /// 耗时严格大于此值判 slow（默认 2s）。
  final Duration slowThreshold;

  /// HEAD 子时限；null 时取总时限的 1/3——HEAD 挂住的
  /// 服务器不该吃光预算，让 GET 还有机会。
  final Duration? headTimeout;

  /// Range GET 最多读的首字节数（默认 1024）。
  final int maxHeadBytes;

  final ChannelHealthCache cache;
  final DateTime Function() _now;

  static int _requirePositiveInt(int v, String name) {
    if (v <= 0) throw ArgumentError.value(v, name, 'must be positive');
    return v;
  }

  static Duration _requirePositiveDuration(Duration v, String name) {
    if (v <= Duration.zero) {
      throw ArgumentError.value(v, name, 'must be positive');
    }
    return v;
  }

  static Duration _requireNonNegativeDuration(Duration v, String name) {
    if (v < Duration.zero) {
      throw ArgumentError.value(v, name, 'must not be negative');
    }
    return v;
  }

  Duration get _effectiveHeadTimeout => headTimeout ?? perChannelTimeout ~/ 3;

  /// 检查单条频道。命中未过期缓存时不发请求
  /// （结果名字换成本频道的）。
  Future<ChannelHealthResult> checkOne(
    StreamChannel channel, {
    bool useCache = true,
  }) async {
    if (useCache) {
      final cached = cache.get(channel.url);
      if (cached != null) return cached.copyWith(name: channel.name);
    }
    final result = await _probe(channel);
    if (_isCacheable(result)) cache.put(result);
    return result;
  }

  static bool _isCacheable(ChannelHealthResult r) => switch (r.reason) {
        ChannelHealthReason.none ||
        ChannelHealthReason.httpError ||
        ChannelHealthReason.html ||
        ChannelHealthReason.emptyBody =>
          true,
        ChannelHealthReason.timeout ||
        ChannelHealthReason.networkError ||
        ChannelHealthReason.invalidUrl ||
        ChannelHealthReason.unsupportedScheme =>
          false,
      };

  /// 批量检查：并发上限 [concurrency]，结果顺序与输入一致。
  /// 同 URL 只探一次（各频道保留自己的名字）。
  /// [onResult] 每完成一条频道回调一次（供进度显示），
  /// 回调顺序是完成顺序，不是输入顺序。
  Future<List<ChannelHealthResult>> checkAll(
    List<StreamChannel> channels, {
    bool useCache = true,
    void Function(ChannelHealthResult result)? onResult,
  }) async {
    if (channels.isEmpty) return const [];
    // 按 URL 去重：unique 频道 + 每个 URL 对应的输入下标。
    final unique = <StreamChannel>[];
    final indicesByUrl = <String, List<int>>{};
    for (var i = 0; i < channels.length; i++) {
      final url = channels[i].url;
      final indices = indicesByUrl[url];
      if (indices == null) {
        indicesByUrl[url] = [i];
        unique.add(channels[i]);
      } else {
        indices.add(i);
      }
    }
    final results = List<ChannelHealthResult?>.filled(channels.length, null);
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final i = next++;
        if (i >= unique.length) return;
        final channel = unique[i];
        final result = await checkOne(channel, useCache: useCache);
        for (final index in indicesByUrl[channel.url]!) {
          final named = result.copyWith(name: channels[index].name);
          results[index] = named;
          onResult?.call(named);
        }
      }
    }

    final workers = concurrency < unique.length ? concurrency : unique.length;
    await Future.wait([for (var w = 0; w < workers; w++) worker()]);
    return [for (final r in results) r!];
  }

  Future<ChannelHealthResult> _probe(StreamChannel channel) async {
    final sw = Stopwatch()..start();
    ChannelHealthResult verdict(
      ChannelHealthVerdict v, {
      int? statusCode,
      String contentType = '',
      String method = '',
    }) {
      return ChannelHealthResult(
        url: channel.url,
        name: channel.name,
        status: v.status,
        reason: v.reason,
        latency: sw.elapsed,
        checkedAt: _now(),
        statusCode: statusCode,
        contentType: contentType,
        method: method,
      );
    }

    final uri = Uri.tryParse(channel.url.trim());
    if (uri == null || uri.host.isEmpty) {
      // 有 scheme 但无 host 的非 http 地址（如 udp://239.x）
      // host 不空，走下面 unsupported；这里是真不合法。
      if (uri != null &&
          uri.scheme.isNotEmpty &&
          uri.scheme != 'http' &&
          uri.scheme != 'https') {
        return verdict((
          status: ChannelHealthStatus.dead,
          reason: ChannelHealthReason.unsupportedScheme
        ));
      }
      return verdict((
        status: ChannelHealthStatus.dead,
        reason: ChannelHealthReason.invalidUrl
      ));
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      return verdict((
        status: ChannelHealthStatus.dead,
        reason: ChannelHealthReason.unsupportedScheme
      ));
    }

    Duration remaining() => perChannelTimeout - sw.elapsed;

    // 1) HEAD 快路径。
    final headBudget = remaining() < _effectiveHeadTimeout
        ? remaining()
        : _effectiveHeadTimeout;
    if (headBudget > Duration.zero) {
      try {
        final head = await _fetch(ChannelProbeRequest(
          uri: uri,
          method: 'HEAD',
          headers: _headers(channel, range: false),
          maxBytes: maxHeadBytes,
          timeout: headBudget,
        ));
        if (head.statusCode >= 200 && head.statusCode < 300) {
          if (_mimeOf(head.contentType) == 'text/html') {
            return verdict(
              classifyChannelHealth(
                statusCode: head.statusCode,
                contentType: head.contentType,
                latency: sw.elapsed,
                slowThreshold: slowThreshold,
              ),
              statusCode: head.statusCode,
              contentType: head.contentType,
              method: 'HEAD',
            );
          }
          if (isStreamContentType(head.contentType)) {
            return verdict(
              classifyChannelHealth(
                statusCode: head.statusCode,
                contentType: head.contentType,
                latency: sw.elapsed,
                slowThreshold: slowThreshold,
              ),
              statusCode: head.statusCode,
              contentType: head.contentType,
              method: 'HEAD',
            );
          }
          // Content-Type 含糊：落到 GET 嗅探首字节。
        }
        // 非 2xx（含拒 HEAD 的 403/405/501）：落到 GET 定论。
      } catch (_) {
        // HEAD 超时/传输失败：只要总时限还有剩余，
        // 就给 GET 一次机会（拒 HEAD 的服务器很常见）。
        if (remaining() <= Duration.zero) {
          return verdict((
            status: ChannelHealthStatus.dead,
            reason: ChannelHealthReason.timeout
          ));
        }
      }
    }

    // 2) Range GET 首字节定论。
    final getBudget = remaining();
    if (getBudget <= Duration.zero) {
      return verdict((
        status: ChannelHealthStatus.dead,
        reason: ChannelHealthReason.timeout
      ));
    }
    try {
      final get = await _fetch(ChannelProbeRequest(
        uri: uri,
        method: 'GET',
        headers: _headers(channel, range: true),
        maxBytes: maxHeadBytes,
        timeout: getBudget,
      ));
      final headBytes = get.bodyBytes.length > maxHeadBytes
          ? get.bodyBytes.sublist(0, maxHeadBytes)
          : get.bodyBytes;
      return verdict(
        classifyChannelHealth(
          statusCode: get.statusCode,
          contentType: get.contentType,
          headBytes: headBytes,
          bodyChecked: true,
          latency: sw.elapsed,
          slowThreshold: slowThreshold,
        ),
        statusCode: get.statusCode,
        contentType: get.contentType,
        method: 'GET',
      );
    } on TimeoutException {
      return verdict(
        classifyChannelHealth(timedOut: true),
        method: 'GET',
      );
    } catch (_) {
      return verdict(
        classifyChannelHealth(networkError: true),
        method: 'GET',
      );
    }
  }

  /// 发一次请求并以请求时限兜底超时（注入的 fetcher
  /// 即使忽略 timeout 也不会拖过预算）。
  Future<ChannelProbeResponse> _fetch(ChannelProbeRequest request) {
    return _fetcher(request).timeout(request.timeout);
  }

  /// 频道播放头 + 探针头。Range 只在 GET 时由探针设置
  /// （覆盖频道头里可能带的旧 Range）；HEAD 不带 Range。
  Map<String, String> _headers(StreamChannel channel, {required bool range}) {
    final headers = <String, String>{};
    for (final e in channel.headers.entries) {
      if (e.key.toLowerCase() == 'range') continue;
      headers[e.key] = e.value;
    }
    if (range) headers['Range'] = 'bytes=0-${maxHeadBytes - 1}';
    return headers;
  }
}

/// 默认探针传输：与播放器同一出口决策建 client，
/// HEAD 不读体；GET 只读首 [ChannelProbeRequest.maxBytes]
/// 字节即断开（直播流不断流读下去会永不结束）。
/// 时限内未读满/未结束按超时抛 [TimeoutException]
/// 并关 client 真正断开连接。
Future<ChannelProbeResponse> defaultChannelProbeFetcher(
    ChannelProbeRequest request) async {
  final proxyUrl = await resolvePlaybackProxy(request.uri.toString());
  final client = probeHttpClient(proxyUrl);
  final sw = Stopwatch()..start();
  try {
    final req = http.Request(request.method, request.uri)
      ..headers.addAll(request.headers);
    final streamed = await client.send(req).timeout(request.timeout);
    final status = streamed.statusCode;
    if (request.method == 'HEAD' || status < 200 || status >= 300) {
      return ChannelProbeResponse(
          statusCode: status, headers: streamed.headers);
    }
    final bytes = <int>[];
    final remaining = request.timeout - sw.elapsed;
    if (remaining <= Duration.zero) {
      throw TimeoutException('channel probe', request.timeout);
    }
    await for (final chunk in streamed.stream.timeout(remaining)) {
      if (sw.elapsed > request.timeout) {
        throw TimeoutException('channel probe', request.timeout);
      }
      final want = request.maxBytes - bytes.length;
      bytes.addAll(chunk.length > want ? chunk.sublist(0, want) : chunk);
      if (bytes.length >= request.maxBytes) break;
    }
    return ChannelProbeResponse(
      statusCode: status,
      headers: streamed.headers,
      bodyBytes: bytes,
    );
  } finally {
    client.close();
  }
}
