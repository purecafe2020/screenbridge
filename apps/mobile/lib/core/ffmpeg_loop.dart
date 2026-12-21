import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// ffmpeg 循环推流（2026-12-21 东培服务器脚本原理落地）：
/// 脚本 = 文件夹里 mp4 逐个 `ffmpeg -re -i 文件 [-i 水印
/// -filter_complex overlay=W-w-5:5 -c:v libx264] -c:a aac
/// -f flv rtmp://…` 无人循环。本 App 已有播单引擎+RTMP
/// fan-out，缺的是文件夹整批、水印叠加、非 H.264 转码与
/// 大文件——这三件 remux 管线做不了，必须真 ffmpeg。
///
/// 不内置 ffmpeg（包体精简原则）：桌面版自动探测本机
/// ffmpeg（exe 同目录优先，其次 PATH），有才启用转码/水印
/// 路径，没有如实回落 remux 并记日志。ffmpeg 输出 FLV 到
/// stdout 管道，App 解析 tag 后走现有 fan-out——推流码
/// 不进进程参数（任务管理器看不到），多通道/重连照常。

const loopFolderExtensions = {
  'mp4', 'mov', 'm4v', 'mkv', 'webm', 'avi', 'flv', 'ts',
};

bool isLoopFolderVideo(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0) return false;
  return loopFolderExtensions.contains(path.substring(dot + 1).toLowerCase());
}

/// 自然排序比较（纯函数）：ep2 在 ep10 前，大小写不敏感。
int naturalCompare(String a, String b) {
  final la = a.toLowerCase(), lb = b.toLowerCase();
  var i = 0, j = 0;
  while (i < la.length && j < lb.length) {
    final ca = la.codeUnitAt(i), cb = lb.codeUnitAt(j);
    final da = ca >= 0x30 && ca <= 0x39, db = cb >= 0x30 && cb <= 0x39;
    if (da && db) {
      var ea = i, eb = j;
      while (ea < la.length && la.codeUnitAt(ea) >= 0x30 && la.codeUnitAt(ea) <= 0x39) {
        ea++;
      }
      while (eb < lb.length && lb.codeUnitAt(eb) >= 0x30 && lb.codeUnitAt(eb) <= 0x39) {
        eb++;
      }
      final na = int.parse(la.substring(i, ea));
      final nb = int.parse(lb.substring(j, eb));
      if (na != nb) return na.compareTo(nb);
      i = ea;
      j = eb;
    } else {
      if (ca != cb) return ca.compareTo(cb);
      i++;
      j++;
    }
  }
  return (la.length - i).compareTo(lb.length - j);
}

/// 文件夹扫描结果过滤+排序（纯函数）：只留视频扩展名，
/// 按文件名自然序（脚本 ls 顺序的可用版）。
List<String> loopFolderVideoPaths(Iterable<String> paths) {
  final list = paths.where(isLoopFolderVideo).toList();
  list.sort((a, b) {
    final na = a.split(RegExp(r'[/\\]')).last;
    final nb = b.split(RegExp(r'[/\\]')).last;
    final c = naturalCompare(na, nb);
    return c != 0 ? c : a.compareTo(b);
  });
  return list;
}

/// ffmpeg 参数（纯函数）。-re 按原速读（循环推流的节流
/// 本体）；水印/转码走 libx264，水印叠右上角（脚本同款
/// overlay=W-w-5:5，shortest=1 防 loop 水印图无限推）；
/// 否则视频 copy。输出 FLV 到管道。
List<String> buildFfmpegLoopArgs({
  required String input,
  String watermarkPath = '',
  bool transcode = false,
}) {
  final args = <String>[
    '-hide_banner', '-loglevel', 'error',
    '-re', '-i', input,
  ];
  if (watermarkPath.isNotEmpty) {
    args.addAll([
      '-loop', '1', '-i', watermarkPath,
      '-filter_complex', '[0:v][1:v]overlay=W-w-5:5:shortest=1[v]',
      '-map', '[v]', '-map', '0:a?',
      '-c:v', 'libx264', '-preset', 'veryfast',
      '-pix_fmt', 'yuv420p', '-g', '60',
    ]);
  } else if (transcode) {
    args.addAll([
      '-map', '0:v:0', '-map', '0:a?',
      '-c:v', 'libx264', '-preset', 'veryfast',
      '-pix_fmt', 'yuv420p', '-g', '60',
    ]);
  } else {
    args.addAll(['-map', '0:v:0', '-map', '0:a?', '-c:v', 'copy']);
  }
  args.addAll([
    '-c:a', 'aac', '-b:a', '192k',
    '-f', 'flv', 'pipe:1',
  ]);
  return args;
}

class FlvTag {
  const FlvTag(this.type, this.tsMs, this.payload);
  final int type; // 8 audio, 9 video, 18 script
  final int tsMs;
  final Uint8List payload;
}

/// FLV 流增量解析（纯逻辑）：管道分块任意切分都能拼回
/// 完整 tag。头 9 字节 + PreviousTagSize 链。
class FlvStreamParser {
  final _buf = BytesBuilder();
  bool _headerDone = false;

  List<FlvTag> feed(List<int> chunk) {
    _buf.add(chunk);
    var bytes = _buf.takeBytes();
    final tags = <FlvTag>[];
    var off = 0;
    if (!_headerDone) {
      if (bytes.length < 13) {
        _buf.add(bytes);
        return tags;
      }
      // 'FLV' + version + flags + headerSize(9) + prevSize0(4)
      _headerDone = true;
      off = 13;
    }
    while (true) {
      if (bytes.length - off < 11) break;
      final type = bytes[off] & 0x1F;
      final size =
          (bytes[off + 1] << 16) | (bytes[off + 2] << 8) | bytes[off + 3];
      final ts = (bytes[off + 7] << 24) |
          (bytes[off + 4] << 16) |
          (bytes[off + 5] << 8) |
          bytes[off + 6];
      final total = 11 + size + 4;
      if (bytes.length - off < total) break;
      tags.add(FlvTag(
        type,
        ts,
        Uint8List.sublistView(bytes, off + 11, off + 11 + size),
      ));
      off += total;
    }
    if (off < bytes.length) {
      _buf.add(Uint8List.sublistView(bytes, off));
    }
    return tags;
  }
}

String? _ffmpegCache;
bool _ffmpegProbed = false;

/// 探测本机 ffmpeg（桌面版）：exe 同目录 > PATH。
/// 找不到返回 null（调用方如实回落，不假装转码）。
Future<String?> findFfmpeg() async {
  if (_ffmpegProbed) return _ffmpegCache;
  _ffmpegProbed = true;
  if (!(Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
    return null;
  }
  final exeName = Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';
  final beside =
      '${File(Platform.resolvedExecutable).parent.path}${Platform.pathSeparator}$exeName';
  for (final candidate in [beside, exeName]) {
    try {
      final r = await Process.run(candidate, ['-version'])
          .timeout(const Duration(seconds: 5));
      if (r.exitCode == 0) {
        _ffmpegCache = candidate;
        return candidate;
      }
    } catch (_) {}
  }
  return null;
}

/// 跑一条 ffmpeg 推流条目：FLV tag 逐个交给回调（视频/
/// 音频分开），取消时杀进程。非零退出抛带 stderr 尾巴的
/// 异常，引擎记日志跳过下一条（无人值守不卡死）。
Future<void> runFfmpegLoopItem({
  required String ffmpeg,
  required String input,
  String watermarkPath = '',
  bool transcode = false,
  required void Function(int tsMs, Uint8List payload) emitVideo,
  required void Function(int tsMs, Uint8List payload) emitAudio,
  required bool Function() isCancelled,
}) async {
  final proc = await Process.start(
    ffmpeg,
    buildFfmpegLoopArgs(
      input: input,
      watermarkPath: watermarkPath,
      transcode: transcode,
    ),
  );
  final parser = FlvStreamParser();
  final stderrTail = StringBuffer();
  final stderrSub = proc.stderr.listen((chunk) {
    stderrTail.write(String.fromCharCodes(chunk));
    if (stderrTail.length > 2000) {
      final s = stderrTail.toString();
      stderrTail.clear();
      stderrTail.write(s.substring(s.length - 1000));
    }
  });
  Object? emitError;
  final stdoutDone = proc.stdout.listen((chunk) {
    if (emitError != null) return;
    try {
      for (final tag in parser.feed(chunk)) {
        if (tag.type == 9) {
          emitVideo(tag.tsMs, tag.payload);
        } else if (tag.type == 8) {
          emitAudio(tag.tsMs, tag.payload);
        }
      }
    } catch (e) {
      emitError = e;
      proc.kill();
    }
  }).asFuture<void>();
  final cancelTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
    if (isCancelled()) proc.kill();
  });
  try {
    final code = await proc.exitCode;
    await stdoutDone;
    if (emitError != null) throw emitError!;
    if (isCancelled()) return;
    if (code != 0) {
      final tail = stderrTail.toString().trim();
      throw Exception(
          'ffmpeg 退出码 $code${tail.isEmpty ? '' : '：${tail.split('\n').last}'}');
    }
  } finally {
    cancelTimer.cancel();
    await stderrSub.cancel();
  }
}
