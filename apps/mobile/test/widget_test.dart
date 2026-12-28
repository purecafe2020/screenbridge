import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/adb_bridge.dart';
import 'package:screenbridge_mobile/core/stream_resolver.dart';
import 'package:screenbridge_mobile/core/license.dart';
import 'package:screenbridge_mobile/core/watermark.dart';

void main() {
  group('M3U 解析', () {
    test('解析 EXTINF 频道列表并补全相对地址', () {
      const body = '''#EXTM3U
#EXTINF:-1 tvg-name="CCTV1" group-title="央视频道",CCTV-1 综合
http://example.com/1.m3u8
#EXTINF:-1,CCTV-2
/relative/2.m3u8
''';
      final channels = parseM3u(body, 'http://example.com/list.m3u8');
      expect(channels.length, 2);
      expect(channels[0].name, 'CCTV-1 综合');
      expect(channels[0].group, '央视频道');
      expect(channels[0].url, 'http://example.com/1.m3u8');
      expect(channels[1].url, 'http://example.com/relative/2.m3u8');
    });

    test('master playlist 选带宽最高的变体', () {
      const body = '''#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=1000,RESOLUTION=640x360
low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=5000,RESOLUTION=1920x1080
high.m3u8
''';
      expect(
        pickBestVariant(body, 'https://cdn.example.com/master.m3u8'),
        'https://cdn.example.com/high.m3u8',
      );
    });

    test('master playlist 在频道列表中占位一条', () {
      const body = '''#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=1000
low.m3u8
''';
      final channels = parseM3u(body, 'https://x/m.m3u8');
      expect(channels.length, 1);
      expect(channels[0].name, '主视频');
      expect(channels[0].url, '');
    });
  });

  group('来源解析器可插拔', () {
    test('注册表按索引返回三种解析器', () {
      expect(StreamResolvers.byIndex(0), isA<M3uStreamResolver>());
      expect(StreamResolvers.byIndex(1), isA<PlatformStreamResolver>());
      expect(StreamResolvers.byIndex(2), isA<CloudDiskStreamResolver>());
    });

    test('越界索引回退到 M3U', () {
      expect(StreamResolvers.byIndex(99), isA<M3uStreamResolver>());
      expect(StreamResolvers.byIndex(-1), isA<M3uStreamResolver>());
    });

    test('M3U 解析器能识别 m3u8 地址', () {
      expect(StreamResolvers.m3u.canHandle('http://x/live.m3u8'), isTrue);
      expect(StreamResolvers.m3u.canHandle('#EXTM3U\n#EXTINF:-1,x'), isTrue);
    });

    test('直链判定：m3u8/mp4/ts 是直链，带参数也能识别', () {
      expect(isDirectMediaUrl('https://cdn.x/a.m3u8'), isTrue);
      expect(isDirectMediaUrl('https://cdn.x/v.mp4?token=abc'), isTrue);
      expect(isDirectMediaUrl('https://cdn.x/live.ts'), isTrue);
      expect(isDirectMediaUrl('https://site.x/video/123'), isFalse);
      expect(isDirectMediaUrl('https://pan.x/s/abc'), isFalse);
    });

    test('平台/网盘：直链能解析成一条可播频道', () async {
      final p = await StreamResolvers.platform.resolve('https://cdn.x/a.m3u8');
      expect(p.channels.length, 1);
      expect(p.channels[0].url, 'https://cdn.x/a.m3u8');
      final c = await StreamResolvers.cloudDisk.resolve('https://pan.x/f/v.mp4');
      expect(c.channels.length, 1);
      expect(c.channels[0].url, 'https://pan.x/f/v.mp4');
    });

    test('平台/网盘：分享页链接如实引导，不假装成功', () async {
      expect(
        () => StreamResolvers.platform.resolve('https://site.x/video/123'),
        throwsA(isA<StreamSourceException>().having(
          (e) => e.message,
          'message',
          contains('直链'),
        )),
      );
      expect(
        () => StreamResolvers.cloudDisk.resolve('https://pan.x/s/abc'),
        throwsA(isA<StreamSourceException>()),
      );
    });

    test('自动识别：m3u8 交给 M3U，未知来源返回 null', () {
      expect(StreamResolvers.detect('http://x/a.m3u8'), isA<M3uStreamResolver>());
      expect(StreamResolvers.detect('https://unknown.example/v'), isNull);
    });
  });

  group('AdbDevice 解析', () {
    test('配对端点', () {
      final d = AdbDevice.fromMap({
        'name': 'adb-ABC123-XYZ',
        'host': '192.168.1.23',
        'port': 37755,
        'kind': 'pair',
        'service': '_adb-tls-pairing._tcp',
      });
      expect(d.isPairing, isTrue);
      expect(d.endpoint, '192.168.1.23:37755');
      expect(d.displayName, contains('配对'));
    });

    test('可连接端点不加后缀', () {
      final d = AdbDevice.fromMap({
        'name': '客厅电视',
        'host': '192.168.1.23',
        'port': 43211,
        'kind': 'connect',
        'service': '_adb-tls-connect._tcp',
      });
      expect(d.isPairing, isFalse);
      expect(d.displayName, '客厅电视');
    });

    test('缺少 name 时回退到 host:port', () {
      final d = AdbDevice.fromMap({'host': '10.0.0.5', 'port': 5555, 'kind': 'connect'});
      expect(d.displayName, '10.0.0.5:5555');
    });

    test('字段缺失时不抛异常', () {
      final d = AdbDevice.fromMap({});
      expect(d.port, 0);
      expect(d.kind, 'connect');
    });
  });

  group('AdbDiscovery 解析', () {
    test('区分配对与连接端点', () {
      final r = AdbDiscovery.fromMap({
        'status': 'RUNNING',
        'loading': false,
        'devices': [
          {'name': 'a', 'host': '1.1.1.1', 'port': 1, 'kind': 'pair', 'service': 's'},
          {'name': 'b', 'host': '1.1.1.2', 'port': 2, 'kind': 'connect', 'service': 's'},
        ],
      });
      expect(r.status, 'RUNNING');
      expect(r.devices.length, 2);
      expect(r.devices.where((d) => d.isPairing).length, 1);
    });

    test('空结果安全', () {
      final r = AdbDiscovery.fromMap({'status': 'STOPPED', 'loading': false, 'devices': []});
      expect(r.devices, isEmpty);
    });
  });

  group('注册码生成↔验证闭环', () {
    // 以下 v2 码由 tools/gen_license.py 用测试密钥产出；正式公钥替换进
    // license.dart 后，本组用例通过 publicKeyOverride 继续用测试公钥验签，
    // 验证 Python 发卡与 Dart Ed25519 验签跨实现一致。
    setUp(() {
      License.publicKeyOverride =
          'VItbwt76VfvWvlAmvdvz0r72otZreb3A/sB/Q6GZvZk=';
    });
    tearDown(() {
      License.publicKeyOverride = null;
    });
    test('Python 生成的有效 v2 码能被 App 接受', () async {
      const code = 'SBPRO2-eyJleHAiOjE4MjgyNjY3NTYsImp0aSI6ImNkOGVkNjZhNDBlOCIsIm5vdGUiOiJjcm9zcy10ZXN0In0.h9BSWB2RncmQ6UtKCWU-atQAgGqAaHScUn74a3UTC3FuzCp15qNiXkSjyrQQg7qsaG_jfzhuEhyCGpd-yD2_DQ';
      expect(await License.verify(code), isTrue);
    });

    test('过期的 v2 码被拒绝', () async {
      const code = 'SBPRO2-eyJleHAiOjE3MzU2ODk2MDAsImp0aSI6ImV4cGlyZWQwMDAwMSJ9.Oueg-qcO9FlxutxsBPx_bWn1wo57F64JTBe5QM9mqgP-pOEgmqL6mTagad47u-mchomnnyw50pj94z9LU9vKAA';
      expect(await License.verify(code), isFalse);
    });

    test('签名被篡改的 v2 码被拒绝', () async {
      // 与有效码只差签名首字符（h -> a），验签必须失败
      const code = 'SBPRO2-eyJleHAiOjE4MjgyNjY3NTYsImp0aSI6ImNkOGVkNjZhNDBlOCIsIm5vdGUiOiJjcm9zcy10ZXN0In0.a9BSWB2RncmQ6UtKCWU-atQAgGqAaHScUn74a3UTC3FuzCp15qNiXkSjyrQQg7qsaG_jfzhuEhyCGpd-yD2_DQ';
      expect(await License.verify(code), isFalse);
    });

    test('v1 旧码本地一律不验签（裁决权在服务端）', () async {
      const v1 = 'SBPRO-eyJleHAiOjE4MjgwNjUzMzMsIm5vdGUiOiJ0ZXN0QGV4YW1wbGUuY29tIn0.dmvuay';
      expect(License.isLegacy(v1), isTrue);
      expect(await License.verify(v1), isFalse);
    });

    test('乱写的码被拒绝', () async {
      expect(await License.verify('not-a-license'), isFalse);
      expect(await License.verify(''), isFalse);
    });

    test('功能闸门：完全免费化后全部解锁（无需授权）', () {
      License.current = License.free; // 无授权码
      expect(License.allFree, isTrue);
      expect(License.isPro, isTrue);
      expect(License.canAdvancedSource, isTrue);
      expect(License.canRemoveWatermark, isTrue);
      expect(License.canScheduleRecord, isTrue);
      expect(License.canBackgroundPlay, isTrue);
      expect(License.canRelayStream, isTrue);
      expect(License.canMagnet, isTrue);
      expect(License.canMergedDownload, isTrue);
      // 来源分类保留（恢复收费时仍按此分层）
      expect(License.sourceNeedsPro(0), isFalse); // M3U
      expect(License.sourceNeedsPro(1), isTrue);  // 平台
      expect(License.sourceNeedsPro(2), isTrue);  // 网盘
    });

    test('水印闸门：完全免费化后无授权也可保存偏好', () async {
      License.current = License.free; // 无授权码，allFree 解锁
      expect(canEditWatermark, isTrue);
      final ok = await Watermark.save(text: '  TestMark  ', enabled: true);
      expect(ok, isTrue);
      expect(Watermark.text, 'TestMark'); // 自动去空格
      await Watermark.reset();
      License.current = License.free; // 复位
    });
  });
}
