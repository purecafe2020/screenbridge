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
    out[m.group(1)!.toUpperCase()] = v;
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
      final res = (pendingVariant['RESOLUTION'] ?? '').toLowerCase().split('x');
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
  const HlsSourceSelection({
    required this.videoUrl,
    this.audioUrl = '',
    this.alternateAudioUrl = '',
    this.audioGroup = '',
    this.declaredAudioGroupMissing = false,
  });

  final String videoUrl;

  /// 独立音频 rendition 的媒体播单地址；空 = 变体本身音画合一
  /// （或源本无声音），按单路处理。
  final String audioUrl;

  /// 同一音频组里的第二条 rendition（不同语言/码率）：首选
  /// 声音播单下载/挂载失败时的备选，不静默无声。
  final String alternateAudioUrl;

  /// 选中变体声明的 AUDIO 组名（诊断用，空 = 未声明独立音轨）。
  final String audioGroup;

  /// 变体声明了独立音频组、但组里没有任何带 URI 的 rendition：
  /// 只播画面必然无声，调用方必须如实提示/改走备选，
  /// 不能当作音画合一静默播放。
  final bool declaredAudioGroupMissing;

  bool get hasSeparateAudio => audioUrl.isNotEmpty;
}

/// 解析 master 并选源。不是 master（无变体）时返回 null，
/// 调用方按媒体播单直接处理。
HlsSourceSelection? selectHlsSource(String body, String baseUrl) {
  final master = parseMasterPlaylist(body, baseUrl);
  if (master.variants.isEmpty) return null;

  List<MediaRendition> usableAudio(VariantInfo v) => v.audioGroup.isEmpty
      ? const []
      : master.audio
          .where((a) => a.groupId == v.audioGroup && a.url.isNotEmpty)
          .toList();
  // RFC8216: AUDIO rendition 无 URI = 音频就在变体里（音画合一），
  // 不是缺失（2026-12-14 审计 #8）。
  bool muxedAudio(VariantInfo v) =>
      v.audioGroup.isNotEmpty &&
      master.audio.any((a) => a.groupId == v.audioGroup && a.url.isEmpty);

  // AC-3/EC-3 环绕与 AV1 在部分设备不可解/软解卡顿：同档优先
  // AAC/AVC，惩罚分只影响排序不排除（唯一变体仍可选）。
  int score(VariantInfo v) {
    final c = v.codecs.toLowerCase();
    var penalty = 0;
    if (c.contains('ac-3') || c.contains('ec-3')) penalty += 1 << 30;
    if (c.contains('av01')) penalty += 1 << 29;
    return v.bandwidth - penalty;
  }

  var best = master.variants.first;
  for (final v in master.variants) {
    if (score(v) > score(best)) best = v;
  }
  // 最高码率变体声明了独立音轨却拿不到声音播单、而低一档
  // 变体的音轨可用时，宁可降一档也要有声（无声高清不如
  // 有声次高清）；全都拿不到才如实标记 missing 交调用方。
  if (best.audioGroup.isNotEmpty && usableAudio(best).isEmpty && !muxedAudio(best)) {
    VariantInfo? withAudio;
    for (final v in master.variants) {
      if (usableAudio(v).isEmpty) continue;
      if (withAudio == null || v.bandwidth > withAudio.bandwidth) {
        withAudio = v;
      }
    }
    if (withAudio != null) best = withAudio;
  }
  final group = usableAudio(best);
  var audioUrl = '';
  var alternateAudioUrl = '';
  if (group.isNotEmpty) {
    // DEFAULT 优先，其余按声明顺序作备选链（去重）。
    final ordered = [
      ...group.where((a) => a.isDefault),
      ...group.where((a) => !a.isDefault),
    ];
    audioUrl = ordered.first.url;
    for (final r in ordered.skip(1)) {
      if (r.url != audioUrl) {
        alternateAudioUrl = r.url;
        break;
      }
    }
  }
  return HlsSourceSelection(
    videoUrl: best.url,
    audioUrl: audioUrl,
    alternateAudioUrl: alternateAudioUrl,
    audioGroup: best.audioGroup,
    declaredAudioGroupMissing: best.audioGroup.isNotEmpty &&
        audioUrl.isEmpty &&
        !muxedAudio(best),
  );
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

/// 独立音轨探测的结局分类：探测失败与「确认音画合一」必须
/// 区分——前者照原地址播可能播出无声画面，必须如实告诉
/// 用户并走备选链；旧实现两者都返回 null，是静默无声的
/// 来源之一（2026-12-13）。
enum SeparateAudioProbeStage {
  /// 探到独立音轨，[SeparateAudioProbeResult.selection] 可用。
  separateAudio,

  /// 确认无独立音轨（媒体播单或音画合一 master），照原地址播。
  noSeparateAudio,

  /// 变体声明了独立音频组但组里没有可用 rendition：
  /// 只播画面必然无声。
  missingRendition,

  /// 探测请求被服务器拒绝（带 HTTP 状态码）。
  httpError,

  /// 探测请求网络层失败（超时/连接/DNS，带错误摘要）。
  networkError,

  /// 探测响应不是可识别的 HLS 播单。
  invalidPlaylist,
}

class SeparateAudioProbeResult {
  const SeparateAudioProbeResult({
    required this.stage,
    this.selection,
    this.httpStatus,
    this.detail = '',
  });

  final SeparateAudioProbeStage stage;
  final HlsSourceSelection? selection;
  final int? httpStatus;

  /// 错误摘要（截断，不含完整签名地址）。
  final String detail;

  /// 探测没能确认声音形态：照原地址播有无声风险，必须提示。
  bool get probeFailed =>
      stage == SeparateAudioProbeStage.httpError ||
      stage == SeparateAudioProbeStage.networkError ||
      stage == SeparateAudioProbeStage.invalidPlaylist ||
      stage == SeparateAudioProbeStage.missingRendition;

  /// 给状态区的一行精确诊断（阶段 + HTTP 状态/组名）。
  String get diagnostic => switch (stage) {
        SeparateAudioProbeStage.separateAudio => S.tr('已探到独立声音轨'),
        SeparateAudioProbeStage.noSeparateAudio => S.tr('该源音画合一，无独立声音轨'),
        SeparateAudioProbeStage.missingRendition => S.tr(
            '声音轨探测：清单声明了独立音频组「{g}」却没有可用的声音地址，只播画面会无声',
            {'g': selection?.audioGroup ?? '-'}),
        SeparateAudioProbeStage.httpError => S.tr(
            '声音轨探测失败：抓取播放清单被拒绝（HTTP {c}），无法确认声音形态',
            {'c': '${httpStatus ?? '-'}'}),
        SeparateAudioProbeStage.networkError => S.tr(
            '声音轨探测失败：连不上播放清单（{e}），无法确认声音形态',
            {'e': detail}),
        SeparateAudioProbeStage.invalidPlaylist =>
          S.tr('声音轨探测失败：播放清单内容无法识别，无法确认声音形态'),
      };
}

/// 抓 master 播单并做独立音轨探测，带分类诊断。
/// 探测失败不抛错（调用方照原地址播不拖垮播放），但结局
/// 必须经 [SeparateAudioProbeResult.diagnostic] 如实呈现，
/// 绝不静默当作音画合一。
Future<SeparateAudioProbeResult> probeSeparateAudioSelection(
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
    if (res.statusCode != 200) {
      // 排空响应体让连接可复用/干净关闭，内容不入诊断。
      await res.stream.drain<void>().catchError((_) {});
      return SeparateAudioProbeResult(
        stage: SeparateAudioProbeStage.httpError,
        httpStatus: res.statusCode,
      );
    }
    final body = await res.stream.bytesToString();
    if (!body.contains('#EXTM3U')) {
      return const SeparateAudioProbeResult(
          stage: SeparateAudioProbeStage.invalidPlaylist);
    }
    final selection = selectHlsSource(body, res.request?.url.toString() ?? playlistUrl);
    if (selection == null) {
      // 媒体播单（无变体）：分段本身音画合一或源本无声。
      return const SeparateAudioProbeResult(
          stage: SeparateAudioProbeStage.noSeparateAudio);
    }
    if (selection.declaredAudioGroupMissing) {
      return SeparateAudioProbeResult(
        stage: SeparateAudioProbeStage.missingRendition,
        selection: selection,
      );
    }
    if (!selection.hasSeparateAudio) {
      return SeparateAudioProbeResult(
        stage: SeparateAudioProbeStage.noSeparateAudio,
        selection: selection,
      );
    }
    return SeparateAudioProbeResult(
      stage: SeparateAudioProbeStage.separateAudio,
      selection: selection,
    );
  } catch (e) {
    final s = '$e';
    return SeparateAudioProbeResult(
      stage: SeparateAudioProbeStage.networkError,
      detail: s.length > 80 ? '${s.substring(0, 80)}…' : s,
    );
  } finally {
    if (own) c.close();
  }
}

/// 旧入口保留兼容：只取选源，诊断走
/// [probeSeparateAudioSelection]。
Future<HlsSourceSelection?> fetchSeparateAudioSelection(
  String playlistUrl, {
  Map<String, String> headers = const {},
  http.Client? client,
}) async {
  final result = await probeSeparateAudioSelection(playlistUrl,
      headers: headers, client: client);
  return result.stage == SeparateAudioProbeStage.separateAudio
      ? result.selection
      : null;
}
