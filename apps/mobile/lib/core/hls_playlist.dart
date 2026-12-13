import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;

import 'hls_recorder.dart' show StreamSourceException, resolveUrl;
import 'l10n.dart';

/// HLS 加密密钥（#EXT-X-KEY）。只支持 AES-128；其它 METHOD 如实报错。
class HlsKey {
  const HlsKey({required this.method, this.uri, this.iv});

  final String method; // AES-128 / NONE / SAMPLE-AES ...
  final String? uri;
  final List<int>? iv; // 显式 IV（16 字节），无则用分段序号推导

  bool get isAes128 => method == 'AES-128';
}

/// 播放列表里的一个分段（媒体分段或 EXT-X-MAP 初始化分段）。
class HlsSegment {
  const HlsSegment({
    required this.url,
    required this.sequence,
    this.key,
    this.byteRangeLength,
    this.byteRangeOffset,
    this.isInit = false,
    this.durationSec = 0,
  });

  final String url;
  final int sequence; // 媒体分段 = mediaSequence + 下标；init 分段为 -1
  final HlsKey? key; // init 分段通常无加密
  final int? byteRangeLength; // #EXT-X-BYTERANGE / MAP 的 BYTERANGE
  final int? byteRangeOffset;
  final bool isInit;

  /// #EXTINF 声明的分段时长（秒）；未知为 0。直播切片的窗口计算用。
  final double durationSec;
}

/// 解析后的媒体播放列表（media playlist）。
class MediaPlaylist {
  const MediaPlaylist({
    required this.mediaSequence,
    required this.endList,
    required this.segments,
    this.initSegment,
  });

  final int mediaSequence;
  final bool endList;
  final List<HlsSegment> segments;
  final HlsSegment? initSegment;

  bool get isFmp4 => initSegment != null;
}

/// 解析 #EXT-X-KEY / #EXT-X-MAP 这类标签的属性串：
/// METHOD=AES-128,URI="https://...",IV=0x1234
Map<String, String> parseTagAttributes(String text) {
  final out = <String, String>{};
  final re = RegExp(r'([A-Za-z0-9-]+)=("[^"]*"|[^,]*)');
  for (final m in re.allMatches(text)) {
    var v = m.group(2)!;
    if (v.length >= 2 && v.startsWith('"') && v.endsWith('"')) {
      v = v.substring(1, v.length - 1);
    }
    out[m.group(1)!] = v;
  }
  return out;
}

List<int>? parseHexBytes(String? hex) {
  if (hex == null) return null;
  var s = hex.trim();
  if (s.startsWith('0x') || s.startsWith('0X')) s = s.substring(2);
  if (s.length.isOdd || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(s)) return null;
  final out = <int>[];
  for (var i = 0; i < s.length; i += 2) {
    out.add(int.parse(s.substring(i, i + 2), radix: 16));
  }
  return out;
}

/// (length, offset) ← "12345@678"；offset 可缺省（接续上一段）。
(int?, int?) parseByteRange(String? value) {
  if (value == null) return (null, null);
  final parts = value.split('@');
  final len = int.tryParse(parts.first.trim());
  final off = parts.length > 1 ? int.tryParse(parts[1].trim()) : null;
  return (len, off);
}

/// 解析媒体播放列表。处理：MEDIA-SEQUENCE、KEY（含轮换与 METHOD=NONE
/// 解除）、MAP（fMP4 初始化段）、BYTERANGE、ENDLIST。
MediaPlaylist parseMediaPlaylist(String body, String baseUrl) {
  var mediaSequence = 0;
  var endList = false;
  HlsKey? currentKey;
  HlsSegment? initSegment;
  final segments = <HlsSegment>[];
  (int?, int?)? pendingRange;
  var lastRangeEnd = 0;
  var pendingDuration = 0.0;

  for (final raw in body.split(RegExp(r'\r?\n'))) {
    final line = raw.trim();
    if (line.isEmpty) continue;

    if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
      mediaSequence =
          int.tryParse(line.substring('#EXT-X-MEDIA-SEQUENCE:'.length)) ?? 0;
      continue;
    }
    if (line.startsWith('#EXT-X-ENDLIST')) {
      endList = true;
      continue;
    }
    if (line.startsWith('#EXT-X-KEY:')) {
      final attrs = parseTagAttributes(line.substring('#EXT-X-KEY:'.length));
      final method = (attrs['METHOD'] ?? 'NONE').toUpperCase();
      if (method == 'NONE') {
        currentKey = null;
      } else {
        currentKey = HlsKey(
          method: method,
          uri: attrs['URI'] == null ? null : resolveUrl(baseUrl, attrs['URI']!),
          iv: parseHexBytes(attrs['IV']),
        );
      }
      continue;
    }
    if (line.startsWith('#EXT-X-MAP:')) {
      final attrs = parseTagAttributes(line.substring('#EXT-X-MAP:'.length));
      final uri = attrs['URI'];
      if (uri != null) {
        final (len, off) = parseByteRange(attrs['BYTERANGE']);
        initSegment = HlsSegment(
          url: resolveUrl(baseUrl, uri),
          sequence: -1,
          byteRangeLength: len,
          byteRangeOffset: off,
          isInit: true,
        );
      }
      continue;
    }
    if (line.startsWith('#EXTINF:')) {
      final v = line.substring('#EXTINF:'.length).split(',').first;
      pendingDuration = double.tryParse(v.trim()) ?? 0;
      continue;
    }
    if (line.startsWith('#EXT-X-BYTERANGE:')) {
      pendingRange = parseByteRange(line.substring('#EXT-X-BYTERANGE:'.length));
      continue;
    }
    if (line.startsWith('#')) continue;

    // 普通行 = 分段 URL
    final (len, off) = pendingRange ?? (null, null);
    final offset = off ?? (len != null ? lastRangeEnd : null);
    if (len != null && offset != null) lastRangeEnd = offset + len;
    pendingRange = null;
    segments.add(HlsSegment(
      url: resolveUrl(baseUrl, line),
      sequence: mediaSequence + segments.length,
      key: currentKey,
      byteRangeLength: len,
      byteRangeOffset: offset,
      durationSec: pendingDuration,
    ));
    pendingDuration = 0;
  }

  return MediaPlaylist(
    mediaSequence: mediaSequence,
    endList: endList,
    segments: segments,
    initSegment: initSegment,
  );
}

/// 分段的 CBC IV：显式 IV 优先；否则按 RFC 8216 用分段序号
/// （128 位大端整数）推导。
Uint8List ivForSegment(HlsKey key, int sequence) {
  if (key.iv != null && key.iv!.length == 16) {
    return Uint8List.fromList(key.iv!);
  }
  final iv = Uint8List(16);
  var v = sequence;
  for (var i = 15; i >= 0 && v > 0; i--) {
    iv[i] = v & 0xff;
    v >>= 8;
  }
  return iv;
}

/// AES-128-CBC 解密一个完整分段（PKCS7 去填充）。
/// 密钥获取与缓存由调用方负责（同一密钥 URI 只下一次）。
Future<Uint8List> decryptAes128Segment(
  List<int> cipherBytes,
  List<int> keyBytes,
  HlsKey key,
  int sequence,
) async {
  if (keyBytes.length != 16) {
    throw StreamSourceException(S.tr('密钥长度不对（需要 16 字节 AES-128）'));
  }
  final algo = AesCbc.with128bits(
    macAlgorithm: MacAlgorithm.empty,
    paddingAlgorithm: PaddingAlgorithm.pkcs7,
  );
  final clear = await algo.decrypt(
    SecretBox(
      cipherBytes,
      nonce: ivForSegment(key, sequence),
      mac: Mac.empty,
    ),
    secretKey: SecretKey(keyBytes),
  );
  return Uint8List.fromList(clear);
}

/// master playlist 的一个视频变体。
class VariantInfo {
  const VariantInfo({
    required this.url,
    required this.bandwidth,
    this.width = 0,
    this.height = 0,
    this.codecs = '',
    this.audioGroup = '',
    this.subtitlesGroup = '',
  });

  final String url;
  final int bandwidth;
  final int width;
  final int height;
  final String codecs;
  final String audioGroup;
  final String subtitlesGroup;
}

/// master playlist 的一条附加轨道（音频或字幕）。
class MediaRendition {
  const MediaRendition({
    required this.type,
    required this.groupId,
    required this.name,
    this.language = '',
    this.isDefault = false,
    this.url = '',
  });

  final String type; // AUDIO / SUBTITLES
  final String groupId;
  final String name;
  final String language;
  final bool isDefault;
  final String url; // 字幕/音频自身的播单地址，可空（内嵌）
}

/// master playlist 全貌：变体 + 音轨 + 字幕轨。
/// 旧逻辑只会「选最高码率」，多音轨/多字幕的源选不了——解析层先补齐，
/// 播放与录制随后就能按用户的选择走（见路线图方向一）。
class MasterPlaylistInfo {
  const MasterPlaylistInfo({
    required this.variants,
    required this.audio,
    required this.subtitles,
  });

  final List<VariantInfo> variants;
  final List<MediaRendition> audio;
  final List<MediaRendition> subtitles;

  bool get isMaster => variants.isNotEmpty;
}

MasterPlaylistInfo parseMasterPlaylist(String body, String baseUrl) {
  final variants = <VariantInfo>[];
  final audio = <MediaRendition>[];
  final subtitles = <MediaRendition>[];
  Map<String, String>? pendingVariant;

  for (final raw in body.split(RegExp(r'\r?\n'))) {
    final line = raw.trim();
    if (line.startsWith('#EXT-X-MEDIA:')) {
      final attrs = parseTagAttributes(line.substring('#EXT-X-MEDIA:'.length));
      final type = attrs['TYPE'] ?? '';
      if (type != 'AUDIO' && type != 'SUBTITLES') continue;
      final r = MediaRendition(
        type: type,
        groupId: attrs['GROUP-ID'] ?? '',
        name: attrs['NAME'] ?? '',
        language: attrs['LANGUAGE'] ?? '',
        isDefault: attrs['DEFAULT'] == 'YES',
        url: (attrs['URI'] ?? '').isEmpty
            ? ''
            : resolveUrl(baseUrl, attrs['URI']!),
      );
      (type == 'AUDIO' ? audio : subtitles).add(r);
      continue;
    }
    if (line.startsWith('#EXT-X-STREAM-INF:')) {
      pendingVariant =
          parseTagAttributes(line.substring('#EXT-X-STREAM-INF:'.length));
      continue;
    }
    if (line.startsWith('#') || line.isEmpty) continue;
    if (pendingVariant != null) {
      final res = (pendingVariant['RESOLUTION'] ?? '').split('x');
      variants.add(VariantInfo(
        url: resolveUrl(baseUrl, line),
        bandwidth: int.tryParse(pendingVariant['BANDWIDTH'] ?? '') ?? 0,
        width: res.length == 2 ? int.tryParse(res[0]) ?? 0 : 0,
        height: res.length == 2 ? int.tryParse(res[1]) ?? 0 : 0,
        codecs: pendingVariant['CODECS'] ?? '',
        audioGroup: pendingVariant['AUDIO'] ?? '',
        subtitlesGroup: pendingVariant['SUBTITLES'] ?? '',
      ));
      pendingVariant = null;
    }
  }
  return MasterPlaylistInfo(variants: variants, audio: audio, subtitles: subtitles);
}

/// 从 master playlist 选出的录制/转推源：最高码率视频变体 +
/// 它引用的独立音频 rendition（若有）。
///
/// X 等平台把声音放在 #EXT-X-MEDIA TYPE=AUDIO 里，视频变体
/// 分段只有画面；只取变体必然无声。带 [audioUrl] 时调用方必须
/// 双路下载并合流（TS 见 ts_muxer.dart），不得只录画面冒充完整。
class HlsSourceSelection {
  const HlsSourceSelection({required this.videoUrl, this.audioUrl = ''});

  final String videoUrl;

  /// 独立音频 rendition 的媒体播单地址；空 = 变体本身音画合一
  /// （或源本无声音），按单路处理。
  final String audioUrl;

  bool get hasSeparateAudio => audioUrl.isNotEmpty;
}

/// 解析 master 并选源。不是 master（无变体）时返回 null，
/// 调用方按媒体播单直接处理。
HlsSourceSelection? selectHlsSource(String body, String baseUrl) {
  final master = parseMasterPlaylist(body, baseUrl);
  if (master.variants.isEmpty) return null;
  var best = master.variants.first;
  for (final v in master.variants) {
    if (v.bandwidth > best.bandwidth) best = v;
  }
  var audioUrl = '';
  if (best.audioGroup.isNotEmpty) {
    final group = master.audio
        .where((a) => a.groupId == best.audioGroup && a.url.isNotEmpty)
        .toList();
    if (group.isNotEmpty) {
      final chosen = group.firstWhere(
        (a) => a.isDefault,
        orElse: () => group.first,
      );
      audioUrl = chosen.url;
    }
  }
  return HlsSourceSelection(videoUrl: best.url, audioUrl: audioUrl);
}

/// 播放用独立音轨决策（纯函数）：master 带独立音频 rendition
/// 时返回选源（画面变体 + 声音播单），播放器把声音播单作
/// 外挂音轨同播；音画合一/非 master 返回 null，照原地址播。
/// 背景：X 等平台的 master 交给 mpv 自选变体时可能只播
/// 无声画面（2026-12-12 PC 真机），显式外挂才保证有声。
HlsSourceSelection? separateAudioPlaybackSelection(
    String body, String baseUrl) {
  final selection = selectHlsSource(body, baseUrl);
  if (selection == null || !selection.hasSeparateAudio) return null;
  return selection;
}

/// 地址是否 HLS 播单（纯函数，含带查询串的 .m3u8）。
/// YouTube 的 hlsManifestUrl 在 manifest.googlevideo.com 上、
/// 路径形如 /api/manifest/hls/...，没有 .m3u8 扩展名——播放器
/// 侧 needsForcedHlsDemuxer 已认它，独立音轨探测与合并准备
/// 若不认，清单里的独立音频 rendition 永远探不到，播出
/// 无声画面也不报错、备选合流配对触发不了（2026-12-13
/// 定位）。两处判定口径必须一致。
bool isHlsPlaylistUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  final path = uri.path.toLowerCase();
  if (path.endsWith('.m3u8')) return true;
  final host = uri.host.toLowerCase();
  if (host == 'manifest.googlevideo.com' ||
      host.endsWith('.manifest.googlevideo.com')) {
    return true;
  }
  return path.contains('/api/manifest/hls') ||
      path.contains('/manifest/hls');
}

/// 抓 master 播单并做独立音轨决策；抓取失败返回 null
/// （调用方照原地址播，不因探测失败拖垮播放）。
Future<HlsSourceSelection?> fetchSeparateAudioSelection(
  String playlistUrl, {
  Map<String, String> headers = const {},
  http.Client? client,
}) async {
  final own = client == null;
  final c = client ?? http.Client();
  try {
    final req = http.Request('GET', Uri.parse(playlistUrl));
    if (headers.isNotEmpty) req.headers.addAll(headers);
    final res = await c.send(req).timeout(const Duration(seconds: 8));
    if (res.statusCode != 200) return null;
    final body = await res.stream.bytesToString();
    return separateAudioPlaybackSelection(body, playlistUrl);
  } catch (_) {
    return null;
  } finally {
    if (own) c.close();
  }
}
