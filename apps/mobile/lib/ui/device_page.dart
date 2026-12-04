import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:gal/gal.dart';

import '../core/adb_bridge.dart';
import 'edit_page.dart';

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
  String? _error;
  String? _diagnostics;
  bool _connecting = true;
  bool _capturing = false;
  AdbCapture? _last;
  String? _lastPath;
  String? _toastText;
  bool _recording = false;
  int _recordSeconds = 0;
  int _maxRecordSeconds = 180;
  Timer? _recordTimer;

  @override
  void initState() {
    super.initState();
    _connect();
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
        _diagnostics = result.diagnostics;
        _connecting = false;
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
        _error = '连接失败：$e';
        _connecting = false;
      });
    }
  }

  // -------------------------------------------------------------------------
  // 截图
  // -------------------------------------------------------------------------

  Future<void> _capture() async {
    setState(() {
      _capturing = true;
      _toastText = null;
    });
    try {
      final shot = await _api.capture();
      // 保存到相册；失败则退回到应用私有目录（文件已存在）
      var savedTo = '应用目录';
      try {
        if (!await Gal.hasAccess()) await Gal.requestAccess();
        await Gal.putImage(shot.path, album: 'ScreenBridge');
        savedTo = '相册 ScreenBridge';
      } catch (_) {
        // 相册不可用时保留缓存文件
      }
      if (!mounted) return;
      setState(() {
        _last = shot;
        _lastPath = shot.path;
        _toastText = shot.warning.isNotEmpty
            ? shot.warning
            : '已保存到$savedTo · ${(shot.bytes / 1024).round()} KB · 耗时 ${shot.elapsedMs} ms';
      });
    } on AdbException catch (e) {
      if (!mounted) return;
      setState(() => _toastText = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _toastText = '截图失败：$e');
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  // -------------------------------------------------------------------------
  // 诊断
  // -------------------------------------------------------------------------

  Future<void> _runCommand() async {
    final controller = TextEditingController(text: 'getprop ro.product.model');
    final cmd = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('执行 shell 命令'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'command'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('执行'),
          ),
        ],
      ),
    );
    if (cmd == null || cmd.trim().isEmpty) return;

    try {
      final r = await _api.shell(cmd);
      final out = (r['output'] as String?) ?? '';
      final code = r['exitCode'];
      if (!mounted) return;
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('exit=$code'),
          content: SingleChildScrollView(
            child: SelectableText(out.isEmpty ? '(无输出)' : out),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
          ],
        ),
      );
    } on AdbException catch (e) {
      if (!mounted) return;
      setState(() => _toastText = e.message);
    }
  }

  // -------------------------------------------------------------------------
  // 录屏
  // -------------------------------------------------------------------------

  Future<void> _toggleRecording() async {
    if (_recording) {
      await _stopRecording();
      return;
    }

    try {
      _maxRecordSeconds = await _api.startRecording();
      setState(() {
        _recording = true;
        _recordSeconds = 0;
        _toastText = '正在录制，最长 $_maxRecordSeconds 秒；期间请不要断开连接';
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
        }
      });
    } on AdbException catch (e) {
      if (!mounted) return;
      setState(() => _toastText = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _toastText = '启动录制失败：$e');
    }
  }

  Future<void> _stopRecording() async {
    _recordTimer?.cancel();
    _recordTimer = null;
    if (mounted) setState(() => _recording = false);

    try {
      final r = await _api.stopRecording();
      var where = '应用目录';
      try {
        if (!await Gal.hasAccess()) await Gal.requestAccess();
        await Gal.putVideo(r.path, album: 'ScreenBridge');
        where = '相册 ScreenBridge';
      } catch (_) {}

      if (!mounted) return;
      setState(() {
        _toastText = '录像已保存到$where · '
            '${(r.durationMs / 1000).toStringAsFixed(1)} 秒 · '
            '${(r.bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
      });
    } on AdbException catch (e) {
      if (!mounted) return;
      setState(() => _toastText = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _toastText = '保存录像失败：$e');
    }
  }

  // -------------------------------------------------------------------------
  // UI
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_info?.model.isNotEmpty == true
            ? _info!.model
            : '${widget.host}:${widget.port}'),
        actions: [
          IconButton(
            tooltip: '执行命令（诊断）',
            onPressed: _connecting || _error != null ? null : _runCommand,
            icon: const Icon(Icons.terminal),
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

  Widget _buildRecordButton() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: OutlinedButton.icon(
        onPressed: _toggleRecording,
        icon: Icon(
          _recording ? Icons.stop_circle_outlined : Icons.videocam_outlined,
          color: _recording ? Colors.red : null,
        ),
        label: Text(
          _recording
              ? '停止并保存 · ${_recordSeconds ~/ 60}:${(_recordSeconds % 60).toString().padLeft(2, '0')} / $_maxRecordSeconds 秒'
              : '开始录屏（最长 180 秒）',
        ),
      ),
    );
  }

  Widget _buildError() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.wifi_off, size: 56, color: Theme.of(context).disabledColor),
            const SizedBox(height: 16),
            Text(_error!, textAlign: TextAlign.center),
            if (_diagnostics != null && _diagnostics!.isNotEmpty) ...[
              const SizedBox(height: 20),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: SelectableText(
                  _diagnostics!,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                      ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '上面是连接尝试记录，可以长按复制发给我',
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ],
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: _connect,
              icon: const Icon(Icons.refresh),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody() {
    final info = _info!;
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
            child: _last == null
                ? Center(
                    child: Text(
                      '点下方「截图」抓取电视当前画面',
                      style: TextStyle(color: Colors.white.withValues(alpha: 0.5)),
                    ),
                  )
                : Image.file(File(_last!.path), fit: BoxFit.contain),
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
        if (!Platform.isWindows) _buildRecordButton(),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Wrap(
            spacing: 12,
            runSpacing: 4,
            alignment: WrapAlignment.center,
            children: [
              _chip('型号', info.model),
              _chip('安卓', '${info.androidVersion} (SDK ${info.sdk})'),
              _chip('分辨率', info.resolution),
              _chip('架构', info.abi),
            ],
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
                    label: Text(_capturing ? '截图中…' : '截图'),
                  ),
                ),
                if (_lastPath != null) ...[
                  const SizedBox(width: 10),
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.of(context).push(MaterialPageRoute(
                        builder: (_) => EditPage(imagePath: _lastPath!),
                      ));
                    },
                    icon: const Icon(Icons.text_fields),
                    label: const Text('加水印'),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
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
