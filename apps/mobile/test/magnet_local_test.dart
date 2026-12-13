import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/magnet_local.dart';
import 'package:screenbridge_mobile/core/torrent_engine.dart';

void main() {
  group('parseHttpRange', () {
    test('无 Range 全量', () {
      final r = parseHttpRange(null, 1000);
      expect(r.start, 0);
      expect(r.end, 999);
      expect(r.isPartial, isFalse);
    });
    test('闭区间与开放区间', () {
      expect(parseHttpRange('bytes=100-199', 1000),
          (start: 100, end: 199, isPartial: true));
      expect(parseHttpRange('bytes=900-', 1000).end, 999);
    });
    test('后缀区间', () {
      final r = parseHttpRange('bytes=-100', 1000);
      expect(r.start, 900);
      expect(r.end, 999);
    });
    test('越界钳制不崩', () {
      expect(parseHttpRange('bytes=0-99999', 1000).end, 999);
      expect(parseHttpRange('bytes=5000-', 1000).start, 999);
      expect(parseHttpRange('garbage', 1000).isPartial, isFalse);
    });
  });

  group('seedingLimitReached', () {
    test('分享率 1.0 触发', () {
      expect(
          seedingLimitReached(ratio: 1.0, seedingTime: Duration.zero), isTrue);
      expect(
          seedingLimitReached(ratio: 0.99, seedingTime: Duration.zero),
          isFalse);
    });
    test('24 小时触发', () {
      expect(
          seedingLimitReached(
              ratio: 0.1, seedingTime: const Duration(hours: 24)),
          isTrue);
      expect(
          seedingLimitReached(
              ratio: 0.1, seedingTime: const Duration(hours: 23)),
          isFalse);
    });
  });

  group('桥 JSON 解析', () {
    test('任务列表 state 词表对齐', () {
      final tasks = parseTorrentListJson(
          '[{"id":1,"name":"a.mkv","state":"downloading","progress":0.5,'
          '"size":100,"downloaded":50,"dl":10,"ul":2,"eta":5,'
          '"ratio":0.2,"seeds":3,"peers":7,"hasMetadata":true},'
          '{"id":2,"name":"","state":"meta","progress":0,"size":0,'
          '"downloaded":0,"dl":0,"ul":0,"eta":-1,"ratio":0,'
          '"seeds":0,"peers":0,"hasMetadata":false}]');
      expect(tasks.length, 2);
      expect(tasks[0].hash, '1');
      expect(tasks[0].state, 'downloading');
      expect(tasks[0].numSeeds, 3);
      expect(tasks[1].isMetaPending, isTrue);
    });
    test('文件列表', () {
      final r = parseTorrentFilesJson(
          '{"ready":true,"files":[{"index":0,"name":"a/b.mp4","size":10,'
          '"progress":1.0,"priority":1}]}');
      expect(r.ready, isTrue);
      expect(r.files.single.isMedia, isTrue);
      expect(r.files.single.selected, isTrue);
      expect(parseTorrentFilesJson('{"ready":false,"files":[]}').ready,
          isFalse);
    });
    test('坏 JSON 不崩（抛 FormatException 由调用方处理）', () {
      expect(() => parseTorrentListJson('nope'), throwsFormatException);
    });
  });

  test('引擎缺失时 FFI 层如实降级不崩', () {
    final e = FfiTorrentEngine()..tryLoad();
    // 本机测试环境无原生库：available=false 且原因非空；
    // 若将来 CI 带库跑测试，available=true 同样合法。
    if (!e.available) {
      expect(e.unavailableReason, isNotEmpty);
      expect(e.list(), isEmpty);
      expect(e.rangeComplete(1, 0, 0, 1), isFalse);
    }
  });
}
