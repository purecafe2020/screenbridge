import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';

import '../core/adb_bridge.dart';
import '../core/hls_recorder.dart';
import '../core/license.dart';
import '../core/stream_player.dart';
import '../core/stream_resolver.dart';
import '../core/watermark.dart';
import 'about_page.dart';
import 'fullscreen_viewer.dart';
import '../core/l10n.dart';

/// 单窗口的两种状态：播放实时画面 / 查看刚存下的结果。
enum _MediaState { player, result }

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
  _MediaState _mediaState = _MediaState.player; // 单窗口当前显示态
  int _sourceIndex = 0; // 0=M3U 1=流媒体平台 2=网盘
  int _page = 0; // 频道列表当前页（每页 20 条）
  static const int _pageSize = 20;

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
    final guide = _sourceIndex == 0
        ? _guideM3u()
        : _sourceIndex == 1
            ? _guidePlatform()
            : _guideCloud();
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('怎么拿到直链')),
        content: SingleChildScrollView(child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: guide,
        )),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(S.tr('明白了'))),
        ],
      ),
    );
  }

  List<Widget> _guideM3u() => [
        Text(S.tr('1. 如果你用 TiviMate / Televizo'), style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('电视上：设置 → 播放列表 → 你的播放列表，里面那个 http:// 开头的链接就是。\n')),
        Text(S.tr('2. 如果是自己推的流'), style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('OBS / 推流软件里配置的 rtmp 或 hls 地址。\n')),
        Text(S.tr('只播你自己的流。已加密（AES-128）的流不支持。截图、录像仅用于你有权保存的内容。'),
            style: const TextStyle(fontSize: 12)),
      ];

  List<Widget> _guidePlatform() => [
        Text(S.tr('Vimeo（付费账号）'), style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('视频库 → 三点菜单 → Video file links → Play the video → Copy Link，复制官方 m3u8/MP4 直链。')),
        const SizedBox(height: 10),
        Text(S.tr('YouTube / Netflix / Disney+ 等'), style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('官方不提供直链且条款禁止下载，本工具不支持。')),
        const SizedBox(height: 10),
        Text(S.tr('只播你有权保存的内容。'), style: const TextStyle(fontSize: 12)),
      ];

  List<Widget> _guideCloud() => [
        Text(S.tr('Google Drive'), style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('公开分享文件 → 取文件 ID → 拼成 drive.google.com/uc?export=download&id=ID。非官方规则，可能失效。')),
        const SizedBox(height: 10),
        Text(S.tr('Dropbox'), style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('分享链接末尾 dl=0 改成 dl=1，保留 rlkey。')),
        const SizedBox(height: 10),
        Text(S.tr('OneDrive'), style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('公开分享后取直链；改写规则未文档化、可能失效。')),
        const SizedBox(height: 10),
        Text(S.tr('只取你有权保存的文件；分享页需先转成直链。'), style: const TextStyle(fontSize: 12)),
      ];

  Future<void> _parse() async {
    final url = _urlCtrl.text.trim();
    if (!url.startsWith('http')) {
      _toast(S.tr('请输入 http:// 或 https:// 开头的 M3U 地址'));
      return;
    }
    // 由注册表选解析器：UI 不再直接认识 parseM3u/httpGet
    final resolver = StreamResolvers.byIndex(_sourceIndex);
    setState(() {
      _parsing = true;
      _status = S.tr('正在读取播放列表…');
      _channels = const [];
      _selected = null;
      _playing = false;
      _isPlaying = false;
      _mediaState = _MediaState.player;
      _previewBytes = null;
      _resultPath = null;
      _previewIsVideo = false;
      _stats = null;
    });
    try {
      final resolved = await resolver.resolve(url);
      if (!mounted) return;
      setState(() {
        _channels = resolved.channels;
        _parsing = false;
        _page = 0;
        _status = resolved.channels.isEmpty
            ? S.tr('没解析出频道，检查地址是否正确')
            : S.tr('共 {n} 个频道，点一个开始播放', {'n': '${resolved.channels.length}'});
      });
    } on StreamSourceException catch (e) {
      if (!mounted) return;
      setState(() {
        _parsing = false;
        _status = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _parsing = false;
        _status = S.tr('读取失败：{e}', {'e': '$e'});
      });
    }
  }

  /// 点频道：让播放器真正播放这个流，画面显示在播放区。
  Future<void> _selectChannel(StreamChannel c) async {
    if (_recording) {
      _toast(S.tr('录制中请先停止'));
      return;
    }
    final player = _player;
    if (player == null) return;
    final url = c.url.isEmpty ? _urlCtrl.text.trim() : c.url;
    setState(() {
      _selected = c;
      _mediaState = _MediaState.player;
      _previewBytes = null;
      _resultPath = null;
      _previewIsVideo = false;
      _stats = null;
      _status = S.tr('正在连接「{name}」…', {'name': c.name});
    });
    try {
      await player.open(url);
      await player.play();
      if (!mounted) return;
      setState(() {
        _playing = true;
        _isPlaying = true;
        _status = S.tr('正在播放「{name}」— 用画面下方按钮暂停 / 截图 / 录像', {'name': c.name});
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _playing = false;
        _status = S.tr('播放失败：{e}（地址失效或格式不支持时会出现）', {'e': '$e'});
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
      _toast(S.tr('播放控制失败：{e}', {'e': '$e'}));
    }
  }

  /// 截图：从当前播放画面抓一帧 → 打水印 → 存相册 + 预览。
  Future<void> _saveScreenshot() async {
    final player = _player;
    if (player == null || !_playing) {
      _toast(S.tr('先点一个频道，等画面播出来再截图'));
      return;
    }
    _toast(S.tr('正在截取当前画面…'));
    try {
      final raw = await player.screenshot();
      if (raw == null) {
        _toast(S.tr('这一帧还没准备好，稍等一秒再试'));
        return;
      }
      final marked = await Watermark.apply(raw);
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
        _mediaState = _MediaState.result;
      });
      _toast(S.tr('截图（含浅水印）已存到相册 ScreenBridge'));
    } catch (e) {
      _toast(S.tr('截图失败：{e}', {'e': '$e'}));
    }
  }

  Future<void> _startRecording() async {
    final channel = _selected;
    if (channel == null) {
      _toast(S.tr('先点一个频道'));
      return;
    }
    if (_recording) return;
    final url = channel.url.isEmpty ? _urlCtrl.text.trim() : channel.url;
    final recorder = HlsRecorder();
    _recorder = recorder;
    setState(() {
      _recording = true;
      _status = S.tr('正在录制「{name}」…', {'name': channel.name});
      _stats = null;
      _resultPath = null;
    });
    try {
      final file = await recorder.start(url, onProgress: (s) {
        if (!mounted) return;
        setState(() => _stats = s);
      });
      if (!mounted) return;
      // 录像没有现成缩略图：从播放器抓当前帧作为结果态预览
      Uint8List? thumb;
      try {
        thumb = await _player?.screenshot();
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _status = S.tr('录制完成，共 {kb} KB', {'kb': '${(_stats?.bytes ?? 0) ~/ 1024}'});
        _resultPath = file.path;
        _previewIsVideo = true;
        if (thumb != null) _previewBytes = thumb;
        _mediaState = _MediaState.result;
      });
      await _saveToGallery(file);
    } on StreamSourceException catch (e) {
      if (!mounted) return;
      setState(() => _status = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _status = S.tr('录制失败：{e}', {'e': '$e'}));
    } finally {
      if (mounted) setState(() => _recording = false);
    }
  }

  Future<void> _stopRecording() async {
    await _recorder?.stop();
    if (mounted) setState(() => _status = S.tr('正在收尾…'));
  }

  Future<void> _saveToGallery(File file) async {
    try {
      if (!await Gal.hasAccess()) await Gal.requestAccess();
      await Gal.putVideo(file.path, album: 'ScreenBridge');
      if (mounted) _toast(S.tr('录像已保存到相册 ScreenBridge'));
    } catch (_) {
      final dir = await getApplicationDocumentsDirectory();
      final copy = await file.copy('${dir.path}/stream_${DateTime.now().millisecondsSinceEpoch}.ts');
      if (mounted) {
        setState(() => _resultPath = copy.path);
        _toast(S.tr('相册不支持 .ts，已保存到应用目录'));
      }
    }
  }

  /// 结果态 → 回到播放态。
  void _backToPlayer() {
    if (!mounted) return;
    setState(() => _mediaState = _MediaState.player);
  }

  /// 结果态全屏：图片用内置查看器，录像用系统播放器。
  Future<void> _fullscreenResult() async {
    final path = _resultPath;
    if (path == null) return;
    if (_previewIsVideo) {
      await AdbBridge().openExternal(path);
    } else if (_previewBytes != null) {
      if (!mounted) return;
      FullscreenViewer.show(context, _previewBytes!, title: S.tr('截图'));
    }
  }

  /// 来源切换：三种解析器都已可用，切换只影响解析器与输入提示。
  /// 来源分段按语言排优先级：中文=网盘优先，英文=流媒体平台优先。
  /// value 仍是真实 index（0/1/2），不影响解析器与功能，只换显示顺序。
  List<ButtonSegment<int>> _sourceSegments() {
    final m3u = ButtonSegment<int>(
        value: 0, label: const Text('M3U'), icon: const Icon(Icons.link));
    final platform = ButtonSegment<int>(
        value: 1,
        label: Text(S.tr('流媒体')),
        icon: const Icon(Icons.web));
    final cloud = ButtonSegment<int>(
        value: 2,
        label: Text(S.tr('网盘')),
        icon: const Icon(Icons.cloud_outlined));
    // 中文优先网盘（value 2），英文优先流媒体平台（value 1）
    return S.lang == 'zh'
        ? [m3u, cloud, platform]
        : [m3u, platform, cloud];
  }

  /// 免费版点注册版来源：弹升级引导，不切换。
  void _showUpgradeDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('注册版功能')),
        content: Text(S.tr(
          '流媒体平台与网盘解析属于注册版功能。个人免费版可正常使用直连截图/录屏与 M3U 源流。\n\n在「关于」页输入授权码即可解锁。',
        )),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(S.tr('稍后')),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const AboutPage()),
              );
            },
            child: Text(S.tr('去解锁')),
          ),
        ],
      ),
    );
  }

  void _onSourceChanged(int index) {
    if (index == _sourceIndex) return;
    // 功能闸门：平台/网盘解析需注册版
    if (License.sourceNeedsPro(index) && !License.isPro) {
      _showUpgradeDialog();
      return;
    }
    setState(() {
      _sourceIndex = index;
      _channels = const [];
      _selected = null;
      _playing = false;
      _isPlaying = false;
      _mediaState = _MediaState.player;
      _status = '';
      _page = 0;
    });
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  // -------------------------------------------------------------------------
  // UI
  // -------------------------------------------------------------------------

  /// 单窗口：播放态与结果态共用同一个画面区，互斥切换。
  Widget _buildMediaWindow() {
    final controller = _controller;
    final isResult = _mediaState == _MediaState.result;

    // 画面本体：结果态显示刚存下的图/录像首帧，否则显示实时播放
    Widget screen;
    if (isResult) {
      screen = _previewBytes != null
          ? GestureDetector(
              onTap: _fullscreenResult,
              child: Image.memory(_previewBytes!, fit: BoxFit.contain),
            )
          : Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    _previewIsVideo ? Icons.movie_outlined : Icons.image_outlined,
                    size: 48,
                    color: Theme.of(context).disabledColor,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _previewIsVideo ? S.tr('录像已保存 · 点分享发送') : S.tr('截图已保存 · 点分享发送'),
                    style: TextStyle(color: Theme.of(context).disabledColor),
                  ),
                ],
              ),
            );
    } else {
      screen = controller == null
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
                        S.tr('点下方频道，画面会在这里播放'),
                        style: TextStyle(color: Theme.of(context).disabledColor),
                      ),
                    ],
                  ),
                );
    }

    return Card(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        alignment: Alignment.bottomCenter,
        children: [
          Container(height: 220, color: Colors.black, child: screen),
          // 暂停角标（仅播放态）
          if (!isResult && _playing && !_isPlaying)
            Positioned(
              top: 8,
              right: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(S.tr('已暂停'), style: const TextStyle(color: Colors.white, fontSize: 12)),
              ),
            ),
          // 结果态控制条：全屏 / 分享 / 返回播放
          if (isResult && _resultPath != null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                color: Colors.black.withValues(alpha: 0.55),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _fullscreenResult,
                        icon: const Icon(Icons.fullscreen, size: 18, color: Colors.white),
                        label: Text(S.tr('全屏'), style: const TextStyle(color: Colors.white)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => shareLocalFile(context, _resultPath!),
                        icon: const Icon(Icons.share_outlined, size: 18, color: Colors.white),
                        label: Text(
                          _previewIsVideo ? S.tr('分享录像') : S.tr('分享截图'),
                          style: const TextStyle(color: Colors.white),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _backToPlayer,
                        icon: const Icon(Icons.play_arrow, size: 18),
                        label: Text(S.tr('返回播放')),
                      ),
                    ),
                  ],
                ),
              ),
            )
          // 播放态控制条：播放/暂停 + 截图 + 录像
          else if (!isResult && _playing)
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
                      tooltip: _isPlaying ? S.tr('暂停') : S.tr('播放'),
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
                        label: Text(S.tr('截图')),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _recording
                          ? OutlinedButton.icon(
                              onPressed: _stopRecording,
                              icon: const Icon(Icons.stop_circle_outlined, size: 18),
                              label: Text(S.tr('停止')),
                            )
                          : OutlinedButton.icon(
                              onPressed: _startRecording,
                              icon: const Icon(Icons.videocam_outlined, size: 18),
                              label: Text(S.tr('录像')),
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

  /// 频道列表分页：每页 20 条，超一页才显示翻页条。
  Widget _buildChannelPage() {
    final totalPages = (_channels.length / _pageSize).ceil();
    if (_page >= totalPages) _page = totalPages - 1;
    final start = _page * _pageSize;
    final end = (start + _pageSize).clamp(0, _channels.length);
    final pageItems = _channels.sublist(start, end);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListView.separated(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: pageItems.length,
          separatorBuilder: (_, __) => const Divider(height: 1),
          itemBuilder: (_, i) {
            final c = pageItems[i];
            final active = _selected == c;
            return ListTile(
              leading: Icon(
                active ? Icons.radio_button_checked : Icons.live_tv,
                color: active ? Theme.of(context).colorScheme.primary : null,
              ),
              title: Text(c.name),
              subtitle: c.group.isEmpty
                  ? Text(S.tr('点一下播放，再用画面里的按钮控制'))
                  : Text(c.group),
              onTap: _recording ? null : () => _selectChannel(c),
            );
          },
        ),
        if (totalPages > 1)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                OutlinedButton.icon(
                  onPressed: _page > 0 ? () => setState(() => _page--) : null,
                  icon: const Icon(Icons.chevron_left, size: 18),
                  label: Text(S.tr('上一页')),
                ),
                Text(
                  '${_page + 1} / $totalPages',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
                OutlinedButton.icon(
                  onPressed: _page < totalPages - 1 ? () => setState(() => _page++) : null,
                  icon: const Icon(Icons.chevron_right, size: 18),
                  label: Text(S.tr('下一页')),
                ),
              ],
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(S.tr('源流播放 · 截图 / 录像')),
        actions: [
          IconButton(
            tooltip: S.tr('怎么拿地址'),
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
                  // 来源切换：三种来源功能全集相同，仅按语言调整优先级顺序。
                  // 中文用户优先网盘（国内网盘为主），英文用户优先流媒体平台（Vimeo 等）。
                  SegmentedButton<int>(
                    segments: _sourceSegments(),
                    selected: {_sourceIndex},
                    onSelectionChanged: (v) => _onSourceChanged(v.first),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _urlCtrl,
                    decoration: InputDecoration(
                      labelText: S.tr('{src} 地址', {'src': StreamResolvers.byIndex(_sourceIndex).label}),
                      hintText: StreamResolvers.byIndex(_sourceIndex).inputHint,
                      prefixIcon: const Icon(Icons.link),
                    ),
                  ),
                  const SizedBox(height: 8),
                  FilledButton.icon(
                    onPressed: _parsing ? null : _parse,
                    icon: const Icon(Icons.list_alt),
                    label: Text(_parsing ? S.tr('读取中…') : S.tr('解析频道')),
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
                        S.tr('{seg} 段 · {kb} KB', {
                          'seg': '${_stats!.segments}',
                          'kb': (_stats!.bytes / 1024).toStringAsFixed(0),
                        }),
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                    ),
                ],
              ),
            ),
            // 单窗口：播放态 / 结果态互斥切换，不再有下方独立预览卡片
            _buildMediaWindow(),
            // 频道列表：shrinkWrap + 禁滚动，避免和外层 SingleChildScrollView 抢手势
            if (_channels.isEmpty)
              Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  S.tr('填入地址并点「解析频道」，\n频道会显示在这里。'),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              )
            else
              _buildChannelPage(),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

