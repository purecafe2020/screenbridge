import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// 统一应用数据目录层（便携模式入口，2026-12-19）。
///
/// 为什么要这一层：此前全 App 40+ 处直调 path_provider 的
/// getApplicationDocumentsDirectory / getApplicationSupportDirectory /
/// getTemporaryDirectory，数据只能落在系统用户目录，Windows 绿色版
/// 换台电脑/换个文件夹就丢配置与授权。收口到这里后只需一处判断：
///
/// - 便携模式：exe 同目录存在 [markerFileName]（portable.txt）时
///   （仅 Windows），所有数据改落 exe 同目录的 [portableDirName]/
///   （portable-data/）下，整个文件夹拷走即带走全部数据（含授权文件；
///   服务端设备校验不变，拷到别的机器仍按设备规则走）。
///   目录名不用 data/：Flutter Windows 包里已有 data/flutter_assets，
///   同名会和程序资源混在一起，升级覆盖时容易误删。
///   documents = portable-data/ 本身，support = portable-data/support/，
///   temporary = portable-data/tmp/，与系统目录下的相对布局对应，
///   各模块原有文件名不变、无冲突。
/// - 非便携（默认，含 Android）：原样转发 path_provider，行为与
///   改动前逐字一致，老用户数据位置不动。
///
/// 标记只认 exe 同目录，不查当前工作目录：快捷方式的「起始位置」
/// 可以指向任何文件夹，查 cwd 会让数据悄悄换地方，用户无从察觉。
///
/// 便携目录不可写（装进 Program Files、只读介质等）时不硬撑：
/// 回退系统目录继续跑，并把原因记进 [portableFallbackReason]，
/// 首页启动时弹一条提示（见 home_page），不让用户以为数据在便携目录里。
///
/// 注意：便携模式不自动迁移系统目录里的旧配置；唯一例外是授权
/// 凭证与设备标识（见 License.load）：同机升级到便携包时从系统
/// 目录找回并拷入 portable-data，避免已注册用户升级后变免费版。
/// 设备标识一并迁移，服务端仍算同一台设备，不多占名额。
class AppData {
  AppData._();

  /// 便携标记文件名，放在 exe 同目录（CI 便携包内置，删掉即回系统目录）。
  static const String markerFileName = 'portable.txt';

  /// 便携数据目录名（exe 同目录下）。不用 data/，见类注释。
  static const String portableDirName = 'portable-data';

  /// 是否检测到便携标记（不论最终是否成功启用）。
  static bool get portableRequested => _portableRequested;

  /// 是否已成功启用便携模式（标记存在且目录可写）。
  static bool get isPortable => _portableRoot != null;

  /// 便携数据根目录（portable-data/）；非便携/回退时为 null。
  static Directory? get portableRoot => _portableRoot;

  /// 检测到标记但回退系统目录的原因（给 UI 提示/诊断用）；
  /// 未请求便携或便携成功时为 null。
  static String? get portableFallbackReason => _fallbackReason;

  static bool _portableRequested = false;
  static Directory? _portableRoot;
  static String? _fallbackReason;
  static Future<void>? _initFuture;

  // —— 测试注入点（生产代码不要碰）——
  static String? _debugExecutablePath;
  static bool? _debugIsWindows;
  static Future<Directory> Function()? _debugDocumentsProvider;
  static Future<Directory> Function()? _debugSupportProvider;
  static Future<Directory> Function()? _debugTemporaryProvider;

  /// 纯逻辑：给定 exe 路径，返回便携数据根目录候选；
  /// 标记不存在或非 Windows 返回 null。可单测，不碰真实文件系统
  /// 以外的东西（[markerExists] 可注入）。
  static Directory? portableRootCandidate({
    required String executablePath,
    required bool isWindows,
    bool Function(String markerPath)? markerExists,
  }) {
    if (!isWindows) return null;
    final exeDir = File(executablePath).parent.path;
    final sep = Platform.pathSeparator;
    final markerPath = '$exeDir$sep$markerFileName';
    final exists =
        markerExists?.call(markerPath) ?? File(markerPath).existsSync();
    if (!exists) return null;
    return Directory('$exeDir$sep$portableDirName');
  }

  /// 启动时调用一次（main 里，任何读配置的代码之前）：检测标记、
  /// 建目录并做写探针，结果缓存。重复调用直接返回同一 Future。
  /// 各目录方法也会懒触发 init，所以漏调不会出错，只是首帧前
  /// 拿不到 [portableFallbackReason] 做提示。
  static Future<void> init() => _initFuture ??= _init();

  static Future<void> _init() async {
    try {
      final candidate = portableRootCandidate(
        executablePath: _debugExecutablePath ?? Platform.resolvedExecutable,
        isWindows: _debugIsWindows ?? Platform.isWindows,
      );
      if (candidate == null) return;
      _portableRequested = true;
      await candidate.create(recursive: true);
      // 写探针：目录建得出来不等于写得进去（只读介质/权限）。
      // 探针文件写完即删，不留痕迹。
      final probe =
          File('${candidate.path}${Platform.pathSeparator}.sb_write_probe');
      await probe.writeAsString('ok', flush: true);
      await probe.delete();
      _portableRoot = candidate;
    } catch (e) {
      _portableRoot = null;
      _fallbackReason = '检测到 portable.txt，但便携数据目录不可写，已回退系统目录：$e';
      debugPrint('[AppData] $_fallbackReason');
    }
  }

  /// 原 getApplicationDocumentsDirectory 的统一入口：
  /// 便携时为 portable-data/，否则系统文档目录（行为不变）。
  static Future<Directory> documents() => _resolve(
      null, _debugDocumentsProvider ?? getApplicationDocumentsDirectory);

  /// documents 的全部候选位置（主目录在前）：便携目录与系统文档
  /// 目录互为备选。升级换包形态（普通包↔便携包）时授权文件可能
  /// 留在另一处，License 靠它找回，避免注册信息「丢失」。
  static Future<List<Directory>> documentsCandidates() async {
    final dirs = <Directory>[];
    void add(Directory d) {
      if (!dirs.any((e) => e.path == d.path)) dirs.add(d);
    }

    add(await documents());
    try {
      add(await (_debugDocumentsProvider ??
          getApplicationDocumentsDirectory)());
    } catch (_) {}
    // exe 同目录 portable-data（无标记跑普通包时也查，防便携数据孤儿）
    if (_debugIsWindows ?? Platform.isWindows) {
      final exeDir =
          File(_debugExecutablePath ?? Platform.resolvedExecutable).parent.path;
      add(Directory('$exeDir${Platform.pathSeparator}$portableDirName'));
    }
    return dirs;
  }

  /// 原 getApplicationSupportDirectory 的统一入口：
  /// 便携时为 portable-data/support/，否则系统支持目录（行为不变）。
  static Future<Directory> support() => _resolve(
      'support', _debugSupportProvider ?? getApplicationSupportDirectory);

  /// 原 getTemporaryDirectory 的统一入口：
  /// 便携时为 portable-data/tmp/（不往系统临时目录留痕迹），
  /// 否则系统临时目录（行为不变）。
  static Future<Directory> temporary() async {
    try {
      return await _resolve(
          'tmp', _debugTemporaryProvider ?? getTemporaryDirectory);
    } catch (_) {
      // 无 Flutter binding 的纯 Dart/单测环境里 path_provider 通道
      // 不可用；临时目录回退系统临时目录即可（原 systemTemp 行为），
      // 不能让录制/切片因此整体失败。便携模式不走这里（_resolve
      // 命中 portable-data 时不调系统提供者）。
      return Directory.systemTemp;
    }
  }

  /// Directory.systemTemp.createTemp 的便携感知替代：便携时子目录
  /// 建在 portable-data/tmp/ 下，不往系统临时目录留痕迹；非便携时
  /// 与 systemTemp.createTemp 行为一致（系统临时目录下随机子目录）。
  static Future<Directory> createTemp(String prefix) async {
    final base = await temporary();
    return base.createTemp(prefix);
  }

  /// 临时文件路径的便携感知替代（原
  /// '\${Directory.systemTemp.path}/name' 拼接）：便携时落在
  /// portable-data/tmp/ 下。只拼路径不建文件，调用方自行写入。
  static Future<File> tempFile(String name) async {
    final base = await temporary();
    return File('${base.path}${Platform.pathSeparator}$name');
  }

  static Future<Directory> _resolve(
    String? subdir,
    Future<Directory> Function() systemProvider,
  ) async {
    await init();
    final root = _portableRoot;
    if (root == null) return systemProvider();
    final dir = subdir == null
        ? root
        : Directory('${root.path}${Platform.pathSeparator}$subdir');
    try {
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir;
    } catch (e) {
      // 探针时可写、后来写不了（磁盘满/被拔走）：单次回退系统目录，
      // 不整体翻车；原因留痕供诊断。
      _fallbackReason ??= '便携数据目录写入失败，本次回退系统目录：$e';
      debugPrint('[AppData] portable dir failed, fallback: $e');
      return systemProvider();
    }
  }

  /// 已撤除功能留下的孤儿配置文件（做减法清理）：只删这几个
  /// 精确文件名，不碰用户数据（订阅/收藏/历史/授权/下载不动）。
  /// - .sb_parse_backend：自建解析网关地址（2026-12-25 撤除）
  /// - .sb_growth：设置页推广入口 Star 计数缓存（同批撤除）
  /// - .sb_manual_proxy：旧手填代理地址（2026-12-25 撤除，
  ///   网络只走系统/用户自身网络；旧文件含凭据，一并清掉）
  static const List<String> retiredStoreFiles = [
    '.sb_parse_backend',
    '.sb_growth',
    '.sb_manual_proxy',
  ];

  /// 启动时清理孤儿配置（幂等、失败静默）：普通包与便携包
  /// 两个候选目录都扫，避免换包形态后残留。
  static Future<void> cleanupRetiredStores() async {
    try {
      for (final dir in await documentsCandidates()) {
        for (final name in retiredStoreFiles) {
          try {
            final f = File('${dir.path}${Platform.pathSeparator}$name');
            if (await f.exists()) await f.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// 测试专用：重置缓存并注入 exe 路径/平台/系统目录提供者。
  @visibleForTesting
  static void resetForTest({
    String? executablePath,
    bool? isWindows,
    Future<Directory> Function()? documentsProvider,
    Future<Directory> Function()? supportProvider,
    Future<Directory> Function()? temporaryProvider,
  }) {
    _portableRequested = false;
    _portableRoot = null;
    _fallbackReason = null;
    _initFuture = null;
    _debugExecutablePath = executablePath;
    _debugIsWindows = isWindows;
    _debugDocumentsProvider = documentsProvider;
    _debugSupportProvider = supportProvider;
    _debugTemporaryProvider = temporaryProvider;
  }
}
