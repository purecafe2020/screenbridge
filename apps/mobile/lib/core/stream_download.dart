import 'dart:io';

import 'package:http/http.dart' as http;
import 'app_data.dart';

import 'hls_playlist.dart';
import 'hls_recorder.dart'
    show HlsRecorder, StreamChannel, StreamSegmentStats, StreamSourceException;
import 'l10n.dart';
import 'merged_playback.dart';
import 'pull_pacer.dart';
import 'range_proxy.dart' show needsBoundedRangeProxy;

/// 整文件下载的安全限制（对所有用户一视同仁，不是付费墙，是防滥用）：
/// 1. 单文件手动触发：一次只下一个，产品上不提供「全部下载/批量下载」
///    入口——把个人保存和批量搬运在产品形态上直接分开；
/// 2. 首次下载前有一次合规确认（仅保存有权内容、个人使用、不传播
///    牟利），确认后记住，不反复打扰；
/// 3. 同时只允许一个下载任务（界面层 _downloading 互斥）；
/// 4. 只作用于解析器合规取得的直链（见 StreamDownloader 类注释）。
class DownloadGuard {
  DownloadGuard._();

  static const String _consentFile = '.sb_dl_consent';
  static bool _consented = false;
  static bool get consented => _consented;

  /// 纯判定（可测）：未确认过 → 下载前需要先确认。
  static bool needsConsent(bool consented) => !consented;

  static Future<File> _file() async {
    final dir = await AppData.documents();
    return File('${dir.path}${Platform.pathSeparator}$_consentFile');
  }

  static Future<void> load() async {
    try {
      _consented = (await _file()).existsSync();
    } catch (_) {}
  }

  static Future<void> grant() async {
    _consented = true;
    try {
      await (await _file()).writeAsString('ok');
    } catch (_) {}
  }
}

/// 每日下载量状态（纯逻辑，可测）：按本地自然日统计「已完成」下载的
/// 文件数与总字节，跨日自动清零；取消/失败不计（不惩罚网络问题）。
class QuotaState {
  const QuotaState({this.day = '', this.count = 0, this.bytes = 0});

  final String day;
  final int count;
  final int bytes;

  /// 跨到新的一天就清零（day 不变则原样返回）。
  QuotaState rolled(String today) =>
      day == today ? this : QuotaState(day: today);

  /// 文件数或总字节任一到顶即视为用完。
  bool get exhausted =>
      count >= DownloadQuota.dailyMaxFiles ||
      bytes >= DownloadQuota.dailyMaxBytes;

  QuotaState afterDownload(String today, int size) {
    final r = rolled(today);
    return QuotaState(day: today, count: r.count + 1, bytes: r.bytes + size);
  }

  String encode() => '$day|$count|$bytes';

  static QuotaState decode(String s) {
    final parts = s.trim().split('|');
    if (parts.length != 3) return const QuotaState();
    return QuotaState(
      day: parts[0],
      count: int.tryParse(parts[1]) ?? 0,
      bytes: int.tryParse(parts[2]) ?? 0,
    );
  }
}

/// 每日下载量上限：防批量滥用的最后一道闸（安全向，对所有人一致）。
///
/// 定值思路：个人时移保存一天存五六集剧或一两部大片绰绰有余
/// （20 个文件 / 10 GiB），但批量搬运是几十上百个文件、几十 GB 起步，
/// 到顶即停、明天恢复。录制不计入：录制是实时进行的（播多久录多久），
/// 天然限速，滥用潜力与直链下载不是一个量级。
/// 说明白：这是客户端限制，本质是「明确的态度 + 摩擦成本」，不是
/// 无法绕过的强制执行——真正的防线是产品形态（无批量入口）。
class DownloadQuota {
  DownloadQuota._();

  static const int dailyMaxFiles = 20;
  static const int dailyMaxBytes = 10 * 1024 * 1024 * 1024; // 10 GiB

  static const String _quotaFile = '.sb_dl_quota';
  static QuotaState _state = const QuotaState();

  static String todayKey() {
    final n = DateTime.now();
    String p(int v) => v.toString().padLeft(2, '0');
    return '${n.year}-${p(n.month)}-${p(n.day)}';
  }

  static bool get exhausted {
    _state = _state.rolled(todayKey());
    return _state.exhausted;
  }

  static int get countToday => _state.rolled(todayKey()).count;
  static int get bytesToday => _state.rolled(todayKey()).bytes;

  static Future<File> _file() async {
    final dir = await AppData.documents();
    return File('${dir.path}${Platform.pathSeparator}$_quotaFile');
  }

  static Future<void> load() async {
    try {
      final f = await _file();
      if (!f.existsSync()) return;
      _state = QuotaState.decode(await f.readAsString()).rolled(todayKey());
    } catch (_) {}
  }

  /// 一个下载完整成功后记账并落盘。
  static Future<void> record(int size) async {
    _state = _state.afterDownload(todayKey(), size);
    try {
      await (await _file()).writeAsString(_state.encode());
    } catch (_) {}
  }
}

/// 解析结果整文件下载：把解析器拿到的直链文件完整下载到本机，
/// 不经过截图/录屏，所见即所得的原始文件，供用户自行使用。
///
/// 边界：只下载解析器已合规取得的直链（用户自备链接、公开内容、
/// 本人账号内容）；HLS 播放列表不是文件，完整保存走既有录制管线，
/// 这里如实拒绝并引导。下载带解析器给的播放头（防盗链 Referer 等，
/// 不含用户凭据）。
class StreamDownloader {
  StreamDownloader._();

  /// URL 指向的是播放列表（.m3u8）而不是媒体文件本身。
  static bool isPlaylistUrl(String url) =>
      // 与播放侧同口径：googlevideo manifest 无 .m3u8 后缀，
      // 旧判定会把清单文本存成 .mp4 冒充成功（审计 H3）。
      isHlsPlaylistUrl(url);

  /// 去掉文件名里的非法/麻烦字符，压掉连续空白，限长。
  static String sanitizeFileName(String name) {
    var s = name.replaceAll(RegExp(r'[\\/:*?"<>|\u0000-\u001f]'), ' ');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (s.length > 80) s = s.substring(0, 80).trim();
    return s;
  }

  /// 由频道名 + 直链后缀拼出本地文件名；后缀未知时默认 mp4。
  static String fileNameFor(StreamChannel c) {
    final path = Uri.tryParse(c.url)?.path ?? '';
    final m = RegExp(r'\.([A-Za-z0-9]{2,5})$').firstMatch(path);
    var ext = (m?.group(1) ?? 'mp4').toLowerCase();
    if (ext == 'm3u8') ext = 'mp4';
    final base = sanitizeFileName(c.name);
    return '${base.isEmpty ? 'stream' : base}.$ext';
  }

  /// 下载文件的固定目录：应用文档目录下 downloads/（路径会亮给用户）。
  static Future<Directory> downloadDir() async {
    final docs = await AppData.documents();
    final dir = Directory('${docs.path}${Platform.pathSeparator}downloads');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  /// 流式下载直链文件到 dir/fileName，边下边写不整载内存。
  /// onProgress(receivedBytes, totalBytes)，total 未知时为 -1。
  /// 失败时删除残缺文件并抛 StreamSourceException（如实报原因）。
  /// 传入 client 时调用方可 close() 取消（流会中断走失败清理）。
  static Future<File> downloadFile({
    required String url,
    Map<String, String> headers = const {},
    required Directory dir,
    required String fileName,
    void Function(int received, int total)? onProgress,
    http.Client? client,
  }) async {
    final own = client == null;
    final c = client ?? http.Client();
    final file = File('${dir.path}${Platform.pathSeparator}$fileName');
    try {
      final req = http.Request('GET', Uri.parse(url));
      if (headers.isNotEmpty) req.headers.addAll(headers);
      final res = await c.send(req).timeout(const Duration(seconds: 30));
      if (res.statusCode != 200) {
        throw StreamSourceException(
          S.tr('下载失败：HTTP {c}', {'c': '${res.statusCode}'}),
        );
      }
      final total = res.contentLength ?? -1;
      var received = 0;
      // googlevideo 直下限速（缓存复用本管线同受限）：
      // 用户主动下载可比播放快，但不无限全速拉——全速
      // 约 12.5MiB 后 403（VM 实测 2026-12-21）。逐片
      // 预留+等待，await for 背压让发送端降速。其余
      // CDN 不限（没这毛病，限了只拖慢用户）。
      final hints = mediaHintsFromUrl(url);
      final pacer = needsBoundedRangeProxy(url)
          ? PullPacer(
              rateBytesPerSec: downloadPaceRateBytesPerSec(
                role: 'video',
                totalBytes: hints.totalBytes,
                durationSeconds: hints.durationSeconds,
                bitrateBps: hints.bitrateBps,
              ),
              burstBytes: downloadPaceBurstBytes(role: 'video'),
            )
          : null;
      final sink = file.openWrite();
      try {
        await for (final chunk in res.stream) {
          if (pacer != null) {
            final wait = pacer.reserve(chunk.length);
            if (wait > Duration.zero) {
              await Future<void>.delayed(wait);
            }
          }
          sink.add(chunk);
          received += chunk.length;
          onProgress?.call(received, total);
        }
      } finally {
        await sink.close();
      }
      if (received == 0) {
        throw StreamSourceException(S.tr('下载失败：服务器没有返回内容'));
      }
      return file;
    } on StreamSourceException {
      if (file.existsSync()) await file.delete().catchError((_) => file);
      rethrow;
    } catch (e) {
      if (file.existsSync()) await file.delete().catchError((_) => file);
      throw StreamSourceException(S.tr('下载失败：{e}', {'e': '$e'}));
    } finally {
      if (own) c.close();
    }
  }

  /// 下载路由（纯函数）：单文件直下；HLS 点播走双路合流
  /// 管线整文件保存（含独立音轨，X 等平台不再被赶去录像）；
  /// HLS 直播没有完整文件，引导录像。
  static DownloadRoute routeFor(String url, {bool? hlsIsLive}) {
    if (!isPlaylistUrl(url)) return DownloadRoute.directFile;
    if (hlsIsLive == true) return DownloadRoute.liveRecordGuide;
    return DownloadRoute.hlsVod;
  }

  /// 探测 HLS 是否直播（媒体播单无 ENDLIST）。抓取失败抛
  /// StreamSourceException 如实报错，不猜。
  static Future<bool> probeHlsIsLive(
    String url, {
    Map<String, String> headers = const {},
    http.Client? client,
  }) async {
    final own = client == null;
    final c = client ?? http.Client();
    try {
      Future<String> fetchText(String u) async {
        final req = http.Request('GET', Uri.parse(u));
        if (headers.isNotEmpty) req.headers.addAll(headers);
        final res = await c.send(req).timeout(const Duration(seconds: 15));
        if (res.statusCode != 200) {
          throw StreamSourceException(
              S.tr('下载失败：HTTP {c}', {'c': '${res.statusCode}'}));
        }
        return res.stream.bytesToString();
      }

      final masterText = await fetchText(url);
      final selection = selectHlsSource(masterText, url);
      final mediaText =
          selection == null ? masterText : await fetchText(selection.videoUrl);
      final media = parseMediaPlaylist(mediaText, selection?.videoUrl ?? url);
      return !media.endList;
    } on StreamSourceException {
      rethrow;
    } catch (e) {
      throw StreamSourceException(S.tr('下载失败：{e}', {'e': '$e'}));
    } finally {
      if (own) c.close();
    }
  }

  /// 合流双轨下载合并（Pro，门控在 UI 入口）：画面轨与
  /// 声音轨分别下载（googlevideo 有界 Range 分块、声音
  /// 备选链重试），本地合并为带声音的 FLV 单文件落到
  /// 下载目录。复用已验证的 MergedPlayback 管线，不动
  /// 合流播放链；合并产物音画俱全才交付，失败抛
  /// MergedPlaybackException 带阶段诊断，绝不产出无声
  /// 文件冒充成功。单轨上限 384MiB（超限如实报错）。
  /// [client] 可由调用方 close() 取消。
  static Future<File> downloadMergedPair({
    required StreamChannel channel,
    required Directory dir,
    void Function(String stage, double progress)? onProgress,
    http.Client? client,
    Directory? cacheDirOverride,
  }) async {
    final mergedPath = await MergedPlayback.prepareMp4Pair(
      videoUrl: channel.url,
      audioUrl: channel.audioUrl,
      alternateAudioUrl:
          channel.fallbackUrl == channel.url ? channel.fallbackAudioUrl : '',
      headers: channel.headers,
      audioHeaders: channel.audioHeaders,
      client: client,
      cacheDirOverride: cacheDirOverride,
      onProgress: (stage, fraction) =>
          onProgress?.call(stage, mergedDownloadProgress(stage, fraction)),
    );
    final base = sanitizeFileName(channel.name);
    final target = File(
        '${dir.path}${Platform.pathSeparator}${base.isEmpty ? 'stream' : base}.flv');
    await File(mergedPath).copy(target.path);
    onProgress?.call('merge', 1);
    return target;
  }

  /// HLS 点播整文件下载：复用录制 v3 双路合流管线（独立
  /// 音轨 TS 包级合并，音画合一），录完整张播单后落到下载
  /// 目录。直播如实拒绝并引导录像。取消时调用方 stop
  /// 传入的 [recorder]，本方法抛取消异常且不留残缺文件。
  static Future<File> downloadHlsVod({
    required String url,
    Map<String, String> headers = const {},
    required Directory dir,
    required String fileName,
    void Function(StreamSegmentStats stats)? onProgress,
    HlsRecorder? recorder,
    bool Function()? isCancelled,
  }) async {
    if (await probeHlsIsLive(url, headers: headers)) {
      throw StreamSourceException(S.tr('这是直播流，没有完整文件可下载；点「录像」可保存正在播的内容'));
    }
    final rec = recorder ?? HlsRecorder();
    final recorded =
        await rec.start(url, headers: headers, onProgress: onProgress);
    if (isCancelled?.call() ?? false) {
      if (recorded.existsSync()) {
        await recorded.delete().catchError((_) => recorded);
      }
      throw StreamSourceException(S.tr('下载已取消'));
    }
    final ext = recorded.path.split('.').last.toLowerCase();
    final base = fileName.replaceAll(RegExp(r'\.[A-Za-z0-9]{2,5}$'), '');
    final target = File('${dir.path}${Platform.pathSeparator}$base.$ext');
    await recorded.copy(target.path);
    return target;
  }
}

/// 整文件下载的走法，见 [StreamDownloader.routeFor]。
enum DownloadRoute { directFile, hlsVod, liveRecordGuide }

/// 合流下载总进度（纯函数）：画面轨 0–70%、声音轨
/// 70–95%、合并 95–100%。fraction 未知时给阶段起点。
double mergedDownloadProgress(String stage, double? fraction) {
  final f = (fraction ?? 0).clamp(0.0, 1.0);
  return switch (stage) {
    'download-video' => f * 0.7,
    'download-audio' || 'download-audio-alt' => 0.7 + f * 0.25,
    _ => 0.95 + f * 0.05,
  };
}
