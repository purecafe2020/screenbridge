import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/app_data.dart';
import 'package:screenbridge_mobile/core/license.dart';

void main() {
  late Directory tmp, exeDir, sysDocs;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('sb_lic_');
    exeDir = Directory('${tmp.path}/app')..createSync(recursive: true);
    sysDocs = Directory('${tmp.path}/sys_docs')..createSync();
    License.current = License.free;
  });
  tearDown(() async {
    AppData.resetForTest();
    License.current = License.free;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });
  void reset() => AppData.resetForTest(
        executablePath: '${exeDir.path}/screenbridge_mobile.exe',
        isWindows: true,
        documentsProvider: () async => sysDocs,
        supportProvider: () async => sysDocs,
        temporaryProvider: () async => sysDocs,
      );

  test('升级便携包：系统目录授权找回并拷入 portable-data', () async {
    File('${sysDocs.path}/.sb_license').writeAsStringSync('GUMROAD_OK|KEY');
    File('${sysDocs.path}/.sb_device').writeAsStringSync('dev-1');
    File('${exeDir.path}/portable.txt').writeAsStringSync('x');
    reset();
    await License.load();
    expect(License.isPro, isTrue);
    expect(File('${exeDir.path}/portable-data/.sb_license').existsSync(), isTrue);
    expect(File('${exeDir.path}/portable-data/.sb_device').readAsStringSync(), 'dev-1');
  });

  test('换回普通包：portable-data 授权找回系统目录', () async {
    final pd = Directory('${exeDir.path}/portable-data')..createSync();
    File('${pd.path}/.sb_license').writeAsStringSync('GUMROAD_OK|KEY');
    reset();
    await License.load();
    expect(License.isPro, isTrue);
    expect(File('${sysDocs.path}/.sb_license').existsSync(), isTrue);
  });

  test('无授权文件：current 保持 free，但完全免费化门控恒真', () async {
    reset();
    await License.load();
    expect(License.current, License.free);
    expect(License.isPro, isTrue); // allFree：无需授权全部解锁
  });
}
