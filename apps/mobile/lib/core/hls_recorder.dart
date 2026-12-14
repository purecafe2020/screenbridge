import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import '../core/l10n.dart';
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
    ));
  }
  return channels;
}

/// IPTV pipe 头：`http://…/live.m3u8|User-Agent=X&Referer=Y`
/// 拆出干净 URL 与头（审计 #2）。无 pipe 原样返回。
(String, Map<String, String>) splitPipeHeaders(String raw) {
  final i = raw.indexOf('|');
  if (i < 0) return (raw, const {});
  final headers = <String, String>{};
  for (final pair in raw.substring(i + 1).split('&')) {
    final eq = pair.indexOf('=');
    if (eq > 0) {
      headers[Uri.decodeComponent(pair.substring(0, eq).trim())] =
          Uri.decodeComponent(pair.substring(eq + 1).trim());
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
  });

  final int segments;
  final int bytes;
  final bool isLive;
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
    http.Client? client,
  }) : _client = client ?? http.Client();

  final Duration pollInterval;
  final int concurrency;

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
  int _nextAudioSeq = -1;
  bool _audioChecked = false;
  bool _videoMuxedAudio = false;
  final TsMuxState _muxState = TsMuxState();

  bool get isRunning => _running;
  StreamSegmentStats get stats => StreamSegmentStats(
        segments: _segments,
        bytes: _bytes,
        isLive: _isLive,
      );

  Future<File> start(
    String playlistUrl, {
    Map<String, String> headers = const {},
    void Function(StreamSegmentStats stats)? onProgress,
  }) async {
    if (_running) throw StreamSourceException(S.tr('已经在录制中'));

    _workDir = await Directory.systemTemp.createTemp('screenbridge_hls_');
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
    _running = true;

    try {
      while (_running) {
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
        if (_audioUrl.isNotEmpty && (video.isFmp4 || (audio?.isFmp4 ?? false))) {
          throw StreamSourceException(S.tr(
              '这个源的声音是独立轨道且为 fMP4 格式，录像暂无法无损合并音画，已拦下避免存出无声文件。可用「下载」保存完整文件，或配置自建解析服务后重新解析。'));
        }
        await _openOutput(video.isFmp4);
        await _consume(video, audio);
        onProgress?.call(stats);

        final done = video.endList && (audio == null || audio.endList);
        if (done) break;
        await Future<void>.delayed(pollInterval);
      }
    } finally {
      await _sink?.close();
      _sink = null;
      _running = false;
      _client.close();
    }

    return _output!;
  }

  Future<void> stop() async {
    _running = false;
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
    // fMP4 单路：初始化段只写一次，且必须在所有媒体分段之前
    if (video.initSegment != null && !_initWritten) {
      final initBytes = await _fetchSegmentBytes(video.initSegment!);
      _sink!.add(initBytes);
      _bytes += initBytes.length;
      _initWritten = true;
    }

    final (videoBytes, videoCount, nextVideo) =
        await _downloadNew(video, _nextVideoSeq);
    _nextVideoSeq = nextVideo;

    List<int> audioBytes = const [];
    final prevNextAudioSeq = _nextAudioSeq;
    if (audio != null) {
      final (bytes, _, nextAudio) =
          await _downloadNew(audio, _nextAudioSeq);
      audioBytes = bytes;
      _nextAudioSeq = nextAudio;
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

  /// 下载序号 >= [nextSeq] 的新分段并按序拼接字节。
  /// 返回 (字节, 段数, 新的 nextSeq)。nextSeq<0 时从列表头开始。
  Future<(List<int>, int, int)> _downloadNew(
      MediaPlaylist playlist, int nextSeq) async {
    var next = nextSeq < 0 ? playlist.mediaSequence : nextSeq;
    final fresh =
        playlist.segments.where((s) => s.sequence >= next).toList();
    if (fresh.isEmpty) return (<int>[], 0, next);

    final builder = BytesBuilder();
    var index = 0;
    var count = 0;
    while (index < fresh.length && _running) {
      final batch = fresh.skip(index).take(concurrency).toList();
      final files = await Future.wait(batch.map(_prefetch));
      for (var i = 0; i < batch.length; i++) {
        final seg = batch[i];
        List<int> bytes = await files[i].readAsBytes();
        if (seg.key != null) {
          bytes = await _decrypt(seg, bytes);
        }
        builder.add(bytes);
        count++;
        next = seg.sequence + 1;
        await files[i].delete().catchError((_) => files[i]);
      }
      index += batch.length;
    }
    return (builder.toBytes(), count, next);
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
    } finally {
      await sink.close();
    }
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
