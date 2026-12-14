import 'dart:typed_data';

import 'flv_muxer.dart';

/// MP4/MOV 解复用（纯 Dart）：把本地 H.264 + AAC 文件拆成样本，
/// 供无人推流 remux 到 FLV/RTMP（不转码）。
///
/// 只支持 avc1（H.264）画面轨 + mp4a（AAC）声音轨；其他编码
/// （HEVC/VP9/MP3 等）如实报 unsupported，不假装能推。
/// 样本数据不整文件读入内存：只解析 moov 索引，推流时按
/// offset/size 逐样本读文件。

class Mp4Sample {
  const Mp4Sample({
    required this.offset,
    required this.size,
    required this.dtsMs,
    required this.ptsMs,
    required this.isVideo,
  });
  final int offset;
  final int size;
  final int dtsMs;
  final int ptsMs;
  final bool isVideo;
}

class Mp4Info {
  const Mp4Info({
    required this.samples,
    required this.durationMs,
    this.sps,
    this.pps,
    this.nalLengthSize = 4,
    this.audioProfile = 1,
    this.audioSampleRateIndex = 4,
    this.audioChannels = 2,
    this.hasVideo = false,
    this.hasAudio = false,
  });

  /// 全部样本按 DTS 升序（画面/声音交织）。
  final List<Mp4Sample> samples;
  final int durationMs;
  final Uint8List? sps;
  final Uint8List? pps;
  final int nalLengthSize;
  final int audioProfile; // ADTS profile（1 = AAC LC）
  final int audioSampleRateIndex;
  final int audioChannels;
  final bool hasVideo;
  final bool hasAudio;
}

class Mp4Unsupported implements Exception {
  Mp4Unsupported(this.reason);
  final String reason;
  @override
  String toString() => reason;
}

const _sampleRates = [
  96000, 88200, 64000, 48000, 44100, 32000,
  24000, 22050, 16000, 12000, 11025, 8000,
];

int sampleRateIndexFor(int rate) {
  var best = 4;
  var bestDiff = 1 << 62;
  for (var i = 0; i < _sampleRates.length; i++) {
    final d = (_sampleRates[i] - rate).abs();
    if (d < bestDiff) {
      bestDiff = d;
      best = i;
    }
  }
  return best;
}

class _Box {
  const _Box(this.type, this.start, this.size, this.headerSize);
  final String type;
  final int start; // box 起始（含头）
  final int size;
  final int headerSize;
  int get contentStart => start + headerSize;
  int get end => start + size;
}

class _Reader {
  _Reader(this.data);
  final Uint8List data;
  int u8(int o) => data[o];
  int u16(int o) => (data[o] << 8) | data[o + 1];
  int u32(int o) =>
      (data[o] << 24) | (data[o + 1] << 16) | (data[o + 2] << 8) | data[o + 3];
  int u64(int o) => u32(o) * 4294967296 + u32(o + 4);
  String typeAt(int o) => String.fromCharCodes(data.sublist(o, o + 4));
}

List<_Box> _boxes(_Reader r, int start, int end) {
  final out = <_Box>[];
  var pos = start;
  while (pos + 8 <= end && pos + 8 <= r.data.length) {
    var size = r.u32(pos);
    final type = r.typeAt(pos + 4);
    var header = 8;
    if (size == 1) {
      size = r.u64(pos + 8);
      header = 16;
    } else if (size == 0) {
      size = end - pos;
    }
    if (size < header || pos + size > end + 8) break;
    out.add(_Box(type, pos, size, header));
    pos += size;
  }
  return out;
}

_Box? _find(_Reader r, int start, int end, String type) {
  for (final b in _boxes(r, start, end)) {
    if (b.type == type) return b;
  }
  return null;
}

/// 解析 MP4/MOV 索引。[head] 需包含完整 moov（调用方读文件头
/// 若干 MB 或整文件；moov 在尾部时调用方应传整文件字节或尾部）。
/// 这里接受整文件字节最简单可靠；大文件由调用方决定读取策略
/// （见 loop_push 的 readMoovBytes：先读头 8MB，找不到 moov
/// 再读尾部拼接——为保持简单与可靠，本函数只认传入字节）。
Mp4Info parseMp4(Uint8List bytes) {
  final r = _Reader(bytes);
  final moov = _find(r, 0, bytes.length, 'moov');
  if (moov == null) {
    throw Mp4Unsupported('不是 MP4/MOV 文件（找不到 moov 索引）');
  }
  final samples = <Mp4Sample>[];
  Uint8List? sps, pps;
  var nalLengthSize = 4;
  var audioProfile = 1, audioRateIndex = 4, audioChannels = 2;
  var hasVideo = false, hasAudio = false;
  var durationMs = 0;
  String? unsupported;
  // fMP4: trackId -> (timescale, isVideo); stbl 无样本的轨靠 moof 补
  final fragTracks = <int, ({int timescale, bool isVideo})>{};
  final stblSampleTracks = <int>{};

  for (final trak in _boxes(r, moov.contentStart, moov.end)
      .where((b) => b.type == 'trak')) {
    final mdia = _find(r, trak.contentStart, trak.end, 'mdia');
    if (mdia == null) continue;
    final mdhd = _find(r, mdia.contentStart, mdia.end, 'mdhd');
    final hdlr = _find(r, mdia.contentStart, mdia.end, 'hdlr');
    final minf = _find(r, mdia.contentStart, mdia.end, 'minf');
    if (mdhd == null || hdlr == null || minf == null) continue;
    final version = r.u8(mdhd.contentStart);
    final timescale =
        version == 1 ? r.u32(mdhd.contentStart + 20) : r.u32(mdhd.contentStart + 12);
    if (timescale <= 0) continue;
    final handler = r.typeAt(hdlr.contentStart + 8);
    final stbl = _find(r, minf.contentStart, minf.end, 'stbl');
    if (stbl == null) continue;
    final stsd = _find(r, stbl.contentStart, stbl.end, 'stsd');
    if (stsd == null) continue;
    // stsd: version/flags(4) + entry_count(4) + 第一个 sample entry
    final entryStart = stsd.contentStart + 8;
    if (entryStart + 8 > bytes.length) continue;
    final codec = r.typeAt(entryStart + 4);
    final isVideo = handler == 'vide';
    final isAudio = handler == 'soun';
    if (!isVideo && !isAudio) continue;
    if (isVideo && codec != 'avc1') {
      unsupported = '画面编码是 $codec，无人推流只支持 H.264（avc1）';
      continue;
    }
    if (isAudio && codec != 'mp4a') {
      unsupported = '声音编码是 $codec，无人推流只支持 AAC（mp4a）';
      continue;
    }
    final tkhd = _find(r, trak.contentStart, trak.end, 'tkhd');
    var trackId = 0;
    if (tkhd != null) {
      final v = r.u8(tkhd.contentStart);
      trackId = r.u32(tkhd.contentStart + (v == 1 ? 20 : 12));
    }
    if (trackId > 0) {
      fragTracks[trackId] = (timescale: timescale, isVideo: isVideo);
    }
    if (isVideo) {
      hasVideo = true;
      // avc1 entry: 固定 78 字节头后跟子 box（avcC 等）
      final avcC = _find(r, entryStart + 8 + 78, entryStart + r.u32(entryStart), 'avcC');
      if (avcC != null) {
        var p = avcC.contentStart;
        nalLengthSize = (r.u8(p + 4) & 0x03) + 1;
        final numSps = r.u8(p + 5) & 0x1F;
        p += 6;
        for (var i = 0; i < numSps && p + 2 <= bytes.length; i++) {
          final len = r.u16(p);
          if (i == 0) sps = Uint8List.sublistView(bytes, p + 2, p + 2 + len);
          p += 2 + len;
        }
        if (p < bytes.length) {
          final numPps = r.u8(p);
          p += 1;
          for (var i = 0; i < numPps && p + 2 <= bytes.length; i++) {
            final len = r.u16(p);
            if (i == 0) pps = Uint8List.sublistView(bytes, p + 2, p + 2 + len);
            p += 2 + len;
          }
        }
      }
    } else {
      hasAudio = true;
      // mp4a entry: channels(2)@+24, samplesize(2), samplerate(4, 16.16)@+32
      audioChannels = r.u16(entryStart + 8 + 16);
      if (audioChannels <= 0 || audioChannels > 8) audioChannels = 2;
      final rate = r.u32(entryStart + 8 + 24) >> 16;
      if (rate > 0) audioRateIndex = sampleRateIndexFor(rate);
      // esds 里的 AudioSpecificConfig 更准（profile/rate/channels）
      final esds = _find(r, entryStart + 8 + 28, entryStart + r.u32(entryStart), 'esds');
      if (esds != null) {
        final asc = _parseEsdsAsc(bytes, esds.contentStart, esds.end);
        if (asc != null) {
          audioProfile = asc.$1 - 1; // objectType → ADTS profile
          if (audioProfile < 0) audioProfile = 1;
          audioRateIndex = asc.$2;
          audioChannels = asc.$3;
        }
      }
    }

    // 样本表：stsz 大小、stsc/stco|co64 chunk 偏移、stts DTS、ctts PTS 偏移
    final sizes = <int>[];
    final stsz = _find(r, stbl.contentStart, stbl.end, 'stsz');
    if (stsz == null) continue;
    final sampleSize = r.u32(stsz.contentStart + 4);
    final count = r.u32(stsz.contentStart + 8);
    if (count > 0 && trackId > 0) stblSampleTracks.add(trackId);
    for (var i = 0; i < count; i++) {
      sizes.add(sampleSize != 0
          ? sampleSize
          : r.u32(stsz.contentStart + 12 + i * 4));
    }
    final chunkOffsets = <int>[];
    final stco = _find(r, stbl.contentStart, stbl.end, 'stco');
    final co64 = _find(r, stbl.contentStart, stbl.end, 'co64');
    if (stco != null) {
      final n = r.u32(stco.contentStart + 4);
      for (var i = 0; i < n; i++) {
        chunkOffsets.add(r.u32(stco.contentStart + 8 + i * 4));
      }
    } else if (co64 != null) {
      final n = r.u32(co64.contentStart + 4);
      for (var i = 0; i < n; i++) {
        chunkOffsets.add(r.u64(co64.contentStart + 8 + i * 8));
      }
    }
    // stsc: (firstChunk, samplesPerChunk, descIdx) 段
    final stscSegs = <(int, int)>[];
    final stsc = _find(r, stbl.contentStart, stbl.end, 'stsc');
    if (stsc != null) {
      final n = r.u32(stsc.contentStart + 4);
      for (var i = 0; i < n; i++) {
        stscSegs.add((
          r.u32(stsc.contentStart + 8 + i * 12),
          r.u32(stsc.contentStart + 12 + i * 12),
        ));
      }
    }
    final offsets = List<int>.filled(count, 0);
    var sampleIdx = 0;
    for (var chunk = 1; chunk <= chunkOffsets.length && sampleIdx < count; chunk++) {
      var perChunk = 1;
      for (final seg in stscSegs) {
        if (seg.$1 <= chunk) perChunk = seg.$2;
      }
      var off = chunkOffsets[chunk - 1];
      for (var i = 0; i < perChunk && sampleIdx < count; i++) {
        offsets[sampleIdx] = off;
        off += sizes[sampleIdx];
        sampleIdx++;
      }
    }
    // stts → DTS
    final dts = List<int>.filled(count, 0);
    final stts = _find(r, stbl.contentStart, stbl.end, 'stts');
    if (stts != null) {
      var idx = 0;
      var t = 0;
      final n = r.u32(stts.contentStart + 4);
      for (var i = 0; i < n && idx < count; i++) {
        final c = r.u32(stts.contentStart + 8 + i * 8);
        final delta = r.u32(stts.contentStart + 12 + i * 8);
        for (var j = 0; j < c && idx < count; j++) {
          dts[idx++] = t;
          t += delta;
        }
      }
    }
    // ctts → PTS = DTS + offset
    final ptsOff = List<int>.filled(count, 0);
    final ctts = _find(r, stbl.contentStart, stbl.end, 'ctts');
    if (ctts != null) {
      var idx = 0;
      final n = r.u32(ctts.contentStart + 4);
      for (var i = 0; i < n && idx < count; i++) {
        final c = r.u32(ctts.contentStart + 8 + i * 8);
        final off = r.u32(ctts.contentStart + 12 + i * 8);
        for (var j = 0; j < c && idx < count; j++) {
          ptsOff[idx++] = off;
        }
      }
    }
    for (var i = 0; i < count; i++) {
      final dtsMs = dts[i] * 1000 ~/ timescale;
      final ptsMs = (dts[i] + ptsOff[i]) * 1000 ~/ timescale;
      samples.add(Mp4Sample(
        offset: offsets[i],
        size: sizes[i],
        dtsMs: dtsMs,
        ptsMs: ptsMs,
        isVideo: isVideo,
      ));
      if (ptsMs > durationMs) durationMs = ptsMs;
    }
  }

  // fMP4（YouTube adaptive / X 分段常见）：moov 里 stsz 为空，
  // 样本在 moof/traf/trun 里。旧实现只认 stbl，fMP4 配对合并
  // 必然失败（2026-12-14 审计）。解析 trex 默认值 + tfhd/tfdt/trun。
  final topBoxes = _boxes(r, 0, bytes.length);
  if (topBoxes.any((b) => b.type == 'moof')) {
    final trexDefaults = <int, ({int duration, int size})>{};
    final mvex = _find(r, moov.contentStart, moov.end, 'mvex');
    if (mvex != null) {
      for (final trex in _boxes(r, mvex.contentStart, mvex.end)
          .where((b) => b.type == 'trex')) {
        final id = r.u32(trex.contentStart + 4);
        trexDefaults[id] = (
          duration: r.u32(trex.contentStart + 12),
          size: r.u32(trex.contentStart + 16),
        );
      }
    }
    for (final moof in topBoxes.where((b) => b.type == 'moof')) {
      for (final traf in _boxes(r, moof.contentStart, moof.end)
          .where((b) => b.type == 'traf')) {
        final tfhd = _find(r, traf.contentStart, traf.end, 'tfhd');
        if (tfhd == null) continue;
        final flags = (r.u8(tfhd.contentStart + 1) << 16) |
            (r.u8(tfhd.contentStart + 2) << 8) |
            r.u8(tfhd.contentStart + 3);
        var p = tfhd.contentStart + 4;
        final trackId = r.u32(p);
        p += 4;
        int? baseOffset;
        if (flags & 0x1 != 0) { baseOffset = r.u64(p); p += 8; }
        if (flags & 0x2 != 0) p += 4;
        int? defDuration, defSize;
        if (flags & 0x8 != 0) { defDuration = r.u32(p); p += 4; }
        if (flags & 0x10 != 0) { defSize = r.u32(p); p += 4; }
        final meta = fragTracks[trackId];
        if (meta == null || stblSampleTracks.contains(trackId)) continue;
        defDuration ??= trexDefaults[trackId]?.duration;
        defSize ??= trexDefaults[trackId]?.size;
        var decodeTime = 0;
        final tfdt = _find(r, traf.contentStart, traf.end, 'tfdt');
        if (tfdt != null) {
          decodeTime = r.u8(tfdt.contentStart) == 1
              ? r.u64(tfdt.contentStart + 4)
              : r.u32(tfdt.contentStart + 4);
        }
        var dataCursor = baseOffset ?? moof.start;
        for (final trun in _boxes(r, traf.contentStart, traf.end)
            .where((b) => b.type == 'trun')) {
          final version = r.u8(trun.contentStart);
          final tflags = (r.u8(trun.contentStart + 1) << 16) |
              (r.u8(trun.contentStart + 2) << 8) |
              r.u8(trun.contentStart + 3);
          var q = trun.contentStart + 4;
          final count = r.u32(q);
          q += 4;
          int? dataOffset;
          if (tflags & 0x1 != 0) {
            final v = r.u32(q);
            dataOffset = v >= 0x80000000 ? v - 0x100000000 : v;
            q += 4;
          }
          if (tflags & 0x4 != 0) q += 4;
          var offset = dataOffset != null
              ? (baseOffset ?? moof.start) + dataOffset
              : dataCursor;
          for (var i = 0; i < count; i++) {
            var duration = defDuration ?? 0;
            var size = defSize ?? 0;
            var ctOffset = 0;
            if (tflags & 0x100 != 0) { duration = r.u32(q); q += 4; }
            if (tflags & 0x200 != 0) { size = r.u32(q); q += 4; }
            if (tflags & 0x400 != 0) q += 4;
            if (tflags & 0x800 != 0) {
              final v = r.u32(q);
              ctOffset = (version == 1 && v >= 0x80000000)
                  ? v - 0x100000000
                  : v;
              q += 4;
            }
            if (size > 0 && offset + size <= bytes.length) {
              final dtsMs = decodeTime * 1000 ~/ meta.timescale;
              final ptsMs =
                  (decodeTime + ctOffset) * 1000 ~/ meta.timescale;
              samples.add(Mp4Sample(
                offset: offset,
                size: size,
                dtsMs: dtsMs,
                ptsMs: ptsMs,
                isVideo: meta.isVideo,
              ));
              if (ptsMs > durationMs) durationMs = ptsMs;
            }
            offset += size;
            decodeTime += duration;
          }
          dataCursor = offset;
        }
      }
    }
    samples.sort((a, b) => a.dtsMs.compareTo(b.dtsMs));
  }

  if (!hasVideo && !hasAudio) {
    throw Mp4Unsupported(unsupported ?? '没有可推的 H.264/AAC 轨道');
  }
  if (hasVideo && (sps == null || pps == null)) {
    throw Mp4Unsupported('H.264 参数集（SPS/PPS）缺失，无法推流');
  }
  samples.sort((a, b) => a.dtsMs.compareTo(b.dtsMs));
  return Mp4Info(
    samples: samples,
    durationMs: durationMs,
    sps: sps,
    pps: pps,
    nalLengthSize: nalLengthSize,
    audioProfile: audioProfile,
    audioSampleRateIndex: audioRateIndex,
    audioChannels: audioChannels,
    hasVideo: hasVideo,
    hasAudio: hasAudio,
  );
}

/// esds 里找 DecoderSpecificInfo（tag 0x05）的 AudioSpecificConfig。
(int, int, int)? _parseEsdsAsc(Uint8List b, int start, int end) {
  var p = start + 4; // version/flags
  (int, int)? readDescriptor(int pos) {
    if (pos >= end) return null;
    final tag = b[pos++];
    var len = 0;
    for (var i = 0; i < 4 && pos < end; i++) {
      final byte = b[pos++];
      len = (len << 7) | (byte & 0x7F);
      if ((byte & 0x80) == 0) break;
    }
    return (tag, pos); // 返回 tag 与内容起始；len 由调用方按需再读
  }

  // 顺序扫描描述符，找 0x05
  while (p < end - 2) {
    final d = readDescriptor(p);
    if (d == null) break;
    final (tag, content) = d;
    if (tag == 0x05 && content + 2 <= end) {
      final bits = (b[content] << 8) | b[content + 1];
      final objectType = (bits >> 11) & 0x1F;
      final rateIndex = (bits >> 7) & 0x0F;
      final channels = (bits >> 3) & 0x0F;
      if (objectType > 0 && rateIndex < 12 && channels > 0) {
        return (objectType, rateIndex, channels);
      }
      return null;
    }
    // 跳过：ES_Descriptor(0x03) 头 3 字节、DecoderConfig(0x04) 头 13 字节
    if (tag == 0x03) {
      p = content + 3;
    } else if (tag == 0x04) {
      p = content + 13;
    } else {
      break;
    }
  }
  return null;
}

/// AVCC 样本（长度前缀 NAL）→ H264Nal 列表。
List<H264Nal> avccSampleToNals(Uint8List sample, int nalLengthSize) {
  final out = <H264Nal>[];
  var p = 0;
  while (p + nalLengthSize <= sample.length) {
    var len = 0;
    for (var i = 0; i < nalLengthSize; i++) {
      len = (len << 8) | sample[p + i];
    }
    p += nalLengthSize;
    if (len <= 0 || p + len > sample.length) break;
    out.add(H264Nal(
        sample[p] & 0x1F, Uint8List.sublistView(sample, p, p + len)));
    p += len;
  }
  return out;
}
