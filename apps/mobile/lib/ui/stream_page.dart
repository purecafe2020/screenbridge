import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:http/http.dart' as http;
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';

import '../core/disclaimer.dart';
import '../core/hls_recorder.dart';
import '../core/stream_player.dart';
import 'fullscreen_viewer.dart';

/// 源流：内嵌开源播放器真正播放 IPTV/HLS，看着画面决定截图还是录像。
class StreamPage extends StatefulWidget {
  const StreamPage({super.key});

  @override
  State<StreamPage> createState() => _StreamPageState();
}

class _StreamPageState extends State<StreamPage> {
  final TextEditingController _urlCtrl = TextEditingController();
  StreamPlayer? _player;
  VideoController? _controller;
  HlsRecorder? _recorder;

  List<StreamChannel> _channels = const [];
  StreamChannel? _selected;
  StreamSegmentStats? _stats;
  String _status = '';
  bool _parsing = false;
  bool _playing = false; // 已打开频道、有画面可截图
  bool _isPlaying = false; // 播放器当前是否在播放（决定播放/暂停图标）
  bool _recording = false;

  // 结果预览：截图字节（已打水印）或录像首帧
  Uint8List? _previewBytes;
  String? _resultPath;
  bool _previewIsVideo = false;

  @override
  void initState() {
    super.initState();
    _initPlayer();
    _showHelpIfFirstTime();
  }

  void _initPlayer() {
    final p = StreamPlayer();
    setState(() {
      _player = p;
      _controller = VideoController(p.player);
    });
  }

  @override
  void dispose() {
    _recorder?.stop();
    _player?.dispose();
    _urlCtrl.dispose();
    super.dispose();
  }

  Future<void> _showHelpIfFirstTime() async {
    await Future<void>.delayed(const Duration(milliseconds: 300));
    if (!mounted) return;
    _showHelp();
  }

  void _showHelp() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('先拿到你自己的 M3U 地址'),
        content: const SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('1. 如果你用 TiviMate / Televizo', style: TextStyle(fontWeight: FontWeight.bold)),
              SizedBox(height: 4),
              Text('电视上：设置 → 播放列表 → 你的播放列表，里面那个 http:// 开头的链接就是。\n'),
              Text('2. 如果是自己推的流', style: TextStyle(fontWeight: FontWeight.bold)),
              SizedBox(height: 4),
              Text('OBS / 推流软件里配置的 rtmp 或 hls 地址。\n'),
              Text(
                '只播你自己的流。已加密（AES-128）的流不支持。'
                '截图、录像仅用于你有权保存的内容。',
                style: TextStyle(fontSize: 12),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('明白了')),
        ],
      ),
    );
  }

  Future<void> _parse() async {
    final url = _urlCtrl.text.trim();
    if (!url.startsWith('http')) {
      _toast('请输入 http:// 或 https:// 开头的 M3U 地址');
      return;
    }
    setState(() {
      _parsing = true;
      _status = '正在读取播放列表…';
      _channels = const [];
      _selected = null;
      _playing = false;
      _isPlaying = false;
      _previewBytes = null;
      _resultPath = null;
      _previewIsVideo = false;
      _stats = null;
    });
    try {
      final res = await httpGet(url);
      final channels = parseM3u(res, url);
      if (!mounted) return;
      setState(() {
        _channels = channels;
        _parsing = false;
        _status = channels.isEmpty ? '没解析出频道，检查地址是否正确' : '共 ${channels.length} 个频道，点一个开始播放';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _parsing = false;
        _status = '读取失败：$e';
      });
    }
  }

  /// 点频道：让播放器真正播放这个流，画面显示在播放区。
  Future<void> _selectChannel(StreamChannel c) async {
    if (_recording) {
      _toast('录制中请先停止');
      return;
    }
    final player = _player;
    if (player == null) return;
    final url = c.url.isEmpty ? _urlCtrl.text.trim() : c.url;
    setState(() {
      _selected = c;
      _previewBytes = null;
      _resultPath = null;
      _previewIsVideo = false;
      _stats = null;
      _status = '正在连接「${c.name}」…';
    });
    try {
      await player.open(url);
      await player.play();
      if (!mounted) return;
      setState(() {
        _playing = true;
        _isPlaying = true;
        _status = '正在播放「${c.name}」— 用画面下方按钮暂停 / 截图 / 录像';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _playing = false;
        _status = '播放失败：$e（地址失效或格式不支持时会出现）';
      });
    }
  }

  /// 播放 / 暂停切换。暂停时仍可截图（定格画面更容易截到想要的帧）。
  Future<void> _togglePlayPause() async {
    final player = _player;
    if (player == null || !_playing) return;
    try {
      if (_isPlaying) {
        await player.pause();
      } else {
        await player.play();
      }
      if (mounted) setState(() => _isPlaying = !_isPlaying);
    } catch (e) {
      _toast('播放控制失败：$e');
    }
  }

  /// 截图：从当前播放画面抓一帧 → 打水印 → 存相册 + 预览。
  Future<void> _saveScreenshot() async {
    final player = _player;
    if (player == null || !_playing) {
      _toast('先点一个频道，等画面播出来再截图');
      return;
    }
    _toast('正在截取当前画面…');
    try {
      final raw = await player.screenshot();
      if (raw == null) {
        _toast('这一帧还没准备好，稍等一秒再试');
        return;
      }
      final marked = await applyLightWatermark(raw);
      if (!await Gal.hasAccess()) await Gal.requestAccess();
      final out = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}'
        'sb_stream_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await out.writeAsBytes(marked);
      await Gal.putImage(out.path, album: 'ScreenBridge');
      if (!mounted) return;
      setState(() {
        _previewBytes = marked;
        _previewIsVideo = false;
        _resultPath = out.path;
      });
      _toast('截图（含浅水印）已存到相册 ScreenBridge');
    } catch (e) {
      _toast('截图失败：$e');
    }
  }

  Future<void> _startRecording() async {
    final channel = _selected;
    if (channel == null) {
      _toast('先点一个频道');
      return;
    }
    if (_recording) return;
    final url = channel.url.isEmpty ? _urlCtrl.text.trim() : channel.url;
    final recorder = HlsRecorder();
    _recorder = recorder;
    setState(() {
      _recording = true;
      _status = '正在录制「${channel.name}」…';
      _stats = null;
      _resultPath = null;
    });
    try {
      final file = await recorder.start(url, onProgress: (s) {
        if (!mounted) return;
        setState(() => _stats = s);
      });
      if (!mounted) return;
      setState(() {
        _status = '录制完成，共 ${(_stats?.bytes ?? 0) ~/ 1024} KB';
        _resultPath = file.path;
        _previewIsVideo = true;
      });
      await _saveToGallery(file);
    } on StreamSourceException catch (e) {
      if (!mounted) return;
      setState(() => _status = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _status = '录制失败：$e');
    } finally {
      if (mounted) setState(() => _recording = false);
    }
  }

  Future<void> _stopRecording() async {
    await _recorder?.stop();
    if (mounted) setState(() => _status = '正在收尾…');
  }

  Future<void> _saveToGallery(File file) async {
    try {
      if (!await Gal.hasAccess()) await Gal.requestAccess();
      await Gal.putVideo(file.path, album: 'ScreenBridge');
      if (mounted) _toast('录像已保存到相册 ScreenBridge');
    } catch (_) {
      final dir = await getApplicationDocumentsDirectory();
      final copy = await file.copy('${dir.path}/stream_${DateTime.now().millisecondsSinceEpoch}.ts');
      if (mounted) {
        setState(() => _resultPath = copy.path);
        _toast('相册不支持 .ts，已保存到应用目录');
      }
    }
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  // -------------------------------------------------------------------------
  // UI
  // -------------------------------------------------------------------------

  Widget _buildPlayerCard() {
    final controller = _controller;
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        alignment: Alignment.bottomCenter,
        children: [
          // 画面本体
          Container(
            height: 220,
            color: Colors.black,
            child: controller == null
                ? const Center(child: CircularProgressIndicator())
                : _playing
                    ? Video(controller: controller, controls: null, fit: BoxFit.contain)
                    : Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.live_tv, size: 48, color: Theme.of(context).disabledColor),
                            const SizedBox(height: 8),
                            Text(
                              '点下方频道，画面会在这里播放',
                              style: TextStyle(color: Theme.of(context).disabledColor),
                            ),
                          ],
                        ),
                      ),
          ),
          // 暂停角标
          if (_playing && !_isPlaying)
            Positioned(
              top: 8,
              right: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Text('已暂停', style: TextStyle(color: Colors.white, fontSize: 12)),
              ),
            ),
          // 画面内控制条：播放/暂停 + 截图 + 录像，都集中在一处
          if (_playing)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                color: Colors.black.withValues(alpha: 0.55),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: _isPlaying ? '暂停' : '播放',
                      onPressed: _togglePlayPause,
                      icon: Icon(
                        _isPlaying ? Icons.pause_circle_filled : Icons.play_circle_filled,
                        color: Colors.white,
                        size: 28,
                      ),
                    ),
                    const SizedBox(width: 2),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _saveScreenshot,
                        icon: const Icon(Icons.photo_camera_outlined, size: 18),
                        label: const Text('截图'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _recording
                          ? OutlinedButton.icon(
                              onPressed: _stopRecording,
                              icon: const Icon(Icons.stop_circle_outlined, size: 18),
                              label: const Text('停止'),
                            )
                          : OutlinedButton.icon(
                              onPressed: _startRecording,
                              icon: const Icon(Icons.videocam_outlined, size: 18),
                              label: const Text('录像'),
                            ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 最近一次截图/录像的结果预览 + 分享。
  Widget _buildResultCard() {
    final path = _resultPath;
    if (path == null) return const SizedBox.shrink();
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
            child: Text(
              _previewIsVideo ? '最近一次录像' : '最近一次截图（含浅水印）',
              style: Theme.of(context).textTheme.labelLarge,
            ),
          ),
          if (_previewBytes != null)
            GestureDetector(
              onTap: () => FullscreenViewer.show(
                context,
                _previewBytes!,
                title: _previewIsVideo ? '录像画面' : '截图',
              ),
              child: Image.memory(_previewBytes!, fit: BoxFit.contain, height: 150),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
            child: OutlinedButton.icon(
              onPressed: () => shareLocalFile(context, path),
              icon: const Icon(Icons.share_outlined),
              label: Text(_previewIsVideo ? '分享录像' : '分享截图'),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('源流播放 · 截图 / 录像'),
        actions: [
          IconButton(
            tooltip: '怎么拿地址',
            onPressed: _showHelp,
            icon: const Icon(Icons.help_outline),
          ),
        ],
      ),
      // 整页可滚动：截图/录像结果出现后，往下滚就能看到分享按钮和频道列表
      body: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              child: Column(
                children: [
                  TextField(
                    controller: _urlCtrl,
                    decoration: const InputDecoration(
                      labelText: '你的 M3U 地址',
                      hintText: 'http://.../playlist.m3u8',
                      prefixIcon: Icon(Icons.link),
                    ),
                  ),
                  const SizedBox(height: 8),
                  FilledButton.icon(
                    onPressed: _parsing ? null : _parse,
                    icon: const Icon(Icons.list_alt),
                    label: Text(_parsing ? '读取中…' : '解析频道'),
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(44)),
                  ),
                  if (_status.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Text(_status, style: Theme.of(context).textTheme.bodySmall),
                    ),
                  if (_stats != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        '${_stats!.segments} 段 · ${(_stats!.bytes / 1024).toStringAsFixed(0)} KB',
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                    ),
                ],
              ),
            ),
            _buildPlayerCard(),
            _buildResultCard(),
            // 频道列表：shrinkWrap + 禁滚动，避免和外层 SingleChildScrollView 抢手势
            if (_channels.isEmpty)
              Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  '填入地址并点「解析频道」，\n频道会显示在这里。',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              )
            else
              ListView.separated(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: _channels.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (_, i) {
                  final c = _channels[i];
                  final active = _selected == c;
                  return ListTile(
                    leading: Icon(
                      active ? Icons.radio_button_checked : Icons.live_tv,
                      color: active ? Theme.of(context).colorScheme.primary : null,
                    ),
                    title: Text(c.name),
                    subtitle: c.group.isEmpty
                        ? const Text('点一下播放，再用画面里的按钮控制')
                        : Text(c.group),
                    onTap: _recording ? null : () => _selectChannel(c),
                  );
                },
              ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

Future<String> httpGet(String url) async {
  final res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 15));
  if (res.statusCode != 200) {
    throw StreamSourceException('HTTP ${res.statusCode}');
  }
  return res.body;
}
