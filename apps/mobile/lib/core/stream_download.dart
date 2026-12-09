import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'hls_recorder.dart' show StreamChannel, StreamSourceException;
import 'l10n.dart';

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
    final dir = await getApplicationDocumentsDirectory();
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
  static bool isPlaylistUrl(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    return path.endsWith('.m3u8');
  }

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
    final docs = await getApplicationDocumentsDirectory();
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
      final res = await c
          .send(req)
          .timeout(const Duration(seconds: 30));
      if (res.statusCode != 200) {
        throw StreamSourceException(
          S.tr('下载失败：HTTP {c}', {'c': '${res.statusCode}'}),
        );
      }
      final total = res.contentLength ?? -1;
      var received = 0;
      final sink = file.openWrite();
      try {
        await for (final chunk in res.stream) {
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
}
