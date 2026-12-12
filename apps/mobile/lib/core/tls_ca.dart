import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';

/// 内置 CA 根证书包（Mozilla 根证书，curl.se 提取的 cacert.pem，
/// MPL-2.0，约 189KB）。
///
/// 为什么需要：media_kit 捆绑的 libmpv 在 Windows 上不读系统
/// 证书库，其内置 CA 集合对部分证书链（如 googlevideo 的
/// Google Trust Services 链）校验失败，表现为「播放服务器证书
/// 校验失败」，而 Facebook/抖音等主机却能播（2026-12-12 真机）。
/// 把 Mozilla CA 包随 App 分发，启动播放前解到应用支持目录，
/// 通过 mpv 的 tls-ca-file 属性喂给 libmpv，画面流与合流
/// 外挂音轨共用同一播放器属性，一并覆盖。
const String caBundleAsset = 'assets/cacert.pem';
const String caBundleFileName = 'cacert.pem';

/// 是否需要（重）写 CA 包：文件不存在或长度与内置资产不一致
/// （App 升级换了新包）时写。纯函数，可单测。
bool needsCaBundleWrite(int? existingLength, int assetLength) =>
    existingLength == null || existingLength != assetLength;

/// 确保 CA 包已解到应用支持目录，返回文件路径；任何失败返回
/// null（播放退化为 libmpv 默认 CA，由错误诊断如实呈现，
/// 不拖垮播放）。[loadAsset]/[supportDir] 可注入便于单测。
Future<String?> ensureCaBundlePath({
  Future<List<int>> Function(String asset)? loadAsset,
  Future<Directory> Function()? supportDir,
}) async {
  try {
    final bytes = await (loadAsset?.call(caBundleAsset) ??
        rootBundle
            .load(caBundleAsset)
            .then((d) => d.buffer.asUint8List()));
    if (bytes.isEmpty) return null;
    final dir = await (supportDir?.call() ?? getApplicationSupportDirectory());
    final file = File('${dir.path}/$caBundleFileName');
    int? existing;
    if (await file.exists()) existing = await file.length();
    if (needsCaBundleWrite(existing, bytes.length)) {
      await file.writeAsBytes(bytes, flush: true);
    }
    return file.path;
  } catch (_) {
    return null;
  }
}
