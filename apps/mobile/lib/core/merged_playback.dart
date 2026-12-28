import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'app_data.dart';

import 'flv_muxer.dart';
import 'hls_recorder.dart';
import 'l10n.dart';
import 'mp4_demuxer.dart';
import 'pull_pacer.dart';

/// 是否 googlevideo 主机（纯函数）：这类地址对整文件
/// open-ended GET 常直接 403（ANDROID 客户端签发地址
/// 真机实测 2026-12-14，画面轨下载 HTTP 403 合流根本
/// 没执行），只认有界 Range 分块；其余 CDN 保持整下。
bool isGoogleVideoHost(String url) {
  final host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
  return host == 'googlevideo.com' || host.endsWith('.googlevideo.com');
}

/// 分块大小：4MiB。太小请求数爆炸，太大又接近整下形态
/// 容易再被拒；yt-dlp 对同类地址用有界分块同理。
const int mergeDownloadChunkBytes = 4 * 1024 * 1024;

/// 有界 Range 头（纯函数）：bytes=start-end（含端点）。
String chunkRangeHeader(int start, int chunkBytes) =>
    'bytes=$start-${start + chunkBytes - 1}';

/// 把 Range 写进 URL 查询参数（纯函数）：googlevideo 也认
/// &range=start-end 形态（签名不覆盖 range 参数，yt-dlp
/// 同路线）；Range 头形态被 403 时换这种再试一次。
String addRangeQueryParam(String url, int start, int chunkBytes) {
  final uri = Uri.parse(url);
  final params = Map<String, String>.from(uri.queryParameters);
  params['range'] = '$start-${start + chunkBytes - 1}';
  return uri.replace(queryParameters: params).toString();
}

/// 解析 Content-Range 头（纯函数）：bytes start-end/total，
/// total 未知（*）或头缺失返回 null。
({int start, int end, int? total})? parseContentRange(String? header) {
  if (header == null) return null;
  final m = RegExp(r'bytes\s+(\d+)-(\d+)/(\d+|\*)').firstMatch(header.trim());
  if (m == null) return null;
  return (
    start: int.parse(m.group(1)!),
    end: int.parse(m.group(2)!),
    total: m.group(3) == '*' ? null : int.parse(m.group(3)!),
  );
}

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

/// 合并失败发生在哪个阶段：状态区诊断必须能区分是画面
/// 下载、声音下载还是格式合并出的问题（带 HTTP 状态码），
/// 不能只报一句「声音轨加载失败」让用户猜（2026-12-13）。
enum MergeFailureStage {
  downloadVideo,
  downloadAudio,
  mergeFormat,
  tooLarge,
  emptyResponse,
  network,
}

/// 带阶段与 HTTP 状态的合并失败。继承 [StreamSourceException]
/// 保持既有 catch 兼容；[diagnostic] 是给状态区的一行。
class MergedPlaybackException extends StreamSourceException {
  MergedPlaybackException(
    super.message, {
    required this.stage,
    this.httpStatus,
    this.track = '',
  });

  final MergeFailureStage stage;
  final int? httpStatus;

  /// 出问题的是哪条轨：'video' / 'audio' / ''（合并阶段）。
  final String track;

  String get diagnostic {
    final stageLabel = switch (stage) {
      MergeFailureStage.downloadVideo => S.tr('下载画面轨'),
      MergeFailureStage.downloadAudio => S.tr('下载声音轨'),
      MergeFailureStage.mergeFormat => S.tr('合并音视频格式'),
      MergeFailureStage.tooLarge => S.tr('文件过大'),
      MergeFailureStage.emptyResponse => S.tr('服务器返回空内容'),
      MergeFailureStage.network => S.tr('网络连接'),
    };
    final httpPart = httpStatus == null ? '' : ' HTTP $httpStatus';
    return S.tr('合并播放失败（{stage}{http}）：{m}',
        {'stage': stageLabel, 'http': httpPart, 'm': message});
  }
}

/// 该合并失败是否值得「只重下声音轨再合并一次」（纯函数）：
/// 网络抖动/5xx/空响应可重试；403/404 是地址被拒/失效，
/// 同地址重试无意义，应换备选格式/客户端；格式不支持
/// 同字节重试也无意义，换备选声音格式才行。
bool mergeFailureRetryable(MergeFailureStage stage, int? httpStatus) {
  return switch (stage) {
    MergeFailureStage.network || MergeFailureStage.emptyResponse => true,
    MergeFailureStage.downloadAudio ||
    MergeFailureStage.downloadVideo =>
      httpStatus != null && httpStatus >= 500,
    MergeFailureStage.mergeFormat || MergeFailureStage.tooLarge => false,
  };
}

/// 声音轨失败后下一步动作（纯函数，备选链决策）：
/// 先同格式只重下声音轨（瞬时失败），再换备选声音格式
/// （m4a↔opus 等），都没有才放弃合并、回退外挂音轨并
/// 如实提示。返回 'retry-audio' / 'alternate-audio' / 'give-up'。
String nextAudioMergeAction({
  required MergeFailureStage stage,
  required int? httpStatus,
  required bool audioRetried,
  required bool hasAlternateAudio,
  required bool alternateTried,
}) {
  if (!audioRetried && mergeFailureRetryable(stage, httpStatus)) {
    return 'retry-audio';
  }
  if (hasAlternateAudio && !alternateTried) return 'alternate-audio';
  return 'give-up';
}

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
  // 合并产物必须音画俱全：缺任一轨宁可如实失败走备选链，
  // 绝不产出无声/无画文件冒充合并成功。
  if (!tags.any((t) => t.type == 8)) {
    throw Mp4Unsupported(S.tr('合并后没有声音轨'));
  }
  if (!tags.any((t) => t.type == 9)) {
    throw Mp4Unsupported(S.tr('合并后没有画面轨'));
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
      (prev >> 24) & 0xff,
      (prev >> 16) & 0xff,
      (prev >> 8) & 0xff,
      prev & 0xff,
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
    final tmp = await AppData.temporary();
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
  /// [MergedPlaybackException]（带阶段/HTTP 状态），调用方
  /// 回退外挂音轨并把诊断呈现给用户。
  ///
  /// 声音备选链（画面字节只下一次）：声音下载瞬时失败
  /// （网络/5xx/空响应）只重下声音轨再合并；仍失败或格式
  /// 不支持时换 [alternateAudioUrl]（另一声音格式，如
  /// m4a↔opus）下载+合并；都没有才抛错。
  static Future<String> prepareMp4Pair({
    required String videoUrl,
    required String audioUrl,
    String alternateAudioUrl = '',
    Map<String, String> headers = const {},
    Map<String, String> audioHeaders = const {},
    MergeProgress? onProgress,
    http.Client? client,
    Directory? cacheDirOverride,
    int chunkBytes = mergeDownloadChunkBytes,
  }) async {
    final dir = cacheDirOverride ?? await _cacheDir();
    final target = File(
        '${dir.path}${Platform.pathSeparator}${cacheKeyFor(videoUrl, audioUrl)}.flv');
    if (target.existsSync() && target.lengthSync() > 0) {
      return target.path;
    }
    final own = client == null;
    final c = client ?? http.Client();
    try {
      onProgress?.call('download-video', 0);
      final videoBytes = await _download(
          c, videoUrl, headers, (f) => onProgress?.call('download-video', f),
          track: 'video', chunkBytes: chunkBytes);
      final flv = await _downloadAudioAndMerge(
        c,
        videoBytes: videoBytes,
        audioUrl: audioUrl,
        alternateAudioUrl: alternateAudioUrl,
        headers: {...headers, ...audioHeaders},
        onProgress: onProgress,
        chunkBytes: chunkBytes,
      );
      final tmp = File('${target.path}.part');
      await tmp.writeAsBytes(flv, flush: true);
      try {
        await tmp.rename(target.path);
      } on FileSystemException {
        // Windows rename 不覆盖已存在文件（如零长残留目标）：
        // 删旧再改名，与 resolved_stream_cache 同款兜底。
        if (await target.exists()) await target.delete();
        await tmp.rename(target.path);
      }
      // 缓存只留最近 4 个合并文件，避免占满存储。
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.flv'))
          .toList()
        ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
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

  /// 声音轨下载+合并的备选链：首选声音 →（瞬时失败）只重下
  /// 声音 → 备选声音格式。画面字节复用，不重复下载。
  /// 全部失败抛最后一次的 [MergedPlaybackException]，并在
  /// 文案里带上首选失败原因（诊断不丢首因）。
  static Future<Uint8List> _downloadAudioAndMerge(
    http.Client client, {
    required Uint8List videoBytes,
    required String audioUrl,
    required String alternateAudioUrl,
    required Map<String, String> headers,
    MergeProgress? onProgress,
    int chunkBytes = mergeDownloadChunkBytes,
  }) async {
    final hasAlternate =
        alternateAudioUrl.isNotEmpty && alternateAudioUrl != audioUrl;
    var currentUrl = audioUrl;
    var audioRetried = false;
    var alternateTried = false;
    MergedPlaybackException? firstFailure;
    while (true) {
      try {
        onProgress?.call(
            alternateTried ? 'download-audio-alt' : 'download-audio', 0);
        final audioBytes = await _download(client, currentUrl, headers,
            (f) => onProgress?.call('download-audio', f),
            track: 'audio', chunkBytes: chunkBytes);
        onProgress?.call('merge', null);
        try {
          return mergeMp4PairToFlv(videoBytes, audioBytes);
        } on Mp4Unsupported catch (e) {
          throw MergedPlaybackException(e.reason,
              stage: MergeFailureStage.mergeFormat, track: 'audio');
        }
      } on MergedPlaybackException catch (e) {
        firstFailure ??= e;
        final action = nextAudioMergeAction(
          stage: e.stage,
          httpStatus: e.httpStatus,
          audioRetried: audioRetried,
          hasAlternateAudio: hasAlternate,
          alternateTried: alternateTried,
        );
        if (action == 'retry-audio') {
          audioRetried = true;
          continue;
        }
        if (action == 'alternate-audio') {
          alternateTried = true;
          currentUrl = alternateAudioUrl;
          continue;
        }
        if (!identical(firstFailure, e)) {
          throw MergedPlaybackException(
            S.tr('{m}（首选声音轨先失败：{first}）',
                {'m': e.message, 'first': firstFailure.diagnostic}),
            stage: e.stage,
            httpStatus: e.httpStatus,
            track: e.track,
          );
        }
        rethrow;
      }
    }
  }

  static Future<Uint8List> _download(
    http.Client client,
    String url,
    Map<String, String> headers,
    void Function(double? fraction) onProgress, {
    required String track,
    int chunkBytes = mergeDownloadChunkBytes,
  }) async {
    final downloadStage = track == 'audio'
        ? MergeFailureStage.downloadAudio
        : MergeFailureStage.downloadVideo;

    MergedPlaybackException httpError(int status) => MergedPlaybackException(
          S.tr('服务器拒绝了下载请求（地址可能已过期或防盗链拦截）'),
          stage: downloadStage,
          httpStatus: status,
          track: track,
        );
    MergedPlaybackException networkError(Object e) {
      final s = '$e';
      return MergedPlaybackException(
        S.tr('连不上播放服务器：{e}',
            {'e': s.length > 80 ? '${s.substring(0, 80)}…' : s}),
        stage: MergeFailureStage.network,
        track: track,
      );
    }

    Future<http.StreamedResponse> send(String u, Map<String, String> h) async {
      try {
        final req = http.Request('GET', Uri.parse(u));
        if (h.isNotEmpty) req.headers.addAll(h);
        return await client.send(req).timeout(const Duration(seconds: 30));
      } catch (e) {
        throw networkError(e);
      }
    }

    Future<Uint8List> readAll(http.StreamedResponse res, int? total,
        {int alreadyReceived = 0, PullPacer? pacer}) async {
      if (total != null && total > maxTrackBytes) {
        throw MergedPlaybackException(S.tr('文件太大，改用流式播放'),
            stage: MergeFailureStage.tooLarge, track: track);
      }
      final builder = BytesBuilder();
      var received = 0;
      try {
        await for (final chunk in res.stream) {
          // 整文件 200 形态的限速：逐片预留+等待，await
          // for 暂停订阅形成背压，发送端随之降速——
          // googlevideo 不许无限全速拉（403 触发线）。
          if (pacer != null) {
            final wait = pacer.reserve(chunk.length);
            if (wait > Duration.zero) {
              await Future<void>.delayed(wait);
            }
          }
          builder.add(chunk);
          received += chunk.length;
          if (alreadyReceived + received > maxTrackBytes) {
            throw MergedPlaybackException(S.tr('文件太大，改用流式播放'),
                stage: MergeFailureStage.tooLarge, track: track);
          }
          if (total != null && total > 0) {
            onProgress((alreadyReceived + received) / total);
          }
        }
      } on MergedPlaybackException {
        rethrow;
      } catch (e) {
        final s = '$e';
        throw MergedPlaybackException(
          S.tr('下载中途中断：{e}',
              {'e': s.length > 80 ? '${s.substring(0, 80)}…' : s}),
          stage: MergeFailureStage.network,
          track: track,
        );
      }
      return builder.toBytes();
    }

    // 非 googlevideo：整文件下载（既有已验证路径，不动）。
    if (!isGoogleVideoHost(url)) {
      final res = await send(url, headers);
      if (res.statusCode != 200 && res.statusCode != 206) {
        await res.stream.drain<void>().catchError((_) {});
        throw httpError(res.statusCode);
      }
      final bytes = await readAll(res, res.contentLength);
      if (bytes.isEmpty) {
        throw MergedPlaybackException(S.tr('服务器没有返回内容'),
            stage: MergeFailureStage.emptyResponse, track: track);
      }
      onProgress(1);
      return bytes;
    }

    // googlevideo 下载限速（pull_pacer）：用户主动下载
    // 可比播放快（约 4x 码率/默认 video 4MiB/s），但
    // 不无限全速——全速拉约 12.5MiB 后 403（VM 实测
    // 2026-12-21），缓存/下载与播放同受此限。突发
    // 额度内零等待，之后拉下一块前暂停攒令牌。
    final hints = mediaHintsFromUrl(url);
    final pacer = PullPacer(
      rateBytesPerSec: downloadPaceRateBytesPerSec(
        role: track,
        totalBytes: hints.totalBytes,
        durationSeconds: hints.durationSeconds,
        bitrateBps: hints.bitrateBps,
      ),
      burstBytes: downloadPaceBurstBytes(role: track),
    );

    // googlevideo：有界 Range 分块下载。整文件 open-ended
    // GET 会被 403（ANDROID 签发地址真机实测），分块是
    // 播放器/yt-dlp 同款请求形状。头带签发客户端 UA
    // （headers 已由解析层填好），Range 头形态被 403 时
    // 换 &range= 查询参数形态再试（只换一次）。
    final builder = BytesBuilder();
    var offset = 0;
    int? total;
    var useQueryRange = false;
    while (true) {
      final paceWait = pacer.reserve(chunkBytes);
      if (paceWait > Duration.zero) {
        await Future<void>.delayed(paceWait);
      }
      final reqUrl =
          useQueryRange ? addRangeQueryParam(url, offset, chunkBytes) : url;
      final reqHeaders = {
        ...headers,
        if (!useQueryRange) 'Range': chunkRangeHeader(offset, chunkBytes),
      };
      final res = await send(reqUrl, reqHeaders);
      if (res.statusCode == 403 && !useQueryRange && offset == 0) {
        await res.stream.drain<void>().catchError((_) {});
        pacer.refund(chunkBytes); // 没拉到字节，换形态重拉不双扣
        useQueryRange = true;
        continue;
      }
      if (res.statusCode == 200 && offset == 0) {
        // 服务器忽略 Range 整文件返回：照单全收，不拼块
        // （逐片限速读，见 readAll pacer）。预留的分块
        // 额度先退还，readAll 按实际片长重新预留。
        pacer.refund(chunkBytes);
        final bytes = await readAll(res, res.contentLength, pacer: pacer);
        if (bytes.isEmpty) {
          throw MergedPlaybackException(S.tr('服务器没有返回内容'),
              stage: MergeFailureStage.emptyResponse, track: track);
        }
        onProgress(1);
        return bytes;
      }
      if (res.statusCode != 206) {
        await res.stream.drain<void>().catchError((_) {});
        // 416 且已有数据：分块正好下完（total 未知时）。
        if (res.statusCode == 416 && offset > 0) break;
        throw httpError(res.statusCode);
      }
      final range = parseContentRange(res.headers['content-range']);
      if (total == null && range?.total != null) {
        total = range!.total;
        // 总长后知+时长提示：限速修正为约 4x 真实码率
        // （4K 不被默认 4MiB/s 拖太久，低码率不全速）。
        if (hints.durationSeconds != null) {
          pacer.updateRate(downloadPaceRateBytesPerSec(
            role: track,
            totalBytes: total,
            durationSeconds: hints.durationSeconds,
            bitrateBps: hints.bitrateBps,
          ));
        }
      }
      if (total != null && total > maxTrackBytes) {
        await res.stream.drain<void>().catchError((_) {});
        throw MergedPlaybackException(S.tr('文件太大，改用流式播放'),
            stage: MergeFailureStage.tooLarge, track: track);
      }
      final chunk = await readAll(res, total, alreadyReceived: offset);
      // 短块（尾块/限块）退还多预留的额度，不白等。
      if (chunk.length < chunkBytes) {
        pacer.refund(chunkBytes - chunk.length);
      }
      if (chunk.isEmpty) break;
      builder.add(chunk);
      offset += chunk.length;
      if (total != null && offset >= total) break;
      if (chunk.length < chunkBytes && total == null) break;
    }
    if (offset == 0) {
      throw MergedPlaybackException(S.tr('服务器没有返回内容'),
          stage: MergeFailureStage.emptyResponse, track: track);
    }
    onProgress(1);
    return builder.toBytes();
  }
}
