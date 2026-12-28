import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:gal/gal.dart';

import '../core/adb_bridge.dart';
import '../core/capture_health.dart';
import '../core/disclaimer.dart';
import '../core/license.dart';
import '../core/media_save.dart';
import '../core/pairing_precheck.dart';
import '../core/save_location.dart';
import '../core/video_trim.dart';
import 'fullscreen_viewer.dart';
import 'image_editor_page.dart';
import 'share_flow.dart';
import 'stream_page.dart';
import 'video_trim_page.dart';
import 'guide_page.dart';
import 'live_push_page.dart';
import '../core/l10n.dart';

class DevicePage extends StatefulWidget {
  const DevicePage({super.key, required this.host, required this.port});

  final String host;
  final int port;

  @override
  State<DevicePage> createState() => _DevicePageState();
}

class _DevicePageState extends State<DevicePage> {
  final AdbBridge _api = AdbBridge();

  AdbDeviceInfo? _info;
  Uint8List? _previewBytes;
  String? _lastPath;
  String? _mediaKind; // 'image' | 'video'
  String? _toastText;
  String? _error;
  bool _connecting = true;
  bool _capturing = false;

  bool _recording = false;
  int _recordSeconds = 0;
  int _maxRecordSeconds = 180;
  Timer? _recordTimer;

  @override
  void initState() {
    super.initState();
    _maybeShowDisclaimer();
    _connect();
  }

  void _maybeShowDisclaimer() {
    Disclaimer.shouldShow().then((show) {
      if (show && mounted) {
        Disclaimer.show(context, onAccepted: () {});
      }
    });
  }

  @override
  void dispose() {
    _recordTimer?.cancel();
    _api.disconnect();
    super.dispose();
  }

  Future<void> _connect() async {
    setState(() {
      _connecting = true;
      _error = null;
    });
    try {
      final result = await _api.connect(widget.host, widget.port);
      final info = await _api.deviceInfo();
      if (!mounted) return;
      setState(() {
        _info = info;
        _connecting = false;
        _toastText = S.tr('已连接 {model}', {'model': result.model});
      });
    } on AdbException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _connecting = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = S.tr('连接失败：{e}', {'e': '$e'});
        _connecting = false;
      });
    }
  }

  // -------------------------------------------------------------------------
  // 截图 / 录屏
  // -------------------------------------------------------------------------

  /// 截图带一次自动重试：部分电视/投影的截图服务偶发失败，重试一次
  /// 能救回相当一部分「截不到」的情况。
  Future<AdbCapture> _captureWithRetry() async {
    try {
      return await _api.capture();
    } on AdbException {
      await Future.delayed(const Duration(milliseconds: 700));
      return _api.capture();
    }
  }

  /// 黑屏帧说明：受保护内容截不到图，如实讲清原因并给出替代路径。
  void _showBlackFrameGuide() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('这段内容截不到图')),
        content: Text(S.tr(
          '电视正在播放的内容受版权保护（DRM/安全窗口），系统截图只能得到黑屏，本工具不会绕过保护。\n\n换个路子：如果这段内容来自视频平台或直播源，到「源流」页贴上链接解析播放，解析到的画面可以截图、录制和下载。',
        )),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(S.tr('知道了')),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const StreamPage()),
              );
            },
            child: Text(S.tr('去源流解析')),
          ),
        ],
      ),
    );
  }

  Future<void> _capture() async {
    setState(() {
      _capturing = true;
      _toastText = null;
    });
    try {
      final shot = await _captureWithRetry();
      final bytes = await File(shot.path).readAsBytes();
      if (!mounted) return;
      setState(() {
        _previewBytes = bytes;
        _lastPath = shot.path;
        _mediaKind = 'image';
      });
      // 黑屏帧检测：受保护内容只能截到黑屏——不存相册、不当成功交付，
      // 如实说明原因并引导走源流解析这条替代路
      if (await CaptureHealth.isBlackPng(bytes)) {
        if (!mounted) return;
        setState(() => _toastText = S.tr('这段内容受保护，只能截到黑屏'));
        _showBlackFrameGuide();
        return;
      }
      setState(() {
        _toastText = shot.warning.isNotEmpty
            ? shot.warning
            : S.tr('已保存 · {kb} KB（已加默认水印）', {'kb': '${(shot.bytes / 1024).round()}'});
      });
      await _saveToGallery(shot.path);
    } on AdbException catch (e) {
      if (!mounted) return;
      setState(() => _toastText = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _toastText = S.tr('截图失败：{e}', {'e': '$e'}));
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  Future<void> _saveToGallery(String path) async {
    try {
      if (!await Gal.hasAccess()) await Gal.requestAccess();
      await Gal.putImage(path, album: 'ScreenBridge');
    } catch (_) {
      // 相册不可用不影响主流程，文件已保存在应用目录
    }
    // 自定义目录（注册版）也存一份
    if (SaveLocation.isCustom) await SaveLocation.saveCopy(path);
  }

  Future<void> _showRecordProbe() async {
    setState(() => _toastText = S.tr('正在读取电视端录屏环境…'));
    try {
      final diag = await _api.recordProbe();
      if (!mounted) return;
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(S.tr('录屏环境诊断')),
          content: SingleChildScrollView(
            child: SelectableText(diag.isEmpty ? S.tr('无诊断信息') : diag),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(S.tr('关闭')),
            ),
          ],
        ),
      );
      setState(() => _toastText = null);
    } on AdbException catch (e) {
      if (!mounted) return;
      setState(() => _toastText = e.message);
    }
  }

  Future<void> _toggleRecording() async {
    if (_recording) {
      await _stopRecording();
      return;
    }
    try {
      final deviceCap = await _api.startRecording();
      // 免费版 30 秒，注册版放开到系统上限（screenrecord 硬限 180 秒）
      const freeCap = 30;
      final cap = License.isPro ? deviceCap : (deviceCap < freeCap ? deviceCap : freeCap);
      _maxRecordSeconds = cap;
      setState(() {
        _recording = true;
        _recordSeconds = 0;
        _toastText = License.isPro
            ? S.tr('录制中 · 最长 {n} 秒', {'n': '$cap'})
            : S.tr('录制中 · 免费版最长 {n} 秒', {'n': '$cap'});
      });
      _recordTimer = Timer.periodic(const Duration(seconds: 1), (t) async {
        if (!mounted) {
          t.cancel();
          return;
        }
        setState(() => _recordSeconds++);
        if (_recordSeconds >= _maxRecordSeconds) {
          t.cancel();
          await _stopRecording();
          if (!License.isPro && mounted) {
            setState(() => _toastText = S.tr('免费版录屏到 30 秒已停止；注册版可录更长'));
          }
        }
      });
    } on AdbException catch (e) {
      if (!mounted) return;
      setState(() => _toastText = e.message);
    }
  }

  Future<void> _stopRecording() async {
    _recordTimer?.cancel();
    _recordTimer = null;
    if (mounted) setState(() => _recording = false);
    try {
      final r = await _api.stopRecording();
      // 读视频首帧做预览缩略图
      Uint8List? thumbBytes;
      if (r.thumbnail.isNotEmpty) {
        try {
          thumbBytes = await File(r.thumbnail).readAsBytes();
        } catch (_) {}
      }

      // 相册保存如实反馈，不再静默吞掉
      var savedTo = S.tr('应用目录');
      try {
        if (!await Gal.hasAccess()) await Gal.requestAccess();
        await Gal.putVideo(r.path, album: 'ScreenBridge');
        savedTo = S.tr('相册 ScreenBridge');
      } catch (_) {}
      if (SaveLocation.isCustom && await SaveLocation.saveCopy(r.path)) {
        savedTo = SaveLocation.displayName;
      }

      if (!mounted) return;
      setState(() {
        _previewBytes = thumbBytes;
        _lastPath = r.path;
        _mediaKind = 'video';
        _toastText = S.tr(
          '已保存到{saved} · {sec} 秒 · {mb} MB{thumbs}',
          {
            'saved': savedTo,
            'sec': (r.durationMs / 1000).toStringAsFixed(1),
            'mb': (r.bytes / (1024 * 1024)).toStringAsFixed(1),
            'thumbs': thumbBytes == null ? S.tr('（无缩略图，点全屏可播放）') : '',
          },
        );
      });
    } on AdbException catch (e) {
      if (!mounted) return;
      setState(() => _toastText = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _toastText = S.tr('保存录像失败：{e}', {'e': '$e'}));
    }
  }

  // -------------------------------------------------------------------------
  // UI
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_info?.model.isNotEmpty == true ? _info!.model : '${widget.host}:${widget.port}'),
        actions: [
          IconButton(
            tooltip: S.tr('录屏诊断'),
            icon: const Icon(Icons.medical_information_outlined),
            onPressed: _showRecordProbe,
          ),
          IconButton(
            tooltip: S.tr('设备连接指南'),
            icon: const Icon(Icons.help_outline),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const GuidePage()),
            ),
          ),
        ],
      ),
      body: _connecting
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? _buildError()
              : _buildBody(),
    );
  }

  Widget _buildError() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.wifi_off, size: 56),
            const SizedBox(height: 16),
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            TextButton.icon(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const GuidePage()),
              ),
              icon: const Icon(Icons.help_outline),
              label: Text(S.tr('看设备连接指南')),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _connect,
              icon: const Icon(Icons.refresh),
              label: Text(S.tr('重试')),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody() {
    return Column(
      children: [
        Expanded(
          child: Container(
            width: double.infinity,
            margin: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.black,
              borderRadius: BorderRadius.circular(12),
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              children: [
                Center(
                  child: _previewBytes == null
                      ? Text(
                          _mediaKind == 'video'
                              ? S.tr('录像已保存，点右下「全屏」用系统播放器观看')
                              : S.tr('点下方「截图」抓取电视当前画面'),
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white.withValues(alpha: 0.5)),
                        )
                      : Stack(
                          children: [
                            InteractiveViewer(
                              minScale: 0.5,
                              maxScale: 6,
                              child: Image.memory(_previewBytes!, fit: BoxFit.contain),
                            ),
                            if (_mediaKind == 'video')
                              const Positioned.fill(
                                child: Center(
                                  child: Icon(
                                    Icons.play_circle_filled,
                                    size: 64,
                                    color: Colors.white70,
                                  ),
                                ),
                              ),
                          ],
                        ),
                ),
                if (_lastPath != null)
                  Positioned(
                    right: 8,
                    bottom: 8,
                    child: Row(
                      children: [
                        _overlayButton(
                          icon: Icons.fullscreen,
                          label: S.tr('全屏'),
                          onTap: () {
                            if (_mediaKind == 'video') {
                              _api.openExternal(_lastPath!);
                            } else if (_previewBytes != null) {
                              FullscreenViewer.show(context, _previewBytes!);
                            } else {
                              _api.openExternal(_lastPath!);
                            }
                          },
                        ),
                        if (_mediaKind == 'video' && VideoTrimmer.isSupported) ...[
                          const SizedBox(width: 8),
                          _overlayButton(
                            icon: Icons.content_cut,
                            label: S.tr('剪辑'),
                            onTap: () async {
                              final p = _lastPath;
                              if (p == null || p.isEmpty) return;
                              final trimmed =
                                  await VideoTrimPage.show(context, p);
                              if (trimmed == null || !mounted) return;
                              ShareFlow.show(
                                context,
                                path: trimmed.path,
                                bytes: trimmed.coverBytes ?? _previewBytes,
                                isVideo: true,
                                source: S.tr('直连大屏'),
                              );
                            },
                          ),
                        ],
                        if (_mediaKind != 'video' && _previewBytes != null) ...[
                          const SizedBox(width: 8),
                          _overlayButton(
                            icon: Icons.edit_outlined,
                            label: S.tr('编辑'),
                            onTap: () async {
                              final edited = await ImageEditorPage.show(
                                  context, _previewBytes!);
                              if (edited == null || !mounted) return;
                              ShareFlow.show(
                                context,
                                path: edited.path,
                                bytes: edited.bytes,
                                isVideo: false,
                                source: S.tr('直连大屏'),
                              );
                            },
                          ),
                        ],
                        const SizedBox(width: 8),
                        _overlayButton(
                          icon: Icons.save_alt_outlined,
                          label: S.tr('保存'),
                          onTap: () async {
                            final p = _lastPath;
                            if (p == null || p.isEmpty) return;
                            final ok = await MediaSave.toAlbum(
                              path: p,
                              bytes:
                                  _mediaKind == 'video' ? null : _previewBytes,
                              isVideo: _mediaKind == 'video',
                            );
                            if (!mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(ok
                                    ? S.tr('已保存到相册「ScreenBridge」')
                                    : S.tr('保存失败，请重试')),
                              ),
                            );
                          },
                        ),
                        const SizedBox(width: 8),
                        _overlayButton(
                          icon: Icons.share_outlined,
                          label: S.tr('分享'),
                          onTap: () {
                            final p = _lastPath;
                            if (p == null || p.isEmpty) return;
                            ShareFlow.show(
                              context,
                              path: p,
                              bytes: _previewBytes,
                              isVideo: _mediaKind == 'video',
                              source: S.tr('直连大屏'),
                            );
                          },
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (_toastText != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              _toastText!,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        Wrap(
          spacing: 16,
          alignment: WrapAlignment.center,
          children: [
            _chip(S.tr('型号'), _info?.model ?? ''),
            _chip(S.tr('安卓'), _info?.androidVersion ?? ''),
            _chip(S.tr('分辨率'), _info?.resolution ?? ''),
            _chip(S.tr('架构'), _info?.abi ?? ''),
          ],
        ),
        if (_info != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Text(
              archPrecheck(abi: _info!.abi, sdk: _info!.sdk).notes.join('；'),
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _capturing ? null : _capture,
                    icon: _capturing
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.photo_camera_outlined),
                    label: Text(_capturing ? S.tr('截图中…') : S.tr('截图')),
                  ),
                ),
                if (!Platform.isWindows) ...[
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => const LivePushPage.tv(),
                          ),
                        );
                      },
                      icon: const Icon(Icons.podcasts),
                      label: Text(S.tr('推流')),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _toggleRecording,
                      icon: Icon(
                        _recording ? Icons.stop_circle_outlined : Icons.videocam_outlined,
                        color: _recording ? Colors.red : null,
                      ),
                      label: Text(
                        _recording
                            ? S.tr('停止 {t}', {
                                't': '${_recordSeconds ~/ 60}:${(_recordSeconds % 60).toString().padLeft(2, '0')}',
                              })
                            : S.tr('录屏'),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _overlayButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.black54,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(18),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            children: [
              Icon(icon, color: Colors.white, size: 18),
              const SizedBox(width: 4),
              Text(label, style: const TextStyle(color: Colors.white, fontSize: 12)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chip(String label, String value) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(value.isEmpty ? '—' : value,
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
        Text(label, style: Theme.of(context).textTheme.labelSmall),
      ],
    );
  }
}
