import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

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

  /// 更新包的固定保存目录：应用文档目录下的 updates/。
  /// 以前下到临时目录（文件名还是统一的 screenbridge-update.apk），
  /// 用户根本找不到；现在目录固定、文件名就是 Release 里的原始包名，
  /// 设置页也把这个路径亮出来（见「更新包保存位置」）。
  static Future<Directory> updateDir() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir =
        Directory('${docs.path}${Platform.pathSeparator}updates');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  static Future<String> updateDirPath() async => (await updateDir()).path;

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
              '更新包已下载到 {p}，请按提示完成安装',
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
