import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'flv_muxer.dart';
import 'hls_recorder.dart';
import 'l10n.dart';
import 'mp4_demuxer.dart';

/// 合并后播放（merge-then-play）：分离音视频源（YouTube
/// adaptive 配对、X 独立音轨 HLS）的可靠播放路线。
///
/// 为什么不用外挂音轨作主路：audio-add 时机、声音地址被
/// CDN 403、占位轨验证等在真机上反复出「有画无声」
/// （2026-12-12 多次实测）。常规下载器的做法是视频与音频
/// 分别解析、分别下载、本地合并——Dart http 拉流已实测
/// 206 可达（mpv 同地址 403），合并后单文件播放声音
/// 必然在、seek 可靠、下载即同一文件。
/// 代价：首播要等下载+合并（进度如实显示），长视频占
/// 存储；超限/失败时调用方回退外挂音轨，不死等。

/// 合并进度回调：阶段文案键 + 0–1 比例（未知为 null）。
typedef MergeProgress = void Function(String stage, double? fraction);

/// 两条 MP4 字节（纯画面 avc1 + 纯声音 mp4a）合并为 FLV
/// 字节（纯函数，可单测）。编码不支持抛 [Mp4Unsupported]，
/// 调用方回退外挂音轨并如实提示。
Uint8List mergeMp4PairToFlv(Uint8List videoBytes, Uint8List audioBytes) {
  final vInfo = parseMp4(videoBytes);
  final aInfo = parseMp4(audioBytes);
  if (!vInfo.hasVideo || vInfo.sps == null || vInfo.pps == null) {
    throw Mp4Unsupported(S.tr('画面轨不是可合并的 H.264 格式'));
  }
  if (!aInfo.hasAudio) {
    throw Mp4Unsupported(S.tr('声音轨不是可合并的 AAC 格式'));
  }
  final videoMuxer = H264FlvMuxer();
  final audioMuxer = AacFlvMuxer();
  final tags = <({int ts, int type, Uint8List payload})>[];
  var sentConfig = false;
  for (final sample in vInfo.samples.where((s) => s.isVideo)) {
    final data = Uint8List.sublistView(
        videoBytes, sample.offset, sample.offset + sample.size);
    final nals = <H264Nal>[];
    if (!sentConfig) {
      nals.add(H264Nal(7, vInfo.sps!));
      nals.add(H264Nal(8, vInfo.pps!));
      sentConfig = true;
    }
    nals.addAll(avccSampleToNals(data, vInfo.nalLengthSize));
    for (final tag in videoMuxer.feedNals(nals, sample.dtsMs,
        compositionMs: sample.ptsMs - sample.dtsMs)) {
      tags.add((ts: tag.ts, type: 9, payload: tag.payload));
    }
    for (final tag in videoMuxer.flush(sample.dtsMs,
        compositionMs: sample.ptsMs - sample.dtsMs)) {
      tags.add((ts: tag.ts, type: 9, payload: tag.payload));
    }
  }
  for (final sample in aInfo.samples.where((s) => !s.isVideo)) {
    final data = Uint8List.sublistView(
        audioBytes, sample.offset, sample.offset + sample.size);
    final frame = AacFrame(
      data: data,
      profile: aInfo.audioProfile,
      sampleRateIndex: aInfo.audioSampleRateIndex,
      channels: aInfo.audioChannels,
    );
    for (final tag in audioMuxer.feedFrame(frame, sample.ptsMs)) {
      tags.add((ts: tag.ts, type: 8, payload: tag.payload));
    }
  }
  if (tags.isEmpty) {
    throw Mp4Unsupported(S.tr('合并后没有可播放内容'));
  }
  tags.sort((a, b) => a.ts.compareTo(b.ts));
  final out = BytesBuilder()
    ..add([0x46, 0x4C, 0x56, 0x01, 0x05, 0, 0, 0, 9]) // FLV header
    ..add([0, 0, 0, 0]); // PreviousTagSize0
  for (final tag in tags) {
    final size = tag.payload.length;
    final ts = tag.ts < 0 ? 0 : tag.ts;
    out
      ..add([
        tag.type,
        (size >> 16) & 0xff, (size >> 8) & 0xff, size & 0xff,
        (ts >> 16) & 0xff, (ts >> 8) & 0xff, ts & 0xff,
        (ts >> 24) & 0xff,
        0, 0, 0, // StreamID
      ])
      ..add(tag.payload);
    final prev = 11 + size;
    out.add([
      (prev >> 24) & 0xff, (prev >> 16) & 0xff,
      (prev >> 8) & 0xff, prev & 0xff,
    ]);
  }
  return out.toBytes();
}

/// 合并播放准备器：下载配对并合并到缓存文件，返回本地路径。
class MergedPlayback {
  MergedPlayback._();

  /// 单轨上限：超限回退外挂音轨（长视频不整下）。
  static const int maxTrackBytes = 384 * 1024 * 1024;

  static Future<Directory> _cacheDir() async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}${Platform.pathSeparator}merged');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  /// 缓存键（纯函数）：主机+路径，签名查询串不入键
  /// （地址刷新后仍命中同一视频的合并文件）。
  static String cacheKeyFor(String videoUrl, String audioUrl) {
    String part(String u) {
      final uri = Uri.tryParse(u);
      if (uri == null) return u;
      // 稳定参数入键（itag/id 区分轨道与视频），易变签名
      // 参数（expire/sig/ip 等）不入键，地址刷新仍命中缓存。
      final stable = [
        for (final k in ['itag', 'id', 'mime', 'ei'])
          if (uri.queryParameters[k] != null) '$k=${uri.queryParameters[k]}',
      ].join('&');
      return '${uri.host}${uri.path}?$stable';
    }

    final raw = '${part(videoUrl)}|${part(audioUrl)}';
    var hash = 0x811c9dc5;
    for (final c in raw.codeUnits) {
      hash ^= c;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  /// 下载 YouTube 式 MP4 配对并合并为本地 FLV，返回路径。
  /// [onProgress] 报告下载/合并阶段。失败抛
  /// [StreamSourceException]，调用方回退外挂音轨。
  static Future<String> prepareMp4Pair({
    required String videoUrl,
    required String audioUrl,
    Map<String, String> headers = const {},
    Map<String, String> audioHeaders = const {},
    MergeProgress? onProgress,
    http.Client? client,
  }) async {
    final dir = await _cacheDir();
    final target = File(
        '${dir.path}${Platform.pathSeparator}${cacheKeyFor(videoUrl, audioUrl)}.flv');
    if (target.existsSync() && target.lengthSync() > 0) {
      return target.path;
    }
    final own = client == null;
    final c = client ?? http.Client();
    try {
      onProgress?.call('download-video', 0);
      final videoBytes = await _download(c, videoUrl, headers,
          (f) => onProgress?.call('download-video', f));
      onProgress?.call('download-audio', 0);
      final audioBytes = await _download(
          c, audioUrl, {...headers, ...audioHeaders},
          (f) => onProgress?.call('download-audio', f));
      onProgress?.call('merge', null);
      final Uint8List flv;
      try {
        flv = mergeMp4PairToFlv(videoBytes, audioBytes);
      } on Mp4Unsupported catch (e) {
        throw StreamSourceException(e.reason);
      }
      final tmp = File('${target.path}.part');
      await tmp.writeAsBytes(flv, flush: true);
      await tmp.rename(target.path);
      // 缓存只留最近 4 个合并文件，避免占满存储。
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.flv'))
          .toList()
        ..sort((a, b) =>
            b.lastModifiedSync().compareTo(a.lastModifiedSync()));
      for (final f in files.skip(4)) {
        try {
          await f.delete();
        } catch (_) {}
      }
      return target.path;
    } finally {
      if (own) c.close();
    }
  }

  static Future<Uint8List> _download(
    http.Client client,
    String url,
    Map<String, String> headers,
    void Function(double? fraction) onProgress,
  ) async {
    final req = http.Request('GET', Uri.parse(url));
    if (headers.isNotEmpty) req.headers.addAll(headers);
    final res = await client.send(req).timeout(const Duration(seconds: 30));
    if (res.statusCode != 200 && res.statusCode != 206) {
      throw StreamSourceException(
          S.tr('合并下载失败：HTTP {c}', {'c': '${res.statusCode}'}));
    }
    final total = res.contentLength ?? -1;
    if (total > maxTrackBytes) {
      throw StreamSourceException(S.tr('文件太大，改用流式播放'));
    }
    final builder = BytesBuilder();
    var received = 0;
    await for (final chunk in res.stream) {
      builder.add(chunk);
      received += chunk.length;
      if (received > maxTrackBytes) {
        throw StreamSourceException(S.tr('文件太大，改用流式播放'));
      }
      onProgress(total > 0 ? received / total : null);
    }
    if (received == 0) {
      throw StreamSourceException(S.tr('合并下载失败：服务器没有返回内容'));
    }
    return builder.toBytes();
  }
}
