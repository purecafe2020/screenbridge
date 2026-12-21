import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/ffmpeg_loop.dart';
import 'package:screenbridge_mobile/core/packaging.dart';

Uint8List flvBytes(List<(int, int, List<int>)> tags) {
  final b = BytesBuilder()
    ..add([0x46, 0x4C, 0x56, 1, 5, 0, 0, 0, 9, 0, 0, 0, 0]);
  for (final (type, ts, payload) in tags) {
    b.add([
      type,
      (payload.length >> 16) & 0xFF,
      (payload.length >> 8) & 0xFF,
      payload.length & 0xFF,
      (ts >> 16) & 0xFF,
      (ts >> 8) & 0xFF,
      ts & 0xFF,
      (ts >> 24) & 0xFF,
      0, 0, 0,
      ...payload,
    ]);
    final prev = 11 + payload.length;
    b.add([
      (prev >> 24) & 0xFF, (prev >> 16) & 0xFF, (prev >> 8) & 0xFF, prev & 0xFF
    ]);
  }
  return b.takeBytes();
}

void main() {
  group('文件夹整批', () {
    test('只留视频、自然序 ep2 在 ep10 前', () {
      final paths = loopFolderVideoPaths([
        '/v/ep10.mp4', '/v/notes.txt', '/v/ep2.MP4',
        '/v/ep1.mkv', '/v/cover.jpg', '/v/ep3.webm',
      ]);
      expect(paths, ['/v/ep1.mkv', '/v/ep2.MP4', '/v/ep3.webm', '/v/ep10.mp4']);
    });
    test('无扩展名/隐藏文件不进', () {
      expect(loopFolderVideoPaths(['/v/noext', '/v/.mp4x']), isEmpty);
    });
  });

  group('ffmpeg 参数（脚本原理）', () {
    test('默认 copy 视频 + aac + -re + FLV 管道，无推流码', () {
      final args = buildFfmpegLoopArgs(input: 'a b.mp4');
      expect(args, containsAllInOrder(['-re', '-i', 'a b.mp4']));
      expect(args, containsAllInOrder(['-c:v', 'copy']));
      expect(args, containsAllInOrder(['-c:a', 'aac', '-b:a', '192k']));
      expect(args.sublist(args.length - 3), ['-f', 'flv', 'pipe:1']);
      expect(args.join(' '), isNot(contains('rtmp')));
    });
    test('水印叠右上角 + libx264 转码', () {
      final args =
          buildFfmpegLoopArgs(input: 'a.mp4', watermarkPath: 'logo.png');
      expect(args, containsAllInOrder(['-loop', '1', '-i', 'logo.png']));
      expect(args.join(' '), contains('overlay=W-w-5:5:shortest=1'));
      expect(args, containsAllInOrder(['-c:v', 'libx264']));
    });
    test('转码模式 libx264 无水印输入', () {
      final args = buildFfmpegLoopArgs(input: 'a.mkv', transcode: true);
      expect(args, containsAllInOrder(['-c:v', 'libx264']));
      expect(args.join(' '), isNot(contains('overlay')));
    });
  });

  group('FLV 管道解析', () {
    test('整包解析音视频 tag 与时间戳', () {
      final parser = FlvStreamParser();
      final tags = parser.feed(flvBytes([
        (9, 0, [0x17, 0, 0, 0, 0, 1]),
        (8, 23, [0xAF, 0, 0x11]),
        (9, 40, [0x27, 1, 0, 0, 0, 2]),
      ]));
      expect(tags.map((t) => t.type), [9, 8, 9]);
      expect(tags.map((t) => t.tsMs), [0, 23, 40]);
      expect(tags.first.payload, [0x17, 0, 0, 0, 0, 1]);
    });
    test('任意分块切分拼回（逐字节喂）', () {
      final bytes = flvBytes([
        (9, 1000, List.filled(50, 7)),
        (8, 1023, [0xAF, 1, 9, 9]),
      ]);
      final parser = FlvStreamParser();
      final tags = <FlvTag>[];
      for (final byte in bytes) {
        tags.addAll(parser.feed([byte]));
      }
      expect(tags.length, 2);
      expect(tags[0].tsMs, 1000);
      expect(tags[0].payload.length, 50);
      expect(tags[1].type, 8);
    });
    test('扩展时间戳字节', () {
      final parser = FlvStreamParser();
      final tags = parser.feed(flvBytes([(9, 0x01020304, [0x17, 0])]));
      expect(tags.single.tsMs, 0x01020304);
    });
  });

  test('水印开关持久化往返，默认关', () {
    expect(PackagingSettings().watermarkEnabled, isFalse);
    final back = PackagingSettings.fromJson(
        PackagingSettings(watermarkEnabled: true).toJson());
    expect(back.watermarkEnabled, isTrue);
  });
}
