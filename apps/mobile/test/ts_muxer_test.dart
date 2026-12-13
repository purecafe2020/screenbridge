import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:screenbridge_mobile/core/hls_playlist.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/ts_demuxer.dart';
import 'package:screenbridge_mobile/core/ts_muxer.dart';
import 'package:screenbridge_mobile/core/web_share_resolver.dart';

/// 合成 TS 包（载荷填充指定字节）。
Uint8List tsPacket(int pid, List<int> payload,
    {bool start = false, int continuity = 0}) {
  final packet = Uint8List(188)..fillRange(0, 188, 0xFF);
  packet[0] = 0x47;
  packet[1] = (start ? 0x40 : 0) | ((pid >> 8) & 0x1F);
  packet[2] = pid & 0xFF;
  if (payload.length >= 184) {
    packet[3] = 0x10 | continuity;
    packet.setRange(4, 188, payload);
  } else {
    final stuffing = 183 - payload.length;
    packet[3] = 0x30 | continuity;
    packet[4] = stuffing;
    if (stuffing > 0) packet[5] = 0;
    packet.setRange(5 + stuffing, 188, payload);
  }
  return packet;
}

List<int> psiSection(int tableId, List<int> body) {
  final sectionLength = body.length + 4; // + CRC（测试里填 0，解析不验）
  return [
    tableId,
    0xB0 | ((sectionLength >> 8) & 0x0F),
    sectionLength & 0xFF,
    ...body,
    0, 0, 0, 0,
  ];
}

Uint8List patPacket(int pmtPid) => tsPacket(
      0,
      [
        0,
        ...psiSection(0x00, [
          0, 1, 0xC1, 0, 0,
          0, 1, 0xE0 | ((pmtPid >> 8) & 0x1F), pmtPid & 0xFF,
        ]),
      ],
      start: true,
    );

Uint8List pmtPacket(int pmtPid, List<(int, int)> streams) {
  final body = <int>[
    0, 1, 0xC1, 0, 0,
    0xE0 | ((streams.first.$2 >> 8) & 0x1F), streams.first.$2 & 0xFF,
    0xF0, 0,
  ];
  for (final (type, pid) in streams) {
    body.addAll([type, 0xE0 | ((pid >> 8) & 0x1F), pid & 0xFF, 0xF0, 0]);
  }
  return tsPacket(pmtPid, [0, ...psiSection(0x02, body)], start: true);
}

List<int> encodePts(int prefix, int pts) => [
      (prefix << 4) | (((pts >> 30) & 0x07) << 1) | 1,
      (pts >> 22) & 0xFF,
      (((pts >> 15) & 0x7F) << 1) | 1,
      (pts >> 7) & 0xFF,
      ((pts & 0x7F) << 1) | 1,
    ];

/// 一个 PES 帧的 TS 包（单包足够时）。
Uint8List pesPacket(int pid, int streamId, int pts90k, List<int> payload) {
  final pes = <int>[
    0, 0, 1, streamId,
    ((payload.length + 8) >> 8) & 0xFF, (payload.length + 8) & 0xFF,
    0x80, 0x80, 5,
    ...encodePts(0x2, pts90k),
    ...payload,
  ];
  return tsPacket(pid, pes, start: true);
}

/// 纯画面 TS（X 视频变体形态）：PAT/PMT 只声明 H.264。
Uint8List videoOnlyTs() {
  final b = BytesBuilder()
    ..add(patPacket(0x1000))
    ..add(pmtPacket(0x1000, [(0x1B, 0x201)]))
    ..add(pesPacket(0x201, 0xE0, 90000, [0, 0, 0, 1, 0x67, 1, 2, 3]))
    ..add(pesPacket(0x201, 0xE0, 180000, [0, 0, 0, 1, 0x41, 4, 5, 6]));
  return b.toBytes();
}

/// 纯声音 TS（X 音频 rendition 形态）：PAT/PMT 只声明 AAC。
Uint8List audioOnlyTs() {
  final b = BytesBuilder()
    ..add(patPacket(0x1000))
    ..add(pmtPacket(0x1000, [(0x0F, 0x202)]))
    ..add(pesPacket(0x202, 0xC0, 90000, adtsFrame()))
    ..add(pesPacket(0x202, 0xC0, 135000, adtsFrame()));
  return b.toBytes();
}

/// 一帧最小 ADTS AAC（44100Hz 立体声，载荷填充）。
List<int> adtsFrame() {
  const payloadLength = 20;
  const frameLength = 7 + payloadLength;
  return [
    0xFF, 0xF1, // sync + no CRC
    0x50, // AAC LC, 44100 (index 4)
    0x80 | ((frameLength >> 11) & 0x03),
    (frameLength >> 3) & 0xFF,
    ((frameLength & 0x07) << 5) | 0x1F,
    0xFC,
    ...List.filled(payloadLength, 0x55),
  ];
}

void main() {
  group('tsHasAudioStream', () {
    test('纯画面 TS 无音频，纯声音 TS 有音频', () {
      expect(tsHasAudioStream(videoOnlyTs()), isFalse);
      expect(tsHasVideoStream(videoOnlyTs()), isTrue);
      expect(tsHasAudioStream(audioOnlyTs()), isTrue);
      expect(tsHasVideoStream(audioOnlyTs()), isFalse);
    });
  });

  group('muxTsAudioVideo', () {
    test('画面 TS + 声音 TS 合流后音画都在，解复用可拆出两路', () {
      final merged = muxTsAudioVideo(videoOnlyTs(), audioOnlyTs());
      expect(merged.length % 188, 0);
      expect(tsHasVideoStream(merged), isTrue);
      expect(tsHasAudioStream(merged), isTrue);

      final demuxer = TsDemuxer();
      final frames = [...demuxer.feed(merged), ...demuxer.flush()];
      expect(frames.where((f) => f.kind == TsStreamKind.video).length, 2);
      expect(frames.where((f) => f.kind == TsStreamKind.audio).length, 2);
      expect(demuxer.hasAudio, isTrue);
    });

    test('画面 TS + 裸 ADTS 合流后含音频', () {
      final adts = [...adtsFrame(), ...adtsFrame()];
      final merged = muxTsAudioVideo(videoOnlyTs(), adts);
      expect(tsHasAudioStream(merged), isTrue);
      final demuxer = TsDemuxer();
      final frames = [...demuxer.feed(merged), ...demuxer.flush()];
      expect(frames.where((f) => f.kind == TsStreamKind.audio), isNotEmpty);
    });

    test('任一侧为空原样返回另一侧', () {
      expect(muxTsAudioVideo(videoOnlyTs(), const []), videoOnlyTs());
      expect(muxTsAudioVideo(const [], audioOnlyTs()), audioOnlyTs());
    });
  });

  group('selectHlsSource', () {
    test('X 形态 master：选最高码率变体 + 独立音频 rendition', () {
      const master = '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Audio",DEFAULT=YES,URI="audio/index.m3u8"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,AUDIO="aud"\n'
          'vid/low.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1280x720,AUDIO="aud"\n'
          'vid/hi.m3u8\n';
      final sel = selectHlsSource(master, 'https://video.twimg.com/x/master.m3u8');
      expect(sel, isNotNull);
      expect(sel!.videoUrl, 'https://video.twimg.com/x/vid/hi.m3u8');
      expect(sel.audioUrl, 'https://video.twimg.com/x/audio/index.m3u8');
      expect(sel.hasSeparateAudio, isTrue);
    });

    test('无独立音轨的 master 与媒体播单', () {
      const master = '#EXTM3U\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=800000,CODECS="avc1.64001f,mp4a.40.2"\n'
          'low.m3u8\n';
      final sel = selectHlsSource(master, 'http://cdn.example.com/master.m3u8');
      expect(sel!.hasSeparateAudio, isFalse);
      expect(selectHlsSource('#EXTM3U\n#EXTINF:6,\na.ts\n', 'http://x/y.m3u8'),
          isNull);
    });
  });

  group('separateAudioPlaybackSelection 播放外挂音轨决策', () {
    test('X 形态 master 返回画面变体+声音播单', () {
      const master = '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Audio",DEFAULT=YES,URI="audio/index.m3u8"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=5000000,AUDIO="aud"\n'
          'vid/hi.m3u8\n';
      final sel = separateAudioPlaybackSelection(
          master, 'https://video.twimg.com/x/master.m3u8');
      expect(sel!.videoUrl, 'https://video.twimg.com/x/vid/hi.m3u8');
      expect(sel.audioUrl, 'https://video.twimg.com/x/audio/index.m3u8');
    });
    test('音画合一 master 与媒体播单返回 null 照原地址播', () {
      const master = '#EXTM3U\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=800000,CODECS="avc1.64001f,mp4a.40.2"\n'
          'low.m3u8\n';
      expect(
          separateAudioPlaybackSelection(
              master, 'http://cdn.example.com/master.m3u8'),
          isNull);
      expect(
          separateAudioPlaybackSelection(
              '#EXTM3U\n#EXTINF:6,\na.ts\n', 'http://x/y.m3u8'),
          isNull);
    });
  });

  group('isHlsPlaylistUrl 播单地址判定', () {
    test('普通 .m3u8（含查询串）认，媒体文件不认', () {
      expect(isHlsPlaylistUrl('https://cdn.example.com/a/master.m3u8'),
          isTrue);
      expect(
          isHlsPlaylistUrl('https://cdn.example.com/a/master.m3u8?tok=1'),
          isTrue);
      expect(isHlsPlaylistUrl('https://cdn.example.com/a/video.mp4'),
          isFalse);
      expect(isHlsPlaylistUrl(''), isFalse);
    });
    test('YouTube HLS 清单地址（无 .m3u8 扩展名）也认', () {
      // 与播放器侧 needsForcedHlsDemuxer 同口径：探测不认它，
      // 独立音频 rendition 就永远探不到（2026-12-13 定位）。
      expect(
          isHlsPlaylistUrl(
              'https://manifest.googlevideo.com/api/manifest/hls/playlist/x'),
          isTrue);
      expect(
          isHlsPlaylistUrl('https://rr1---sn-x.manifest.googlevideo.com/y'),
          isTrue);
      expect(
          isHlsPlaylistUrl('https://example.com/api/manifest/hls/x'),
          isTrue);
      expect(isHlsPlaylistUrl('https://example.com/manifest/video.mp4'),
          isFalse);
    });
  });

  group('orderWebShareCandidates', () {
    test('单文件 MP4 优先于 HLS，同类保持原序', () {
      final ordered = orderWebShareCandidates([
        'https://video.twimg.com/a/pl.m3u8',
        'https://video.twimg.com/a/720.mp4',
        'https://video.twimg.com/a/360.mp4',
      ]);
      expect(ordered.first, 'https://video.twimg.com/a/720.mp4');
      expect(ordered.last, 'https://video.twimg.com/a/pl.m3u8');
    });
  });

  group('HlsRecorder 独立音轨', () {
    test('X 形态 HLS 录制结果音画合一（不再无声）', () async {
      const master = '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Audio",DEFAULT=YES,URI="audio.m3u8"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=5000000,AUDIO="aud"\n'
          'video.m3u8\n';
      const videoPlaylist = '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:6\n'
          '#EXTINF:6.0,\n'
          'v0.ts\n'
          '#EXT-X-ENDLIST\n';
      const audioPlaylist = '#EXTM3U\n'
          '#EXT-X-TARGETDURATION:6\n'
          '#EXTINF:6.0,\n'
          'a0.ts\n'
          '#EXT-X-ENDLIST\n';
      final client = MockClient((req) async {
        switch (req.url.path) {
          case '/master.m3u8':
            return http.Response(master, 200);
          case '/video.m3u8':
            return http.Response(videoPlaylist, 200);
          case '/audio.m3u8':
            return http.Response(audioPlaylist, 200);
          case '/v0.ts':
            return http.Response.bytes(videoOnlyTs(), 200);
          case '/a0.ts':
            return http.Response.bytes(audioOnlyTs(), 200);
          default:
            return http.Response('not found', 404);
        }
      });
      final recorder = HlsRecorder(client: client);
      final file = await recorder.start('https://video.twimg.com/master.m3u8');
      final bytes = await file.readAsBytes();
      expect(bytes.length % 188, 0);
      expect(tsHasVideoStream(bytes), isTrue);
      expect(tsHasAudioStream(bytes), isTrue,
          reason: '录制文件必须含音频轨，不能再是无声文件');
      final demuxer = TsDemuxer();
      final frames = [...demuxer.feed(bytes), ...demuxer.flush()];
      expect(frames.where((f) => f.kind == TsStreamKind.audio), isNotEmpty);
    });
  });
}
