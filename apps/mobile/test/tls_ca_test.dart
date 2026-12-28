import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/tls_ca.dart';

void main() {
  group('needsCaBundleWrite', () {
    test('不存在或长度不一致 → 写；一致 → 不写', () {
      expect(needsCaBundleWrite(null, 100), isTrue);
      expect(needsCaBundleWrite(90, 100), isTrue);
      expect(needsCaBundleWrite(100, 100), isFalse);
    });
  });

  group('ensureCaBundlePath', () {
    late Directory tmp;
    setUp(() async =>
        tmp = await Directory.systemTemp.createTemp('tls_ca_test'));
    tearDown(() async => tmp.delete(recursive: true));

    test('首次解包写入，二次不重写，升级换包重写', () async {
      final path = await ensureCaBundlePath(
        loadAsset: (_) async => [1, 2, 3],
        supportDir: () async => tmp,
      );
      expect(path, '${tmp.path}${Platform.pathSeparator}$caBundleFileName');
      expect(await File(path!).readAsBytes(), [1, 2, 3]);

      // 同长度资产：文件内容不被覆盖
      await ensureCaBundlePath(
        loadAsset: (_) async => [9, 9, 9],
        supportDir: () async => tmp,
      );
      expect(await File(path).readAsBytes(), [1, 2, 3]);

      // 长度变化（新版 CA 包）：重写
      await ensureCaBundlePath(
        loadAsset: (_) async => [7, 7],
        supportDir: () async => tmp,
      );
      expect(await File(path).readAsBytes(), [7, 7]);
    });

    test('资产为空或加载失败 → null，不抛', () async {
      expect(
          await ensureCaBundlePath(
              loadAsset: (_) async => [], supportDir: () async => tmp),
          isNull);
      expect(
          await ensureCaBundlePath(
              loadAsset: (_) async => throw StateError('no asset'),
              supportDir: () async => tmp),
          isNull);
    });
  });
}
