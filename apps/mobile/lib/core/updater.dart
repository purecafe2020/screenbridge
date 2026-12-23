import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'app_data.dart';

import 'adb_bridge.dart';
import 'version.dart';
import '../core/l10n.dart';

class UpdateInfo {
  const UpdateInfo({
    required this.version,
    required this.notes,
    required this.url,
    required this.publishedAt,
    required this.assetName,
    this.sumsUrl,
  });

  final String version;
  final String notes;
  final String url;
  final String publishedAt;

  /// Release 里的安装包文件名（如 screenbridge-android-v0.15.0.apk）。
  final String assetName;

  /// SHA256SUMS-<platform>.txt 的下载地址。发版流程随包发布，下载完成后
  /// 必须校验哈希，不一致就删包并拒绝安装；旧版 Release 没有时跳过校验。
  final String? sumsUrl;
}

/// 从 GitHub Releases 检查更新。
///
/// 设计原则：任何失败都静默跳过——自动更新是锦上添花，绝不能影响主功能。
class Updater {
  static const String _repo = 'purecafe2020/screenbridge';
  static const String _api =
      'https://api.github.com/repos/$_repo/releases/latest';

  static int versionNumber(String raw) {
    final clean = raw.replaceFirst(RegExp(r'^v'), '');
    final parts = clean.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    int at(int i) => i < parts.length ? parts[i] : 0;
    return at(0) * 10000 + at(1) * 100 + at(2);
  }

  static Future<UpdateInfo?> check() async {
    try {
      final res = await http.get(
        Uri.parse(_api),
        headers: {'Accept': 'application/vnd.github+json'},
      ).timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) return null;

      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final tag = (body['tag_name'] as String?) ?? '';
      if (tag.isEmpty) return null;

      final assets = (body['assets'] as List?) ?? const [];
      // 每个平台只找自己能用的安装包，避免 Android 收到桌面包更新提示
      final desktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;
      String url = '';
      String assetName = '';
      String? sumsUrl;
      final sumsName = Platform.isAndroid
          ? 'sha256sums-android.txt'
          : (Platform.isWindows ? 'sha256sums-windows.txt' : null);
      for (final a in assets) {
        if (a is! Map) continue;
        final rawName = (a['name'] as String?) ?? '';
        final name = rawName.toLowerCase();
        if (sumsName != null && name == sumsName) {
          sumsUrl = (a['browser_download_url'] as String?) ?? '';
          continue;
        }
        final matches = desktop
            ? (name.endsWith('.zip') || name.endsWith('.exe') || name.endsWith('.dmg'))
            : name.endsWith('.apk');
        if (matches && url.isEmpty) {
          url = (a['browser_download_url'] as String?) ?? '';
          assetName = rawName;
        }
      }
      if (url.isEmpty) return null; // 没有适合本平台的安装包，不提示

      return UpdateInfo(
        version: tag,
        notes: (body['body'] as String?) ?? '',
        url: url,
        publishedAt: (body['published_at'] as String?) ?? '',
        assetName: assetName,
        sumsUrl: (sumsUrl == null || sumsUrl.isEmpty) ? null : sumsUrl,
      );
    } catch (_) {
      return null;
    }
  }

  /// 下载 SHA256SUMS 并比对安装包哈希。清单里找不到本包条目时视为
  /// 校验不通过（宁可不装，不能装一个没法确认来源的包）。
  static Future<bool> _verifySha256(File file, UpdateInfo info) async {
    final res = await http
        .get(Uri.parse(info.sumsUrl!))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) return false;
    String? expected;
    for (final line in res.body.split(RegExp(r'\r?\n'))) {
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length >= 2 && parts[1].replaceAll('*', '') == info.assetName) {
        expected = parts[0].toLowerCase();
        break;
      }
    }
    if (expected == null) return false;
    final sink = Sha256().newHashSink();
    await for (final chunk in file.openRead()) {
      sink.add(chunk);
    }
    sink.close();
    final digest = await sink.hash();
    final actual = digest.bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return actual == expected;
  }

  /// 更新包的默认保存目录：应用文档目录下的 updates/。
  /// 以前下到临时目录（文件名还是统一的 screenbridge-update.apk），
  /// 用户根本找不到；现在目录固定、文件名就是 Release 里的原始包名，
  /// 设置页也把这个路径亮出来（见「更新包保存位置」）。
  static Future<Directory> defaultUpdateDir() async {
    final docs = await AppData.documents();
    final dir =
        Directory('${docs.path}${Platform.pathSeparator}updates');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  // —— 保存位置可改（2026-12-10）：用户在设置里选定的目录（真实路径）
  // 持久化在 .sb_update_dir；为空 = 用默认目录。
  static const String _dirFile = '.sb_update_dir';
  static String _customDir = '';
  static bool get isCustomDir => _customDir.isNotEmpty;
  static String get customDir => _customDir;

  /// 纯函数：自定义路径非空用自定义，否则用默认（可单测）。
  static String resolveDirPath({
    required String customPath,
    required String defaultPath,
  }) =>
      customPath.trim().isNotEmpty ? customPath.trim() : defaultPath;

  static Future<void> loadCustomDir() async {
    try {
      final docs = await AppData.documents();
      final f = File('${docs.path}${Platform.pathSeparator}$_dirFile');
      if (f.existsSync()) _customDir = (await f.readAsString()).trim();
    } catch (_) {}
  }

  /// 设为新的保存目录；传空串 = 恢复默认。
  static Future<void> setCustomDir(String path) async {
    _customDir = path.trim();
    try {
      final docs = await AppData.documents();
      final f = File('${docs.path}${Platform.pathSeparator}$_dirFile');
      if (_customDir.isEmpty) {
        if (f.existsSync()) await f.delete();
      } else {
        await f.writeAsString(_customDir);
      }
    } catch (_) {}
  }

  /// 实际使用的更新包目录：优先用户选定的目录（建不出来时退回默认，
  /// 更新功能不能因为一个失效的自定义路径就整体罢工）。
  static Future<Directory> updateDir() async {
    final def = await defaultUpdateDir();
    if (_customDir.isEmpty) return def;
    try {
      final dir = Directory(_customDir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      return dir;
    } catch (_) {
      return def;
    }
  }

  static Future<String> updateDirPath() async => (await updateDir()).path;

  /// Android 备选位置：手机存储里的应用目录（真实路径，文件管理器能找到，
  /// 下载的 APK 也能直接安装）。Android 的任意文件夹授权给的是 URI 不是
  /// 路径，装不了 APK，所以只提供这两个真实路径二选一。
  static Future<String?> externalUpdateDirPath() async {
    try {
      final ext = await getExternalStorageDirectory();
      if (ext == null) return null;
      return '${ext.path}${Platform.pathSeparator}updates';
    } catch (_) {
      return null;
    }
  }

  /// Windows 文件夹选择对话框（系统自带，借 PowerShell 弹出——与分享
  /// 流程里借 PowerShell 写剪贴板是同一套路）。取消返回 null。
  static Future<String?> pickDirectoryWindows() async {
    const script = 'Add-Type -AssemblyName System.Windows.Forms; '
        '\$d = New-Object System.Windows.Forms.FolderBrowserDialog; '
        'if (\$d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) '
        '{ [Console]::Out.Write(\$d.SelectedPath) }';
    try {
      final r = await Process.run(
        'powershell',
        ['-NoProfile', '-STA', '-Command', script],
      ).timeout(const Duration(minutes: 3));
      final out = (r.stdout as String).trim();
      return out.isEmpty ? null : out;
    } catch (_) {
      return null;
    }
  }

  static Future<void> checkAndPrompt(BuildContext context) async {
    final info = await check();
    if (info == null) return;
    if (versionNumber(info.version) <= versionNumber(appVersion)) return;
    if (!context.mounted) return;

    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('发现新版本 {v}', {'v': info.version})),
        content: SingleChildScrollView(
          child: Text(
            info.notes.isEmpty ? S.tr('当前版本 {v}，是否更新？', {'v': appVersion}) : info.notes,
            style: Theme.of(ctx).textTheme.bodyMedium,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(S.tr('稍后')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(S.tr('下载更新')),
          ),
        ],
      ),
    );

    if (accepted == true && context.mounted) {
      await _downloadAndInstall(context, info);
    }
  }

  static Future<void> _downloadAndInstall(
    BuildContext context,
    UpdateInfo info,
  ) async {
    final progress = ValueNotifier<double>(-1);

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        title: Text(S.tr('正在下载更新包')),
        content: ValueListenableBuilder<double>(
          valueListenable: progress,
          builder: (_, value, __) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              LinearProgressIndicator(value: value < 0 ? null : value),
              const SizedBox(height: 12),
              Text(value < 0 ? S.tr('下载中…') : '${(value * 100).round()}%'),
            ],
          ),
        ),
      ),
    );

    try {
      final dir = await updateDir();
      final fileName =
          info.assetName.isNotEmpty ? info.assetName : 'screenbridge-update.apk';
      final file = File('${dir.path}${Platform.pathSeparator}$fileName');

      final request = http.Request('GET', Uri.parse(info.url));
      final response = await http.Client().send(request).timeout(
            const Duration(seconds: 120),
          );
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}');
      }

      final total = response.contentLength ?? -1;
      var received = 0;
      final sink = file.openWrite();
      await for (final chunk in response.stream) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) progress.value = (received / total).clamp(0.0, 1.0);
      }
      await sink.close();

      // 完整性校验：Release 附带 SHA256SUMS 时必须对上，对不上删包拒装
      if (info.sumsUrl != null) {
        final ok = await _verifySha256(file, info);
        if (!ok) {
          await file.delete().catchError((_) => file);
          throw StateError(S.tr('更新包校验失败（SHA-256 不一致），已拒绝安装'));
        }
      }

      if (!context.mounted) return;
      Navigator.of(context).pop();

      if (Platform.isAndroid) {
        await AdbBridge().installApk(file.path);
      } else {
        // 桌面端没有静默安装流程：打开目录让用户自己解压/安装
        await Process.start('explorer', ['/select,', file.path]);
      }

      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(S.tr(
              '更新包已下载到 {p}，请按提示完成安装。若系统提示签名冲突或版本降级，不要卸载旧版（会丢授权/配对/登录数据），先截图联系支持。',
              {'p': file.path},
            )),
            duration: const Duration(seconds: 8),
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.of(context).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(S.tr('更新失败：{e}', {'e': '$e'}))),
        );
      }
    } finally {
      progress.dispose();
    }
  }
}
