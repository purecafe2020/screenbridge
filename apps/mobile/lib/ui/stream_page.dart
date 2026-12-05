import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../core/adb_bridge.dart';
import '../core/disclaimer.dart';
import '../core/hls_recorder.dart';
import '../core/stream_frame.dart';
import 'fullscreen_viewer.dart';

/// 源流录制：用用户自己的 M3U 地址直接录 TS 流，不经过屏幕。
class StreamPage extends StatefulWidget {
  const StreamPage({super.key});

  @override
  State<StreamPage> createState() => _StreamPageState();
}

class _StreamPageState extends State<StreamPage> {
  final TextEditingController _urlCtrl = TextEditingController();
  HlsRecorder? _recorder;

  List<StreamChannel> _channels = const [];
  StreamChannel? _selected;
  StreamSegmentStats? _stats;
  String _status = '';
  bool _parsing = false;
  bool _recording = false;
  bool _loadingPreview = false;

  // 常驻预览区状态
  Uint8List? _previewBytes; // 当前显示的画面：第一帧或录像缩略图
  String? _resultPath; // 录像结果路径
  bool _previewIsVideo = false; // 预览是否来自录像

  @override
  void initState() {
    super.initState();
    _showHelpIfFirstTime();
  }

  @override
  void dispose() {
    _recorder?.stop();
    _urlCtrl.dispose();
    super.dispose();
  }

  Future<void> _showHelpIfFirstTime() async {
    // 首次进入直接展开帮助，用户是小白，不能只给一个输入框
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
                '注意：只录你有版权或已获授权的内容。'
                '已加密（AES-128）和 fMP4 分段的流当前版本不支持。',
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
        _status = channels.isEmpty ? '没解析出频道，检查地址是否正确' : '共 ${channels.length} 个频道，点一个看画面';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _parsing = false;
        _status = '读取失败：$e';
      });
    }
  }

  /// 选中频道：自动取第一帧显示到常驻预览区。
  Future<void> _selectChannel(StreamChannel c) async {
    if (_recording) {
      _toast('录制中请先停止');
      return;
    }
    setState(() {
      _selected = c;
      _previewBytes = null;
      _resultPath = null;
      _previewIsVideo = false;
      _stats = null;
      _loadingPreview = true;
      _status = '正在取「${c.name}」的画面…';
    });

    try {
      final url = c.url.isEmpty ? _urlCtrl.text.trim() : c.url;
      final path = await StreamFrameGrabber.capture(url);
      final marked = await applyLightWatermark(await File(path).readAsBytes());
      if (!mounted) return;
      setState(() {
        _previewBytes = marked;
        _loadingPreview = false;
        _status = '已显示「${c.name}」的画面（取最近分段的第一帧）';
      });
    } on StreamSourceException catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingPreview = false;
        _status = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingPreview = false;
        _status = '取画面失败：$e';
      });
    }
  }

  /// 截图：把当前预览画面保存到相册。
  Future<void> _saveScreenshot() async {
    if (_previewBytes == null) {
      // 区分两种情况：还没选频道 / 选了但画面没取到（加密、过期、格式不支持）
      if (_selected == null) {
        _toast('先点一个频道，画面会显示在这里');
      } else {
        _toast('画面还没取到，换个频道试试；加密或过期的流可能取不到');
      }
      return;
    }
    try {
      if (!await Gal.hasAccess()) await Gal.requestAccess();
      final out = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}'
        'sb_stream_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await out.writeAsBytes(_previewBytes!);
      await Gal.putImage(out.path, album: 'ScreenBridge');
      _toast('截图已保存到相册 ScreenBridge');
    } catch (e) {
      _toast('保存截图失败：$e');
    }
  }

  Future<void> _startRecording() async {
    final channel = _selected;
    if (channel == null) {
      _toast('先点一个频道');
      return;
    }
    if (_recording) {
      _toast('已经在录制中');
      return;
    }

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
      // 读录像首帧做预览缩略图（复用本地视频解码，不增加体积）
      Uint8List? thumb;
      try {
        final thumbPath = await AdbBridge().decodeVideoFrame(file.path);
        thumb = await File(thumbPath).readAsBytes();
      } catch (_) {}
      setState(() {
        _status = '录制完成，共 ${(_stats?.bytes ?? 0) ~/ 1024} KB';
        _resultPath = file.path;
        if (thumb != null) {
          _previewBytes = thumb;
          _previewIsVideo = true;
        }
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
    if (!mounted) return;
    setState(() => _status = '正在收尾…');
  }

  Future<void> _saveToGallery(File file) async {
    try {
      if (!await Gal.hasAccess()) await Gal.requestAccess();
      await Gal.putVideo(file.path, album: 'ScreenBridge');
      if (mounted) _toast('录像已保存到相册 ScreenBridge');
    } catch (_) {
      // .ts 不一定被相册接受，退回到应用文档目录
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

  /// 常驻预览区：画面 + 截图/录视频按钮，录像完成后可回看/分享。
  Widget _buildPreviewCard() {
    final hasImage = _previewBytes != null;
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 190,
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: _loadingPreview
                ? const Center(child: CircularProgressIndicator())
                : hasImage
                    ? GestureDetector(
                        onTap: () => FullscreenViewer.show(
                          context,
                          _previewBytes!,
                          title: _previewIsVideo ? '录像画面' : '${_selected?.name ?? ''} 画面',
                        ),
                        child: Image.memory(
                          _previewBytes!,
                          fit: BoxFit.contain,
                          width: double.infinity,
                          height: 190,
                        ),
                      )
                    : Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(Icons.tv_off_outlined,
                                size: 40, color: Theme.of(context).disabledColor),
                            const SizedBox(height: 8),
                            Text('点下方频道，画面会显示在这里',
                                style: Theme.of(context).textTheme.bodySmall),
                          ],
                        ),
                      ),
          ),
          Padding(
            padding: const EdgeInsets.all(10),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _selected == null || _loadingPreview ? null : _saveScreenshot,
                    icon: const Icon(Icons.photo_camera_outlined),
                    label: const Text('截图'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _recording
                      ? OutlinedButton.icon(
                          onPressed: _stopRecording,
                          icon: const Icon(Icons.stop_circle_outlined),
                          label: const Text('停止录制'),
                        )
                      : OutlinedButton.icon(
                          onPressed: _selected == null ? null : _startRecording,
                          icon: const Icon(Icons.videocam_outlined),
                          label: const Text('录视频'),
                        ),
                ),
              ],
            ),
          ),
          if (_resultPath != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
              child: SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: () => shareLocalFile(context, _resultPath!),
                  icon: const Icon(Icons.share_outlined),
                  label: Text(_previewIsVideo ? '分享这段录像' : '分享录像（无缩略图，点系统播放器可看）'),
                ),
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
        title: const Text('源流录制'),
        actions: [
          IconButton(
            tooltip: '怎么拿地址',
            onPressed: _showHelp,
            icon: const Icon(Icons.help_outline),
          ),
        ],
      ),
      body: Column(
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
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _parsing ? null : _parse,
                        icon: const Icon(Icons.list_alt),
                        label: Text(_parsing ? '读取中…' : '解析频道'),
                      ),
                    ),
                  ],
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
          _buildPreviewCard(),
          Expanded(
            child: _channels.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Text(
                        '填入地址并点「解析频道」，\n频道会显示在这里。',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ),
                  )
                : ListView.separated(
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
                            ? const Text('点一下看画面，再截图或录视频')
                            : Text(c.group),
                        onTap: _recording ? null : () => _selectChannel(c),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

/// 单独包一层，方便测试时替换；这里直接用 http。
Future<String> httpGet(String url) async {
  final res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 15));
  if (res.statusCode != 200) {
    throw StreamSourceException('HTTP ${res.statusCode}');
  }
  return res.body;
}
