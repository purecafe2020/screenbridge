import 'dart:io';
import 'dart:typed_data';

import 'flv_muxer.dart';
import 'l10n.dart';
import 'mp4_demuxer.dart';

/// 打包配乐/配音轨：用户自己的本地音频文件，循环铺到无声源
/// （无音轨的本地文件 / 纯画面 HLS）上，与画面一起 remux 推流。
///
/// 可行性边界（如实）：
/// - 源本身无声 + BGM 是 AAC：可直接把 BGM 的 AAC 帧按时间戳
///   交织进现有 FLV/RTMP 管线（不解码、不重编码），本文件实现。
/// - 源本身有声时把 BGM「混」进去（压低原声/叠加配音）需要
///   解码两路 PCM 混音再 AAC 重编码，当前纯 remux 管线做不到，
///   上层如实提示并跳过 BGM，绝不假装混音、也不盖掉原声。
/// - MP3/WAV/FLAC 等非 AAC 文件同理需要转码，如实报不支持，
///   引导用户先转成 .aac/.m4a（AAC）。
class BgmUnsupported implements Exception {
  BgmUnsupported(this.reason);
  final String reason;
  @override
  String toString() => reason;
}

/// AAC 采样率下标 → Hz（ISO 14496-3 表）。
const List<int> aacSampleRates = [
  96000,
  88200,
  64000,
  48000,
  44100,
  32000,
  24000,
  22050,
  16000,
  12000,
  11025,
  8000,
  7350,
];

/// 一条已加载的 BGM/配音轨：整轨 AAC 帧常驻内存循环取用。
/// 每帧恒 1024 个采样点，帧时长由采样率决定。
class BgmTrack {
  BgmTrack({
    required this.frames,
    required this.profile,
    required this.sampleRateIndex,
    required this.channels,
  }) {
    if (frames.isEmpty) {
      throw BgmUnsupported(S.tr('配乐文件里没有可用的 AAC 音频帧'));
    }
    if (sampleRateIndex < 0 || sampleRateIndex >= aacSampleRates.length) {
      throw BgmUnsupported(S.tr('配乐文件采样率不受支持'));
    }
  }

  final List<AacFrame> frames;
  final int profile;
  final int sampleRateIndex;
  final int channels;

  int get sampleRate => aacSampleRates[sampleRateIndex];

  /// 每帧时长（毫秒，double 精度避免长播漂移）。
  double get frameDurationMs => 1024 * 1000 / sampleRate;

  /// 整轨一遍的时长（毫秒）。
  double get durationMs => frames.length * frameDurationMs;

  /// 全局第 [globalIndex] 帧（循环取模）及其时间戳（毫秒）。
  /// 时间戳按全局帧号乘帧时长取整，长时间循环不累积漂移。
  ({int tsMs, AacFrame frame}) frameAt(int globalIndex) => (
        tsMs: (globalIndex * frameDurationMs).round(),
        frame: frames[globalIndex % frames.length],
      );
}

/// BGM 播放游标：按条目时间轴推进，吐出到期帧。
/// 与画面帧交织时，调用方在发每个画面帧前先 [advanceTo]
/// 到该画面时间戳，保证音画时间戳单调交错。
class BgmCursor {
  BgmCursor(this.track);
  final BgmTrack track;
  int _nextGlobalIndex = 0;

  /// 下一帧的时间戳（毫秒）。
  int get nextTsMs => track.frameAt(_nextGlobalIndex).tsMs;

  /// 吐出所有时间戳 < [toMs] 的帧（循环 BGM 直到覆盖到 toMs）。
  /// [toMs] 不前进时返回空，不回退、不重复。
  List<({int tsMs, AacFrame frame})> advanceTo(int toMs) {
    final out = <({int tsMs, AacFrame frame})>[];
    while (nextTsMs < toMs) {
      out.add(track.frameAt(_nextGlobalIndex));
      _nextGlobalIndex++;
    }
    return out;
  }

  /// 收尾：把 BGM 铺满到 [endMs]（含恰好落在 endMs 的帧不发，
  /// 与 advanceTo 同一语义，条目结束即停）。
  List<({int tsMs, AacFrame frame})> finish(int endMs) => advanceTo(endMs);
}

/// 从本地文件加载 BGM/配音轨。支持：
/// - `.aac` / `.adts`：裸 ADTS 流；
/// - `.m4a` / `.mp4` / `.mov`：抽其中的 AAC 音轨（有画面轨
///   也只取声音，适合拿自己录的视频当配音源）。
/// 其他格式抛 [BgmUnsupported] 如实说明，不假装能转码。
Future<BgmTrack> loadBgmTrack(String path) async {
  final file = File(path);
  if (!await file.exists()) {
    throw BgmUnsupported(S.tr('配乐文件不存在：{p}', {'p': path}));
  }
  final length = await file.length();
  if (length > 128 * 1024 * 1024) {
    throw BgmUnsupported(S.tr('配乐文件超过 128MB，暂不支持这么大的文件'));
  }
  final bytes = await file.readAsBytes();
  return parseBgmTrackBytes(bytes, path: path);
}

/// [loadBgmTrack] 的纯字节版（便于单测）。
BgmTrack parseBgmTrackBytes(Uint8List bytes, {required String path}) {
  final lower = path.toLowerCase();
  if (lower.endsWith('.aac') || lower.endsWith('.adts')) {
    final frames = AdtsParser()
        .feed(bytes)
        // 复制帧数据，释放整文件缓冲
        .map((f) => AacFrame(
              data: Uint8List.fromList(f.data),
              profile: f.profile,
              sampleRateIndex: f.sampleRateIndex,
              channels: f.channels,
            ))
        .toList();
    return _uniformTrack(frames);
  }
  if (lower.endsWith('.m4a') ||
      lower.endsWith('.mp4') ||
      lower.endsWith('.mov')) {
    final Mp4Info info;
    try {
      info = parseMp4(bytes);
    } on Mp4Unsupported catch (e) {
      throw BgmUnsupported(e.reason);
    }
    if (!info.hasAudio) {
      throw BgmUnsupported(S.tr('这个文件里没有 AAC 音轨，无法作配乐/配音'));
    }
    final frames = info.samples
        .where((s) => !s.isVideo)
        .map((s) => AacFrame(
              data: Uint8List.fromList(
                  Uint8List.sublistView(bytes, s.offset, s.offset + s.size)),
              profile: info.audioProfile,
              sampleRateIndex: info.audioSampleRateIndex,
              channels: info.audioChannels,
            ))
        .toList();
    return _uniformTrack(frames);
  }
  throw BgmUnsupported(S.tr('配乐/配音目前支持 AAC 文件（.aac/.m4a），这个格式需要转码，'
      '请先转成 .m4a 再选'));
}

/// 校验整轨配置一致：中途采样率/声道变化会让循环时间轴与
/// FLV sequence header 失效，如实拒绝而不是播出变速怪声。
BgmTrack _uniformTrack(List<AacFrame> frames) {
  if (frames.isEmpty) {
    throw BgmUnsupported(S.tr('配乐文件里没有可用的 AAC 音频帧'));
  }
  final first = frames.first;
  for (final f in frames) {
    if (f.profile != first.profile ||
        f.sampleRateIndex != first.sampleRateIndex ||
        f.channels != first.channels) {
      throw BgmUnsupported(S.tr('配乐文件音频参数中途变化（采样率/声道不一致），暂不支持'));
    }
  }
  return BgmTrack(
    frames: frames,
    profile: first.profile,
    sampleRateIndex: first.sampleRateIndex,
    channels: first.channels,
  );
}
