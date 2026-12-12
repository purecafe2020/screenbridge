import 'dart:typed_data';

/// FLV 封装（纯 Dart）：把 H.264 Annex-B 码流 / AAC ADTS 帧转成
/// RTMP 媒体消息的载荷（即 FLV tag 体，不含 tag 头）。
///
/// 两条推流管线共用：
/// - 电视画面推流：screenrecord 输出的裸 H.264（无音频、无时间戳，
///   时间戳由到达时刻生成）；
/// - 解析流转推：TS 解复用出的 H.264 + AAC（带 PTS/DTS）。

class H264Nal {
  const H264Nal(this.type, this.data);
  final int type; // 1 slice / 5 IDR / 6 SEI / 7 SPS / 8 PPS / 9 AUD
  final Uint8List data; // 含 NAL 头字节，不含起始码
  bool get isSlice => type == 1 || type == 5;
  bool get isKeyframe => type == 5;
}

/// 增量 Annex-B 解析器：喂任意分片字节，吐完整 NAL。
class AnnexBParser {
  final BytesBuilder _buf = BytesBuilder();
  bool _started = false;

  /// 返回本次新解析出的完整 NAL（最后一个未结束的 NAL 留在缓冲里）。
  List<H264Nal> feed(Uint8List chunk) {
    _buf.add(chunk);
    final data = _buf.toBytes();
    final starts = _findStartCodes(data);
    if (starts.isEmpty) {
      // 还没找到起始码：只保留尾部可能的半个起始码
      final keep = data.length > 3 ? 3 : data.length;
      _buf.clear();
      _buf.add(Uint8List.sublistView(data, data.length - keep));
      return const [];
    }
    final out = <H264Nal>[];
    for (var i = 0; i < starts.length - 1; i++) {
      final (codePos, codeLen) = starts[i];
      final nalStart = codePos + codeLen;
      var nalEnd = starts[i + 1].$1;
      // 去掉 NAL 尾部零字节（trailing_zero_8bits 属于起始码前缀）
      while (nalEnd > nalStart && data[nalEnd - 1] == 0) {
        nalEnd--;
      }
      if (nalEnd > nalStart) {
        out.add(H264Nal(
          data[nalStart] & 0x1F,
          Uint8List.sublistView(data, nalStart, nalEnd),
        ));
      }
    }
    _started = true;
    final lastStart = starts.last.$1;
    _buf.clear();
    _buf.add(Uint8List.sublistView(data, lastStart));
    return out;
  }

  bool get started => _started;

  /// 找全部起始码位置，返回 (位置, 起始码长度 3 或 4)。
  List<(int, int)> _findStartCodes(Uint8List d) {
    final out = <(int, int)>[];
    var i = 0;
    while (i + 3 <= d.length) {
      if (d[i] == 0 && d[i + 1] == 0) {
        if (d[i + 2] == 1) {
          out.add((i, 3));
          i += 3;
          continue;
        }
        if (i + 4 <= d.length && d[i + 2] == 0 && d[i + 3] == 1) {
          out.add((i, 4));
          i += 4;
          continue;
        }
      }
      i++;
    }
    return out;
  }
}

/// slice 头的 first_mb_in_slice 是否为 0（新一帧的第一个 slice）。
/// 解析失败时保守返回 true（当新帧处理，至多多分一帧）。
bool sliceStartsFrame(Uint8List nal) {
  if (nal.length < 2) return true;
  // RBSP：去掉防竞争字节 00 00 03 → 00 00
  final rbsp = <int>[];
  var zeros = 0;
  for (var i = 1; i < nal.length && rbsp.length < 8; i++) {
    final b = nal[i];
    if (zeros >= 2 && b == 3) {
      zeros = 0;
      continue;
    }
    rbsp.add(b);
    zeros = b == 0 ? zeros + 1 : 0;
  }
  if (rbsp.isEmpty) return true;
  // ue(v)：数前导零个数
  var leadingZeros = 0;
  var bitPos = 0;
  while (true) {
    final byteIndex = bitPos >> 3;
    if (byteIndex >= rbsp.length) return true;
    final bit = (rbsp[byteIndex] >> (7 - (bitPos & 7))) & 1;
    bitPos++;
    if (bit == 1) break;
    leadingZeros++;
    if (leadingZeros > 31) return true;
  }
  // first_mb_in_slice == 0 ⇔ leadingZeros == 0
  return leadingZeros == 0;
}

/// 把 NAL 流组装成访问单元（一帧），并生成 FLV 视频 tag 载荷。
class H264FlvMuxer {
  Uint8List? _sps;
  Uint8List? _pps;
  bool _seqHeaderSent = false;
  final List<H264Nal> _pendingFrame = [];

  bool get hasConfig => _sps != null && _pps != null;

  /// 喂一批 NAL，返回可发送的 FLV 视频 tag 载荷列表（首个可能是
  /// AVC sequence header）。[timestampMs] 是「当前帧」的时间戳，
  /// 由调用方按到达/PTS 给出；同批多帧共用近似值（电视推流场景
  /// 到达即帧时间，足够；转推场景调用方逐帧喂）。
  List<({int ts, Uint8List payload})> feedNals(
      List<H264Nal> nals, int timestampMs,
      {int compositionMs = 0}) {
    final out = <({int ts, Uint8List payload})>[];
    for (final nal in nals) {
      switch (nal.type) {
        case 7:
          if (!_bytesEqual(_sps, nal.data)) {
            _sps = nal.data;
            _seqHeaderSent = false; // 参数变了，重发 sequence header
          }
        case 8:
          if (!_bytesEqual(_pps, nal.data)) {
            _pps = nal.data;
            _seqHeaderSent = false;
          }
        case 9: // AUD：一帧结束
          _flushFrame(out, timestampMs, compositionMs);
        case 1:
        case 5:
          if (_pendingFrame.any((n) => n.isSlice) &&
              sliceStartsFrame(nal.data)) {
            _flushFrame(out, timestampMs, compositionMs);
          }
          _pendingFrame.add(nal);
        default:
          // SEI 等随帧带走（不单独成帧）
          if (nal.type != 6) _pendingFrame.add(nal);
      }
    }
    return out;
  }

  /// 流结束/切换时把残帧吐出。
  List<({int ts, Uint8List payload})> flush(int timestampMs,
      {int compositionMs = 0}) {
    final out = <({int ts, Uint8List payload})>[];
    _flushFrame(out, timestampMs, compositionMs);
    return out;
  }

  void _flushFrame(List<({int ts, Uint8List payload})> out, int timestampMs,
      int compositionMs) {
    final slices = _pendingFrame.where((n) => n.isSlice).toList();
    if (slices.isEmpty) {
      _pendingFrame.clear();
      return;
    }
    if (!hasConfig) {
      // 还没拿到 SPS/PPS 就来了 slice：丢弃，等参数齐了再发，
      // 否则服务器解不了。screenrecord/直播源都会周期性带参数集。
      _pendingFrame.clear();
      return;
    }
    if (!_seqHeaderSent) {
      out.add((ts: timestampMs, payload: _sequenceHeader()));
      _seqHeaderSent = true;
    }
    final keyframe = slices.any((n) => n.isKeyframe);
    final cts = compositionMs < 0 ? 0 : compositionMs;
    final body = BytesBuilder()
      ..add([
        keyframe ? 0x17 : 0x27,
        0x01,
        (cts >> 16) & 0xff,
        (cts >> 8) & 0xff,
        cts & 0xff,
      ]);
    for (final nal in slices) {
      body.add(_u32(nal.data.length));
      body.add(nal.data);
    }
    out.add((ts: timestampMs, payload: body.toBytes()));
    _pendingFrame.clear();
  }

  Uint8List _sequenceHeader() {
    final sps = _sps!;
    final pps = _pps!;
    final out = BytesBuilder()
      ..add([0x17, 0x00, 0, 0, 0]) // keyframe + AVC sequence header
      ..add([
        1, // configurationVersion
        sps.length > 1 ? sps[1] : 0x64, // AVCProfileIndication
        sps.length > 2 ? sps[2] : 0,
        sps.length > 3 ? sps[3] : 0x1F, // AVCLevelIndication
        0xFF, // lengthSizeMinusOne = 3
        0xE1, // numOfSequenceParameterSets = 1
      ])
      ..add([(sps.length >> 8) & 0xff, sps.length & 0xff])
      ..add(sps)
      ..addByte(1) // numOfPictureParameterSets
      ..add([(pps.length >> 8) & 0xff, pps.length & 0xff])
      ..add(pps);
    return out.toBytes();
  }

  bool _bytesEqual(Uint8List? a, Uint8List b) {
    if (a == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

List<int> _u32(int v) =>
    [(v >> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff];

/// 一帧 AAC（已剥 ADTS 头）+ 其格式参数。
class AacFrame {
  const AacFrame({
    required this.data,
    required this.profile,
    required this.sampleRateIndex,
    required this.channels,
  });
  final Uint8List data;
  final int profile; // ADTS profile 字段（0=Main,1=LC,2=SSR,3=LTP）
  final int sampleRateIndex;
  final int channels;
}

/// 增量 ADTS 解析：喂字节流，吐完整 AAC 帧。同步字丢失时自动重同步。
class AdtsParser {
  final BytesBuilder _buf = BytesBuilder();

  List<AacFrame> feed(Uint8List chunk) {
    _buf.add(chunk);
    var data = _buf.toBytes();
    final out = <AacFrame>[];
    while (true) {
      final sync = _findSync(data);
      if (sync < 0) {
        // 只保留尾部 1 字节（可能是半个同步字）
        data = data.length > 1
            ? Uint8List.sublistView(data, data.length - 1)
            : data;
        break;
      }
      if (sync > 0) data = Uint8List.sublistView(data, sync);
      if (data.length < 7) break;
      final protectionAbsent = data[1] & 0x01;
      final profile = (data[2] >> 6) & 0x03;
      final sampleRateIndex = (data[2] >> 2) & 0x0F;
      final channels = ((data[2] & 0x01) << 2) | ((data[3] >> 6) & 0x03);
      final frameLength =
          ((data[3] & 0x03) << 11) | (data[4] << 3) | ((data[5] >> 5) & 0x07);
      final headerLength = protectionAbsent == 1 ? 7 : 9;
      if (frameLength < headerLength || frameLength > 8192) {
        // 假同步：跳过这个字节继续找
        data = Uint8List.sublistView(data, 1);
        continue;
      }
      if (data.length < frameLength) break;
      out.add(AacFrame(
        data: Uint8List.sublistView(data, headerLength, frameLength),
        profile: profile,
        sampleRateIndex: sampleRateIndex,
        channels: channels,
      ));
      data = Uint8List.sublistView(data, frameLength);
    }
    _buf.clear();
    _buf.add(data);
    return out;
  }

  int _findSync(Uint8List d) {
    for (var i = 0; i + 1 < d.length; i++) {
      if (d[i] == 0xFF && (d[i + 1] & 0xF0) == 0xF0) return i;
    }
    return -1;
  }
}

/// AAC → FLV 音频 tag 载荷（含 sequence header 管理）。
class AacFlvMuxer {
  int? _configKey;
  bool _seqHeaderSent = false;

  List<({int ts, Uint8List payload})> feedFrame(AacFrame frame, int ts) {
    final out = <({int ts, Uint8List payload})>[];
    final key =
        (frame.profile << 8) | (frame.sampleRateIndex << 4) | frame.channels;
    if (key != _configKey) {
      _configKey = key;
      _seqHeaderSent = false;
    }
    if (!_seqHeaderSent) {
      // AudioSpecificConfig: objectType(5) + samplingIndex(4) + channels(4)
      final objectType = frame.profile + 1;
      final asc0 = (objectType << 3) | (frame.sampleRateIndex >> 1);
      final asc1 =
          ((frame.sampleRateIndex & 0x01) << 7) | (frame.channels << 3);
      out.add((
        ts: ts,
        payload: Uint8List.fromList([0xAF, 0x00, asc0 & 0xff, asc1 & 0xff]),
      ));
      _seqHeaderSent = true;
    }
    final body = BytesBuilder()
      ..add([0xAF, 0x01])
      ..add(frame.data);
    out.add((ts: ts, payload: body.toBytes()));
    return out;
  }
}
