import 'dart:typed_data';

/// MPEG-TS 解复用（纯 Dart，转推管线用）：从 HLS 的 TS 分段里
/// 拆出 H.264 视频 PES 与 AAC 音频 PES，带 PTS/DTS。
///
/// 只认 H.264 (0x1B) + AAC ADTS (0x0F)——FLV/RTMP 能承载的组合。
/// H.265 / LATM 等如实标记 unsupported，由上层报错，不硬转。

enum TsStreamKind { video, audio }

class TsFrame {
  const TsFrame({
    required this.kind,
    required this.ptsMs,
    required this.dtsMs,
    required this.payload,
  });
  final TsStreamKind kind;

  /// 相对首帧归一化后的毫秒时间戳（已处理 33 位回绕）。
  final int ptsMs;
  final int dtsMs;

  /// 视频 = Annex-B 字节；音频 = ADTS 字节。
  final Uint8List payload;
}

class TsDemuxer {
  int? _pmtPid;
  int? _videoPid;
  int? _audioPid;
  String? unsupportedCodec; // 如 'H.265'，上层据此如实报错

  final Map<int, _PesBuffer> _pes = {};
  int? _basePts; // 首个 PTS（90kHz 原始值），归一化基准
  int _wrapOffset = 0;
  int? _lastRawPts;

  bool get hasVideo => _videoPid != null;
  bool get hasAudio => _audioPid != null;

  /// 时间戳归一化基准（90kHz 原始 PTS）。双路解复用（纯画面 +
  /// 独立音轨）时把画面路的基准共享给声音路，两路帧时间戳才
  /// 同源可比；未设置时以本路首帧为基准。
  // ignore: unnecessary_getters_setters
  int? get basePts90k => _basePts;
  set basePts90k(int? v) => _basePts = v;

  /// 喂一个 TS 分段（或任意字节块，内部按 188 对齐），返回完整 PES 帧。
  List<TsFrame> feed(Uint8List data) {
    final out = <TsFrame>[];
    var offset = _findSync(data);
    if (offset < 0) return out;
    while (offset + 188 <= data.length) {
      if (data[offset] != 0x47) {
        final next = _findSync(Uint8List.sublistView(data, offset + 1));
        if (next < 0) break;
        offset += 1 + next;
        continue;
      }
      _packet(Uint8List.sublistView(data, offset, offset + 188), out);
      offset += 188;
    }
    return out;
  }

  /// 流结束时吐出残余 PES。
  List<TsFrame> flush() {
    final out = <TsFrame>[];
    for (final entry in _pes.entries) {
      final frame = _finishPes(entry.key, entry.value);
      if (frame != null) out.add(frame);
    }
    _pes.clear();
    return out;
  }

  int _findSync(Uint8List d) {
    for (var i = 0; i + 188 <= d.length; i++) {
      if (d[i] == 0x47 &&
          (i + 188 >= d.length || d[i + 188] == 0x47)) {
        return i;
      }
    }
    return d.isNotEmpty && d[0] == 0x47 ? 0 : -1;
  }

  void _packet(Uint8List p, List<TsFrame> out) {
    final payloadStart = (p[1] & 0x40) != 0;
    final pid = ((p[1] & 0x1F) << 8) | p[2];
    final adaptation = (p[3] >> 4) & 0x03;
    if (adaptation == 0 || adaptation == 2) return; // 无载荷
    var pos = 4;
    if (adaptation == 3) {
      pos += 1 + p[4];
      if (pos >= 188) return;
    }
    final payload = Uint8List.sublistView(p, pos);
    if (pid == 0) {
      _parsePat(payload);
      return;
    }
    if (pid == _pmtPid) {
      _parsePmt(payload);
      return;
    }
    if (pid != _videoPid && pid != _audioPid) return;

    if (payloadStart) {
      final prev = _pes[pid];
      if (prev != null && prev.data.isNotEmpty) {
        final frame = _finishPes(pid, prev);
        if (frame != null) out.add(frame);
      }
      _pes[pid] = _PesBuffer();
    }
    final buf = _pes[pid];
    if (buf == null) return; // 没等到 PES 起始就来了续包，丢弃
    buf.data.add(payload);
    // PES 长度字段非 0（音频常见）且已收齐：立即吐出，不等下一个 PES，
    // 否则最后一帧音频会滞留到下一分段。
    final data = buf.data.toBytes();
    if (data.length >= 6) {
      final pesLength = (data[4] << 8) | data[5];
      if (pesLength > 0 && data.length >= 6 + pesLength) {
        final frame = _finishPes(pid, buf);
        if (frame != null) out.add(frame);
        _pes.remove(pid);
      }
    }
  }

  void _parsePat(Uint8List payload) {
    if (payload.isEmpty) return;
    final pointer = payload[0];
    final start = 1 + pointer;
    if (start + 12 > payload.length) return;
    final sectionLength =
        ((payload[start + 1] & 0x0F) << 8) | payload[start + 2];
    final end = start + 3 + sectionLength - 4; // 去掉 CRC
    var pos = start + 8;
    while (pos + 4 <= end && pos + 4 <= payload.length) {
      final program = (payload[pos] << 8) | payload[pos + 1];
      final pid = ((payload[pos + 2] & 0x1F) << 8) | payload[pos + 3];
      if (program != 0) _pmtPid = pid;
      pos += 4;
    }
  }

  void _parsePmt(Uint8List payload) {
    if (payload.isEmpty) return;
    final pointer = payload[0];
    final start = 1 + pointer;
    if (start + 12 > payload.length) return;
    final sectionLength =
        ((payload[start + 1] & 0x0F) << 8) | payload[start + 2];
    final end = start + 3 + sectionLength - 4;
    final programInfoLength =
        ((payload[start + 10] & 0x0F) << 8) | payload[start + 11];
    var pos = start + 12 + programInfoLength;
    while (pos + 5 <= end && pos + 5 <= payload.length) {
      final streamType = payload[pos];
      final pid = ((payload[pos + 1] & 0x1F) << 8) | payload[pos + 2];
      final esInfoLength =
          ((payload[pos + 3] & 0x0F) << 8) | payload[pos + 4];
      switch (streamType) {
        case 0x1B:
          _videoPid = pid;
        case 0x0F:
          _audioPid = pid;
        case 0x24:
          unsupportedCodec = 'H.265';
        case 0x11:
          unsupportedCodec = 'AAC-LATM';
      }
      pos += 5 + esInfoLength;
    }
  }

  TsFrame? _finishPes(int pid, _PesBuffer buf) {
    final data = buf.data.toBytes();
    buf.data.clear();
    // PES 头：00 00 01 stream_id(1) length(2) flags...
    if (data.length < 9 ||
        data[0] != 0 ||
        data[1] != 0 ||
        data[2] != 1) {
      return null;
    }
    final ptsDtsFlags = (data[7] >> 6) & 0x03;
    final headerDataLength = data[8];
    final payloadStart = 9 + headerDataLength;
    if (payloadStart > data.length) return null;
    int? pts;
    int? dts;
    if (ptsDtsFlags >= 2 && data.length >= 14) {
      pts = _readTimestamp(data, 9);
    }
    if (ptsDtsFlags == 3 && data.length >= 19) {
      dts = _readTimestamp(data, 14);
    }
    final rawPts = pts ?? dts ?? 0;
    final ptsMs = _normalizeMs(rawPts);
    final dtsMs = dts == null ? ptsMs : _normalizeMs(dts, isDts: true);
    return TsFrame(
      kind: pid == _videoPid ? TsStreamKind.video : TsStreamKind.audio,
      ptsMs: ptsMs,
      dtsMs: dtsMs,
      payload: Uint8List.sublistView(data, payloadStart),
    );
  }

  int _readTimestamp(Uint8List d, int pos) {
    // 33 位 PTS/DTS，带 marker bits
    return (((d[pos] >> 1) & 0x07) << 30) |
        (d[pos + 1] << 22) |
        (((d[pos + 2] >> 1) & 0x7F) << 15) |
        (d[pos + 3] << 7) |
        ((d[pos + 4] >> 1) & 0x7F);
  }

  /// 90kHz 原始时间戳 → 相对首帧的毫秒（处理 33 位回绕）。
  int _normalizeMs(int raw, {bool isDts = false}) {
    _basePts ??= raw;
    if (!isDts) {
      final last = _lastRawPts;
      if (last != null && raw < last - (1 << 32)) {
        _wrapOffset += 1 << 33;
      }
      _lastRawPts = raw;
    }
    var diff = raw + _wrapOffset - _basePts!;
    // DTS 可能略早于基准（B 帧重排），钳到 0 附近的小负值保留相对关系
    if (diff < -90000) diff = 0;
    return diff ~/ 90;
  }
}

class _PesBuffer {
  final BytesBuilder data = BytesBuilder();
}
