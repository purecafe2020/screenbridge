import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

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
  });

  final String url;
  final int sequence; // 媒体分段 = mediaSequence + 下标；init 分段为 -1
  final HlsKey? key; // init 分段通常无加密
  final int? byteRangeLength; // #EXT-X-BYTERANGE / MAP 的 BYTERANGE
  final int? byteRangeOffset;
  final bool isInit;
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
  final re = RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)');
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
    ));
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
