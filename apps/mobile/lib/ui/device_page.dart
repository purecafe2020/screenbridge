import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';
import 'package:screenbridge_protocol/screenbridge_protocol.dart';

import '../core/mjpeg.dart';
import '../core/sb_client.dart';

class DevicePage extends StatefulWidget {
  const DevicePage({super.key, required this.device});

  final DeviceAnnounce device;

  @override
  State<DevicePage> createState() => _DevicePageState();
}

class _DevicePageState extends State<DevicePage> {
  late final SbClient _client;
  final TextEditingController _pinCtrl = TextEditingController();

  HostInfo? _info;
  String? _error;
  bool _pairing = false;
  bool _capturing = false;
  bool _paired = false;

  // 预览状态
  Uint8List? _preview;
  StreamSubscription<MjpegFrame>? _sub;
  int _fpsCount = 0;
  int _fpsShown = 0;
  int _latencyMs = -1;
  double _bitrateMbps = 0;
  int _windowBytes = 0;
  DateTime _windowStart = DateTime.now();
  Timer? _statsTimer;

  @override
  void initState() {
    super.initState();
    _client = SbClient(base: widget.device.baseUri);
    _load();
  }

  @override
  void dispose() {
    _statsTimer?.cancel();
    _sub?.cancel();
    _client.dispose();
    _pinCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final info = await _client.fetchInfo();
      if (!mounted) return;
      setState(() {
        _info = info;
        _paired = !info.pairRequired;
      });
    } on SbException catch (e) {
      if (!mounted) return;
      setState(() => _error = _msg(e));
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '无法连接到设备：$e');
    }
  }

  String _msg(SbException e) => switch (e.error.code) {
        SbErrorCode.pinMismatch => 'PIN 不正确',
        SbErrorCode.pinLocked => '错误次数过多，请稍后再试',
        SbErrorCode.tokenInvalid => '登录已失效，请重新配对',
        SbErrorCode.noCapture => '电视端还没有授权录屏，请在电视上点「允许」',
        SbErrorCode.monitorNotFound => '找不到对应的显示器',
        SbErrorCode.unsupported => '该设备不支持此功能',
        _ => e.error.message,
      };

  // -------------------------------------------------------------------------
  // 配对
  // -------------------------------------------------------------------------

  Future<void> _pair() async {
    final pin = _pinCtrl.text.trim();
    if (pin.length != 6) {
      _toast('请输入电视上显示的 6 位 PIN');
      return;
    }
    setState(() => _pairing = true);
    try {
      await _client.pair(pin, clientName: Platform.isAndroid ? 'Android' : 'iOS');
      if (!mounted) return;
      setState(() => _paired = true);
      _toast('配对成功');
    } on SbException catch (e) {
      if (!mounted) return;
      _toast(_msg(e));
    } catch (e) {
      if (!mounted) return;
      _toast('配对失败：$e');
    } finally {
      if (mounted) setState(() => _pairing = false);
    }
  }

  // -------------------------------------------------------------------------
  // 截图
  // -------------------------------------------------------------------------

  Future<void> _capture() async {
    setState(() => _capturing = true);
    try {
      final frame = await _client.fetchFrame(scale: 1.0, format: 'png');
      final where = await _save(frame.bytes, frame.timestampMs);
      _toast('已保存（${frame.width}x${frame.height}，'
          '${(frame.bytes.length / 1024).round()} KB）→ $where');
      if (mounted) {
        setState(() => _preview = frame.bytes);
      }
    } on SbException catch (e) {
      if (!mounted) return;
      _toast(_msg(e));
    } catch (e) {
      if (!mounted) return;
      _toast('截图失败：$e');
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  Future<String> _save(Uint8List bytes, int ts) async {
    final name = 'screenbridge_${ts == 0 ? DateTime.now().millisecondsSinceEpoch : ts}';
    // 首选系统相册
    try {
      if (!await Gal.hasAccess()) {
        await Gal.requestAccess();
      }
      await Gal.putImageBytes(bytes, name: name);
      return '相册';
    } catch (_) {
      // 相册不可用（桌面端 / 未授权）时落到应用文档目录
      final dir = await getApplicationDocumentsDirectory();
      final file = File('${dir.path}/$name.png');
      await file.writeAsBytes(bytes);
      return file.path;
    }
  }

  // -------------------------------------------------------------------------
  // 实时预览
  // -------------------------------------------------------------------------

  Future<void> _togglePreview() async {
    if (_sub != null) {
      await _stopPreview();
      return;
    }

    try {
      final stream = await _client.openStream(fps: 15, scale: 0.6);
      _windowStart = DateTime.now();
      _windowBytes = 0;
      _fpsCount = 0;

      _sub = stream.listen(
        (frame) {
          _fpsCount++;
          _windowBytes += frame.bytes.length;
          if (mounted) {
            setState(() {
              _preview = frame.bytes;
              _latencyMs = frame.latencyMs;
            });
          }
        },
        onError: (Object e) {
          _stopPreview();
          if (mounted) {
            setState(() {});
            _toast('预览中断：$e');
          }
        },
        onDone: () {
          _stopPreview();
        },
        cancelOnError: true,
      );

      _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        final now = DateTime.now();
        final secs = now.difference(_windowStart).inMilliseconds / 1000.0;
        if (secs <= 0) return;
        if (mounted) {
          setState(() {
            _fpsShown = (_fpsCount / secs).round();
            _bitrateMbps = (_windowBytes * 8) / secs / 1000000.0;
          });
        }
        _fpsCount = 0;
        _windowBytes = 0;
        _windowStart = now;
      });

      if (mounted) setState(() {});
    } on SbException catch (e) {
      if (!mounted) return;
      _toast(_msg(e));
    } catch (e) {
      if (!mounted) return;
      _toast('无法开启预览：$e');
    }
  }

  Future<void> _stopPreview() async {
    _statsTimer?.cancel();
    _statsTimer = null;
    await _sub?.cancel();
    _sub = null;
    if (mounted) {
      setState(() {
        _fpsShown = 0;
        _bitrateMbps = 0;
      });
    }
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  // -------------------------------------------------------------------------
  // UI
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final info = _info;
    return Scaffold(
      appBar: AppBar(title: Text(info?.name ?? widget.device.name)),
      body: _error != null
          ? _buildError()
          : info == null
              ? const Center(child: CircularProgressIndicator())
              : _buildBody(info),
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
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: _load,
              icon: const Icon(Icons.refresh),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(HostInfo info) {
    return Column(
      children: [
        if (!_paired) _buildPairCard(),
        Expanded(child: _buildPreviewArea(info)),
        if (_paired) _buildActions(),
      ],
    );
  }

  Widget _buildPairCard() {
    return Card(
      margin: const EdgeInsets.all(16),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.lock_outline, size: 18),
                const SizedBox(width: 8),
                Text('需要配对', style: Theme.of(context).textTheme.titleMedium),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '电视屏幕上会显示 6 位 PIN，输入后即可控制。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _pinCtrl,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    decoration: const InputDecoration(
                      labelText: 'PIN',
                      counterText: '',
                      hintText: '000000',
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                FilledButton(
                  onPressed: _pairing ? null : _pair,
                  child: Text(_pairing ? '配对中…' : '配对'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPreviewArea(HostInfo info) {
    final monitor = info.monitorById(0);
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        children: [
          Expanded(
            child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                color: Colors.black,
                borderRadius: BorderRadius.circular(12),
              ),
              clipBehavior: Clip.antiAlias,
              child: _preview == null
                  ? Center(
                      child: Text(
                        _paired ? '点下方「实时预览」或「截图保存」' : '请先完成配对',
                        style: const TextStyle(color: Colors.white54),
                      ),
                    )
                  : Image.memory(
                      _preview!,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                    ),
            ),
          ),
          if (_sub != null) ...[
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                _statChip('帧率', '$_fpsShown fps'),
                _statChip('码率', '${_bitrateMbps.toStringAsFixed(1)} Mbps'),
                _statChip('延迟', _latencyMs < 0 ? '—' : '$_latencyMs ms'),
              ],
            ),
          ],
          if (monitor != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '${monitor.label} · ${monitor.resolutionLabel}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
        ],
      ),
    );
  }

  Widget _statChip(String label, String value) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(value, style: const TextStyle(fontWeight: FontWeight.w600)),
        Text(label, style: Theme.of(context).textTheme.labelSmall),
      ],
    );
  }

  Widget _buildActions() {
    final previewing = _sub != null;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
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
                label: Text(_capturing ? '截图中…' : '截图保存'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _togglePreview,
                icon: Icon(previewing ? Icons.stop_circle_outlined : Icons.play_circle_outline),
                label: Text(previewing ? '停止预览' : '实时预览'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
