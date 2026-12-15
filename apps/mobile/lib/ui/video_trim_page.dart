import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';

import '../core/l10n.dart';
import '../core/video_trim.dart';

/// 剪辑成品：新视频路径 + 封面帧（可空，分享时作缩略图）。
class TrimmedVideo {
  const TrimmedVideo(this.path, this.coverBytes);
  final String path;
  final Uint8List? coverBytes;
}

/// 视频剪辑页（v0.16）：首尾剪辑（无重编码）+ 封面帧选择。
/// 播放预览走 media_kit；导出走原生 MediaBridge（见 core/video_trim.dart）。
class VideoTrimPage extends StatefulWidget {
  const VideoTrimPage({super.key, required this.path, this.startSec = 0});

  final String path;

  /// 剪辑起始点（秒）：从当前播放点截取时传入。
  final double startSec;

  static Future<TrimmedVideo?> show(BuildContext context, String path,
      {double startSec = 0}) {
    return Navigator.of(context).push<TrimmedVideo>(
      MaterialPageRoute(
          builder: (_) => VideoTrimPage(path: path, startSec: startSec)),
    );
  }

  @override
  State<VideoTrimPage> createState() => _VideoTrimPageState();
}

class _VideoTrimPageState extends State<VideoTrimPage> {
  late final Player _player;
  late final VideoController _controller;
  final List<StreamSubscription<dynamic>> _subs = [];

  int _totalMs = 0;
  int _posMs = 0;
  bool _playing = false;
  late double _startSec = widget.startSec;
  double _endSec = 0;
  bool _previewing = false;
  bool _busy = false;
  Uint8List? _coverBytes;

  @override
  void initState() {
    super.initState();
    _player = Player();
    _controller = VideoController(_player);
    _subs.add(_player.stream.duration.listen((d) {
      if (!mounted || d.inMilliseconds <= 0) return;
      setState(() {
        _totalMs = d.inMilliseconds;
        if (_endSec == 0) _endSec = _totalMs / 1000;
      });
    }));
    _subs.add(_player.stream.position.listen((p) {
      if (!mounted) return;
      setState(() => _posMs = p.inMilliseconds);
      if (_previewing && _posMs >= _endSec * 1000) {
        _player.pause();
        _previewing = false;
      }
    }));
    _subs.add(_player.stream.playing.listen((v) {
      if (mounted) setState(() => _playing = v);
    }));
    _player.open(Media(widget.path));
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _player.dispose();
    super.dispose();
  }

  TrimRange get _range => clampTrimRange(
        totalMs: _totalMs,
        startMs: (_startSec * 1000).round(),
        endMs: _endSec >= _totalMs / 1000 ? null : (_endSec * 1000).round(),
      );

  Future<void> _previewSelection() async {
    await _player.seek(Duration(milliseconds: _range.startMs));
    await _player.play();
    setState(() => _previewing = true);
  }

  Future<void> _captureCover() async {
    final shot = await _player.screenshot(format: 'image/png');
    if (shot == null || !mounted) return;
    setState(() => _coverBytes = shot);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(S.tr('已把当前画面设为封面'))),
    );
  }

  Future<void> _export() async {
    setState(() => _busy = true);
    try {
      final dir = await getTemporaryDirectory();
      final dst =
          '${dir.path}${Platform.pathSeparator}trimmed_${DateTime.now().millisecondsSinceEpoch}.mp4';
      await VideoTrimmer.trim(srcPath: widget.path, dstPath: dst, range: _range);
      if (!mounted) return;
      Navigator.of(context).pop(TrimmedVideo(dst, _coverBytes));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(S.tr('剪辑失败：{e}', {'e': '$e'}))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final totalSec = _totalMs / 1000;
    final range = _range;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(S.tr('剪辑视频')),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton(
              onPressed: _busy || _totalMs == 0 ? null : _export,
              child: Text(S.tr('导出')),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: Center(
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: Video(controller: _controller, controls: null),
              ),
            ),
          ),
          if (_busy)
            const Padding(
              padding: EdgeInsets.all(12),
              child: CircularProgressIndicator(color: Colors.white),
            ),
          Container(
            color: Colors.grey.shade900,
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    IconButton(
                      onPressed: () =>
                          _playing ? _player.pause() : _player.play(),
                      icon: Icon(
                        _playing ? Icons.pause_circle : Icons.play_circle,
                        color: Colors.white,
                        size: 34,
                      ),
                    ),
                    Text(
                      '${formatClipTime(_posMs)} / ${formatClipTime(_totalMs)}',
                      style: const TextStyle(color: Colors.white70),
                    ),
                    const Spacer(),
                    if (_coverBytes != null)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: Image.memory(_coverBytes!,
                              width: 44, height: 28, fit: BoxFit.cover),
                        ),
                      ),
                    OutlinedButton(
                      onPressed: _captureCover,
                      child: Text(S.tr('设为封面'),
                          style: const TextStyle(color: Colors.white)),
                    ),
                  ],
                ),
                if (totalSec > 0) ...[
                  RangeSlider(
                    values: RangeValues(
                      _startSec.clamp(0, totalSec),
                      _endSec.clamp(0, totalSec),
                    ),
                    min: 0,
                    max: totalSec,
                    divisions: _totalMs ~/ 100 + 1,
                    labels: RangeLabels(
                      formatClipTime((_startSec * 1000).round()),
                      formatClipTime((_endSec * 1000).round()),
                    ),
                    onChanged: (v) {
                      final r = clampTrimRange(
                        totalMs: _totalMs,
                        startMs: (v.start * 1000).round(),
                        endMs: (v.end * 1000).round(),
                      );
                      setState(() {
                        _startSec = r.startMs / 1000;
                        _endSec = (r.endMs ?? _totalMs) / 1000;
                      });
                    },
                  ),
                  Row(
                    children: [
                      Text(
                        S.tr('选段 {a} - {b}（{c}）', {
                          'a': formatClipTime(range.startMs),
                          'b': formatClipTime(range.endMs ?? _totalMs),
                          'c': formatClipTime(range.durationMs(_totalMs)),
                        }),
                        style: const TextStyle(color: Colors.white),
                      ),
                      const Spacer(),
                      OutlinedButton(
                        onPressed: _previewSelection,
                        child: Text(S.tr('预览选段'),
                            style: const TextStyle(color: Colors.white)),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 6),
                Text(
                  S.tr('无重编码剪辑：切点按关键帧对齐，实际起点可能比所选时间略早 1~2 秒；TS 录像导出时自动转成 MP4。'),
                  style: const TextStyle(color: Colors.white54, fontSize: 12),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
