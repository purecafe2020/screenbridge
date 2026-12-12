import 'dart:typed_data';

/// MPEG-TS 音视频合流（纯 Dart）：把「纯画面 TS」与「纯声音 TS /
/// 裸 AAC ADTS」拼成一条音画合一的 TS。
///
/// 背景：X 等平台的 HLS master 把声音放在独立的
/// #EXT-X-MEDIA TYPE=AUDIO rendition 里，视频变体分段只有画面。
/// 旧录制管线只拼视频变体分段，录出来必然无声（Karan 真机报告）。
/// 这里在 TS 包级合并：重映射 PID、重写 PAT/PMT、按 PTS 交织、
/// 维护连续计数，不重编码，音画原始字节不变。

const int tsVideoPid = 0x100;
const int tsAudioPid = 0x101;
const int _pmtPid = 0x1000;

/// 跨批次合流状态（直播录制分批写入时保持连续计数）。
class TsMuxState {
  final Map<int, int> _continuity = {};

  int _nextContinuity(int pid) {
    final v = _continuity[pid] ?? 0;
    _continuity[pid] = (v + 1) & 0x0F;
    return v;
  }
}

class _PesUnit {
  _PesUnit(this.isVideo, this.pts90k, this.packets);
  final bool isVideo;
  final int pts90k; // -1 = 未知（排在同类最后）
  final List<Uint8List> packets;
}

/// 探测 TS 字节里是否含音频流（扫 PAT/PMT 的 stream_type）。
/// 用于区分「变体分段本身音画合一」与「纯画面 + 独立音轨」。
bool tsHasAudioStream(List<int> data) {
  final types = _tsStreamTypes(data);
  return types.contains(0x0F) || types.contains(0x11) || types.contains(0x03) || types.contains(0x04);
}

bool tsHasVideoStream(List<int> data) {
  final types = _tsStreamTypes(data);
  return types.contains(0x1B) || types.contains(0x24) || types.contains(0x10);
}

Set<int> _tsStreamTypes(List<int> data) {
  final types = <int>{};
  int? pmtPid;
  for (var off = 0; off + 188 <= data.length; off += 188) {
    if (data[off] != 0x47) continue;
    final pid = ((data[off + 1] & 0x1F) << 8) | data[off + 2];
    final adaptation = (data[off + 3] >> 4) & 0x03;
    if (adaptation == 0 || adaptation == 2) continue;
    var pos = off + 4;
    if (adaptation == 3) pos += 1 + data[pos];
    if (pos >= off + 188) continue;
    if (pid == 0) {
      // PAT
      final pointer = data[pos];
      final start = pos + 1 + pointer;
      if (start + 12 > off + 188) continue;
      final sectionLength =
          ((data[start + 1] & 0x0F) << 8) | data[start + 2];
      final end = start + 3 + sectionLength - 4;
      var p = start + 8;
      while (p + 4 <= end && p + 4 <= off + 188) {
        final program = (data[p] << 8) | data[p + 1];
        if (program != 0) {
          pmtPid = ((data[p + 2] & 0x1F) << 8) | data[p + 3];
        }
        p += 4;
      }
    } else if (pid == pmtPid) {
      final pointer = data[pos];
      final start = pos + 1 + pointer;
      if (start + 12 > off + 188) continue;
      final sectionLength =
          ((data[start + 1] & 0x0F) << 8) | data[start + 2];
      final end = start + 3 + sectionLength - 4;
      final programInfoLength =
          ((data[start + 10] & 0x0F) << 8) | data[start + 11];
      var p = start + 12 + programInfoLength;
      while (p + 5 <= end && p + 5 <= off + 188) {
        types.add(data[p]);
        final esInfoLength =
            ((data[p + 3] & 0x0F) << 8) | data[p + 4];
        p += 5 + esInfoLength;
      }
    }
  }
  return types;
}

/// 合并画面 TS 与声音（TS 或裸 ADTS）。任一侧为空时原样返回另一侧。
/// [state] 跨批次复用以保持连续计数；单次合并可省略。
Uint8List muxTsAudioVideo(
  List<int> videoTs,
  List<int> audioData, {
  TsMuxState? state,
}) {
  if (audioData.isEmpty) return Uint8List.fromList(videoTs);
  if (videoTs.isEmpty) return Uint8List.fromList(audioData);
  final st = state ?? TsMuxState();

  final videoUnits = _pesUnits(videoTs, isVideo: true);
  final basePts = videoUnits
      .map((u) => u.pts90k)
      .where((p) => p >= 0)
      .fold<int?>(null, (a, b) => a == null || b < a ? b : a);
  final audioUnits = _isTs(audioData)
      ? _pesUnits(audioData, isVideo: false)
      : _adtsUnits(audioData, basePts ?? 0);
  if (videoUnits.isEmpty) return Uint8List.fromList(videoTs);
  if (audioUnits.isEmpty) return Uint8List.fromList(videoTs);

  final units = [...videoUnits, ...audioUnits]
    ..sort((a, b) {
      final pa = a.pts90k < 0 ? 1 << 62 : a.pts90k;
      final pb = b.pts90k < 0 ? 1 << 62 : b.pts90k;
      if (pa != pb) return pa.compareTo(pb);
      return a.isVideo == b.isVideo ? 0 : (a.isVideo ? -1 : 1);
    });

  final out = BytesBuilder();
  var sincePatPmt = 1 << 30; // 强制开头先写 PAT/PMT
  for (final unit in units) {
    for (final packet in unit.packets) {
      if (sincePatPmt >= 40) {
        out.add(_patPacket(st));
        out.add(_pmtPacket(st));
        sincePatPmt = 0;
      }
      out.add(_remapPacket(packet, unit.isVideo ? tsVideoPid : tsAudioPid, st));
      sincePatPmt++;
    }
  }
  return out.toBytes();
}

bool _isTs(List<int> d) => d.length >= 188 && d[0] == 0x47;

/// 把 TS 字节拆成 PES 单元（同 PID 连续包，payload_unit_start 分界），
/// 只保留目标流（视频取第一个视频 PID，音频取第一个音频 PID；
/// 无法从 PMT 判定时取出现最多的非 PAT/PMT PID）。
List<_PesUnit> _pesUnits(List<int> data, {required bool isVideo}) {
  // 先扫 PMT 找目标 PID
  int? pmtPid;
  int? targetPid;
  final pidCounts = <int, int>{};
  for (var off = 0; off + 188 <= data.length; off += 188) {
    if (data[off] != 0x47) continue;
    final pid = ((data[off + 1] & 0x1F) << 8) | data[off + 2];
    pidCounts[pid] = (pidCounts[pid] ?? 0) + 1;
    final adaptation = (data[off + 3] >> 4) & 0x03;
    if (adaptation == 0 || adaptation == 2) continue;
    var pos = off + 4;
    if (adaptation == 3) pos += 1 + data[pos];
    if (pos >= off + 188) continue;
    if (pid == 0) {
      final start = pos + 1 + data[pos];
      if (start + 12 > off + 188) continue;
      final sectionLength =
          ((data[start + 1] & 0x0F) << 8) | data[start + 2];
      final end = start + 3 + sectionLength - 4;
      var p = start + 8;
      while (p + 4 <= end && p + 4 <= off + 188) {
        final program = (data[p] << 8) | data[p + 1];
        if (program != 0) {
          pmtPid = ((data[p + 2] & 0x1F) << 8) | data[p + 3];
        }
        p += 4;
      }
    } else if (pid == pmtPid) {
      final start = pos + 1 + data[pos];
      if (start + 12 > off + 188) continue;
      final sectionLength =
          ((data[start + 1] & 0x0F) << 8) | data[start + 2];
      final end = start + 3 + sectionLength - 4;
      final programInfoLength =
          ((data[start + 10] & 0x0F) << 8) | data[start + 11];
      var p = start + 12 + programInfoLength;
      while (p + 5 <= end && p + 5 <= off + 188) {
        final streamType = data[p];
        final esPid = ((data[p + 1] & 0x1F) << 8) | data[p + 2];
        final isV = streamType == 0x1B || streamType == 0x24 || streamType == 0x10;
        final isA = streamType == 0x0F || streamType == 0x11 || streamType == 0x03 || streamType == 0x04;
        if (targetPid == null && ((isVideo && isV) || (!isVideo && isA))) {
          targetPid = esPid;
        }
        final esInfoLength =
            ((data[p + 3] & 0x0F) << 8) | data[p + 4];
        p += 5 + esInfoLength;
      }
    }
  }
  if (targetPid == null) {
    // 无 PMT 可判：取包数最多的非 PAT/PMT/空包 PID
    var best = -1;
    pidCounts.forEach((pid, count) {
      if (pid == 0 || pid == pmtPid || pid == 0x1FFF) return;
      if (count > best) {
        best = count;
        targetPid = pid;
      }
    });
  }
  if (targetPid == null) return const [];

  final units = <_PesUnit>[];
  List<Uint8List>? current;
  var currentPts = -1;
  void flush() {
    if (current != null && current!.isNotEmpty) {
      units.add(_PesUnit(isVideo, currentPts, current!));
    }
    current = null;
    currentPts = -1;
  }

  for (var off = 0; off + 188 <= data.length; off += 188) {
    if (data[off] != 0x47) continue;
    final pid = ((data[off + 1] & 0x1F) << 8) | data[off + 2];
    if (pid != targetPid) continue;
    final payloadStart = (data[off + 1] & 0x40) != 0;
    if (payloadStart) {
      flush();
      current = [];
      currentPts = _pesPts(data, off);
    }
    current ??= [];
    current!.add(Uint8List.fromList(data.sublist(off, off + 188)));
  }
  flush();
  return units;
}

/// 读 PES 头 PTS（90kHz）；无 PTS 返回 -1。
int _pesPts(List<int> data, int packetOff) {
  final adaptation = (data[packetOff + 3] >> 4) & 0x03;
  var pos = packetOff + 4;
  if (adaptation == 3) pos += 1 + data[pos];
  // PES: 00 00 01 stream_id len(2) flags... PTS 在 pos+9
  if (pos + 14 > packetOff + 188) return -1;
  if (data[pos] != 0 || data[pos + 1] != 0 || data[pos + 2] != 1) return -1;
  final ptsDtsFlags = (data[pos + 7] >> 6) & 0x03;
  if (ptsDtsFlags < 2) return -1;
  final d = data;
  final p = pos + 9;
  return (((d[p] >> 1) & 0x07) << 30) |
      (d[p + 1] << 22) |
      (((d[p + 2] >> 1) & 0x7F) << 15) |
      (d[p + 3] << 7) |
      ((d[p + 4] >> 1) & 0x7F);
}

/// 裸 ADTS AAC → PES 单元（合成 TS 包）。PTS 从 [basePts90k] 起
/// 按每帧 1024 采样累加。
List<_PesUnit> _adtsUnits(List<int> data, int basePts90k) {
  const sampleRates = [
    96000, 88200, 64000, 48000, 44100, 32000,
    24000, 22050, 16000, 12000, 11025, 8000, 7350,
  ];
  final units = <_PesUnit>[];
  var pos = 0;
  var pts = basePts90k;
  while (pos + 7 <= data.length) {
    if (data[pos] != 0xFF || (data[pos + 1] & 0xF0) != 0xF0) {
      pos++;
      continue;
    }
    final protectionAbsent = data[pos + 1] & 0x01;
    final sampleRateIndex = (data[pos + 2] >> 2) & 0x0F;
    final frameLength =
        ((data[pos + 3] & 0x03) << 11) | (data[pos + 4] << 3) | (data[pos + 5] >> 5);
    if (frameLength < 7 || pos + frameLength > data.length) break;
    final headerLength = protectionAbsent == 1 ? 7 : 9;
    final frame = data.sublist(pos, pos + frameLength);
    // PES 头（带 PTS）
    final pesPayloadLength = frame.length;
    final pes = BytesBuilder()
      ..add([0, 0, 1, 0xC0])
      ..add([
        ((pesPayloadLength + 8) >> 8) & 0xFF,
        (pesPayloadLength + 8) & 0xFF,
      ])
      ..add([0x80, 0x80, 5])
      ..add(_encodeTimestamp(0x2, pts))
      ..add(frame);
    units.add(_PesUnit(false, pts, _packetizePes(pes.toBytes(), headerLength)));
    final rate = sampleRateIndex < sampleRates.length
        ? sampleRates[sampleRateIndex]
        : 44100;
    pts += 1024 * 90000 ~/ rate;
    pos += frameLength;
  }
  return units;
}

List<int> _encodeTimestamp(int prefix, int pts) => [
      (prefix << 4) | (((pts >> 30) & 0x07) << 1) | 1,
      (pts >> 22) & 0xFF,
      (((pts >> 15) & 0x7F) << 1) | 1,
      (pts >> 7) & 0xFF,
      ((pts & 0x7F) << 1) | 1,
    ];

/// PES 字节 → TS 包（音频 PID，首包 payload_unit_start）。
/// [adtsHeaderLength] 仅用于占位对齐说明，不影响打包。
List<Uint8List> _packetizePes(Uint8List pes, int adtsHeaderLength) {
  final packets = <Uint8List>[];
  var pos = 0;
  var first = true;
  while (pos < pes.length) {
    final packet = Uint8List(188)..fillRange(0, 188, 0xFF);
    packet[0] = 0x47;
    packet[1] = (first ? 0x40 : 0) | ((tsAudioPid >> 8) & 0x1F);
    packet[2] = tsAudioPid & 0xFF;
    final remaining = pes.length - pos;
    if (remaining >= 184) {
      packet[3] = 0x10; // 只有载荷
      packet.setRange(4, 188, pes, pos);
      pos += 184;
    } else {
      // 自适应字段填充
      final stuffing = 183 - remaining;
      packet[3] = 0x30; // 自适应 + 载荷
      packet[4] = stuffing;
      if (stuffing > 0) packet[5] = 0;
      packet.setRange(5 + stuffing, 188, pes, pos);
      pos = pes.length;
    }
    packets.add(packet);
    first = false;
  }
  return packets;
}

Uint8List _remapPacket(Uint8List packet, int newPid, TsMuxState st) {
  final out = Uint8List.fromList(packet);
  out[1] = (out[1] & 0x40) | ((newPid >> 8) & 0x1F);
  out[2] = newPid & 0xFF;
  final adaptation = (out[3] >> 4) & 0x03;
  if (adaptation == 1 || adaptation == 3) {
    out[3] = (out[3] & 0xF0) | st._nextContinuity(newPid);
  }
  return out;
}

Uint8List _patPacket(TsMuxState st) {
  final section = <int>[
    0x00, // table_id
    0xB0, 0x0D, // section_length = 13
    0x00, 0x01, // transport_stream_id
    0xC1, // version 0, current
    0x00, 0x00, // section / last section
    0x00, 0x01, // program 1
    0xE0 | ((_pmtPid >> 8) & 0x1F), _pmtPid & 0xFF,
  ];
  return _psiPacket(0, section, st);
}

Uint8List _pmtPacket(TsMuxState st) {
  final section = <int>[
    0x02, // table_id
    0xB0, 0x17, // section_length = 23
    0x00, 0x01, // program_number
    0xC1,
    0x00, 0x00,
    0xE0 | ((tsVideoPid >> 8) & 0x1F), tsVideoPid & 0xFF, // PCR PID
    0xF0, 0x00, // program_info_length
    0x1B, // H.264
    0xE0 | ((tsVideoPid >> 8) & 0x1F), tsVideoPid & 0xFF,
    0xF0, 0x00,
    0x0F, // AAC ADTS
    0xE0 | ((tsAudioPid >> 8) & 0x1F), tsAudioPid & 0xFF,
    0xF0, 0x00,
  ];
  return _psiPacket(_pmtPid, section, st);
}

Uint8List _psiPacket(int pid, List<int> section, TsMuxState st) {
  final crc = _crc32Mpeg(section);
  final payload = <int>[
    0, // pointer_field
    ...section,
    (crc >> 24) & 0xFF,
    (crc >> 16) & 0xFF,
    (crc >> 8) & 0xFF,
    crc & 0xFF,
  ];
  final packet = Uint8List(188)..fillRange(0, 188, 0xFF);
  packet[0] = 0x47;
  packet[1] = 0x40 | ((pid >> 8) & 0x1F);
  packet[2] = pid & 0xFF;
  packet[3] = 0x10 | st._nextContinuity(pid);
  packet.setRange(4, 4 + payload.length, payload);
  return packet;
}

/// MPEG CRC-32（多项式 0x04C11DB7，初值 0xFFFFFFFF，无反射）。
int _crc32Mpeg(List<int> data) {
  var crc = 0xFFFFFFFF;
  for (final byte in data) {
    crc ^= byte << 24;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 0x80000000) != 0
          ? ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF
          : (crc << 1) & 0xFFFFFFFF;
    }
  }
  return crc;
}
