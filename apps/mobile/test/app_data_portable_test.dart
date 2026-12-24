import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/app_data.dart';

/// 便携数据目录层（2026-12-19）：标记检测/回退/布局。
/// 全部用临时目录注入，不碰真实 exe 路径与系统目录。
void main() {
  late Directory tmp;
  late Directory exeDir;
  late Directory sysDocs;
  late Directory sysSupport;
  late Directory sysTemp;

  String exePath() =>
      '${exeDir.path}${Platform.pathSeparator}screenbridge_mobile.exe';

  void reset({bool isWindows = true}) {
    AppData.resetForTest(
      executablePath: exePath(),
      isWindows: isWindows,
      documentsProvider: () async => sysDocs,
      supportProvider: () async => sysSupport,
      temporaryProvider: () async => sysTemp,
    );
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('sb_app_data_test_');
    exeDir = Directory('${tmp.path}/app')..createSync(recursive: true);
    sysDocs = Directory('${tmp.path}/sys_docs')..createSync();
    sysSupport = Directory('${tmp.path}/sys_support')..createSync();
    sysTemp = Directory('${tmp.path}/sys_temp')..createSync();
  });

  tearDown(() async {
    AppData.resetForTest();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  group('portableRootCandidate 纯逻辑', () {
    test('Windows + 标记存在 -> exe 同目录 portable-data', () {
      final root = AppData.portableRootCandidate(
        executablePath: r'C:\Apps\ScreenBridge\screenbridge_mobile.exe',
        isWindows: true,
        markerExists: (p) => p.endsWith('portable.txt'),
      );
      expect(root, isNotNull);
      expect(root!.path, contains('portable-data'));
      // 绝不能用 data/（Flutter 包里 data/flutter_assets 占了）
      expect(root.path.endsWith('${Platform.pathSeparator}data'), isFalse);
    });

    test('无标记 -> null（走系统目录，老行为不变）', () {
      final root = AppData.portableRootCandidate(
        executablePath: r'C:\Apps\ScreenBridge\screenbridge_mobile.exe',
        isWindows: true,
        markerExists: (_) => false,
      );
      expect(root, isNull);
    });

    test('非 Windows 即使有标记也 -> null（Android 行为不变）', () {
      final root = AppData.portableRootCandidate(
        executablePath: '/data/app/screenbridge_mobile',
        isWindows: false,
        markerExists: (_) => true,
      );
      expect(root, isNull);
    });
  });

  group('无标记：原样转发系统目录', () {
    test('documents/support/temporary 都是系统目录', () async {
      reset();
      await AppData.init();
      expect(AppData.portableRequested, isFalse);
      expect(AppData.isPortable, isFalse);
      expect(AppData.portableFallbackReason, isNull);
      expect((await AppData.documents()).path, sysDocs.path);
      expect((await AppData.support()).path, sysSupport.path);
      expect((await AppData.temporary()).path, sysTemp.path);
      // 不应在 exe 同目录留下任何东西
      expect(Directory('${exeDir.path}/portable-data').existsSync(), isFalse);
    });
  });

  group('有标记且可写：数据落 portable-data', () {
    test('布局 documents=根 support=support/ temporary=tmp/', () async {
      File('${exeDir.path}/portable.txt').writeAsStringSync('portable');
      reset();
      await AppData.init();
      expect(AppData.portableRequested, isTrue);
      expect(AppData.isPortable, isTrue);
      expect(AppData.portableFallbackReason, isNull);

      final docs = await AppData.documents();
      final support = await AppData.support();
      final temp = await AppData.temporary();
      expect(docs.path, '${exeDir.path}${Platform.pathSeparator}portable-data');
      expect(support.path, '${docs.path}${Platform.pathSeparator}support');
      expect(temp.path, '${docs.path}${Platform.pathSeparator}tmp');
      expect(support.existsSync(), isTrue);
      expect(temp.existsSync(), isTrue);
      // 写探针不留痕迹
      expect(File('${docs.path}/.sb_write_probe').existsSync(), isFalse);
    });

    test('重复调用结果稳定（缓存，不重复探针翻车）', () async {
      File('${exeDir.path}/portable.txt').writeAsStringSync('portable');
      reset();
      final a = await AppData.documents();
      final b = await AppData.documents();
      expect(a.path, b.path);
      expect(AppData.isPortable, isTrue);
    });
  });

  group('有标记但不可写：回退系统目录 + 原因留痕', () {
    test('portable-data 被同名文件占位 -> 回退', () async {
      File('${exeDir.path}/portable.txt').writeAsStringSync('portable');
      // 用同名普通文件占位，模拟目录建不出来（只读介质同理走 catch）
      File('${exeDir.path}/portable-data').writeAsStringSync('block');
      reset();
      await AppData.init();
      expect(AppData.portableRequested, isTrue);
      expect(AppData.isPortable, isFalse);
      expect(AppData.portableFallbackReason, isNotNull);
      expect(AppData.portableFallbackReason, contains('portable.txt'));
      expect((await AppData.documents()).path, sysDocs.path);
      expect((await AppData.support()).path, sysSupport.path);
      expect((await AppData.temporary()).path, sysTemp.path);
    });
  });
  group('createTemp/tempFile 便携感知', () {
    test('便携时落在 portable-data/tmp 下', () async {
      File('${exeDir.path}/portable.txt').writeAsStringSync('portable');
      reset();
      final dir = await AppData.createTemp('sb_x_');
      expect(dir.path, contains('portable-data'));
      expect(dir.path, contains('${Platform.pathSeparator}tmp'));
      expect(dir.existsSync(), isTrue);
      final f = await AppData.tempFile('sb_clip_1.ts');
      expect(f.path, contains('portable-data'));
      expect(f.path.endsWith('sb_clip_1.ts'), isTrue);
    });

    test('非便携时落在系统临时目录下（老行为）', () async {
      reset();
      final dir = await AppData.createTemp('sb_x_');
      expect(dir.path.startsWith(sysTemp.path), isTrue);
      final f = await AppData.tempFile('sb_stream_1.png');
      expect(f.path.startsWith(sysTemp.path), isTrue);
    });
  });

  group('cleanupRetiredStores 孤儿配置清理（做减法）', () {
    test('只删撤除功能的孤儿文件，用户数据不动', () async {
      reset();
      await AppData.init();
      for (final name in AppData.retiredStoreFiles) {
        File('${sysDocs.path}/$name').writeAsStringSync('x');
      }
      final keep = File('${sysDocs.path}/.sb_channel_fav')
        ..writeAsStringSync('keep');
      await AppData.cleanupRetiredStores();
      for (final name in AppData.retiredStoreFiles) {
        expect(File('${sysDocs.path}/$name').existsSync(), isFalse,
            reason: name);
      }
      expect(keep.existsSync(), isTrue);
      // 幂等：再跑一次不报错
      await AppData.cleanupRetiredStores();
    });
  });
}
