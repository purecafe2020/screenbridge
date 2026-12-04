import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:gal/gal.dart';

/// 给截图加基础标注：水印文字、时间、位置、字号、透明度。
///
/// 实现上用 RepaintBoundary 把「图片 + 文字层」重新渲染成一张 PNG，
/// 不引入图像编辑库，也不修改原图。
class EditPage extends StatefulWidget {
  const EditPage({super.key, required this.imagePath});

  final String imagePath;

  @override
  State<EditPage> createState() => _EditPageState();
}

class _EditPageState extends State<EditPage> {
  final GlobalKey _boundaryKey = GlobalKey();
  final TextEditingController _textCtrl = TextEditingController();

  Alignment _alignment = Alignment.bottomLeft;
  double _fontSize = 36;
  double _opacity = 0.85;
  Color _color = Colors.white;
  bool _withTimestamp = true;
  bool _saving = false;

  static const _colors = <Color>[Colors.white, Colors.black, Color(0xFF3DDC97), Colors.yellow, Colors.red];
  static const _positions = <Alignment>[
    Alignment.topLeft,
    Alignment.topRight,
    Alignment.center,
    Alignment.bottomLeft,
    Alignment.bottomRight,
  ];

  @override
  void dispose() {
    _textCtrl.dispose();
    super.dispose();
  }

  String get _watermarkText {
    final base = _textCtrl.text.trim();
    if (!_withTimestamp) return base;
    final now = DateTime.now();
    final ts = '${now.year}-${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    return base.isEmpty ? ts : '$base\n$ts';
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      final ctx = _boundaryKey.currentContext;
      if (ctx == null) throw StateError('预览尚未渲染');
      final boundary = ctx.findRenderObject() as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: 1.0);
      final ByteData? byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) throw StateError('图片导出失败');

      final bytes = byteData.buffer.asUint8List();
      String where = '应用目录';
      try {
        if (!await Gal.hasAccess()) await Gal.requestAccess();
        await Gal.putImageBytes(bytes, name: 'screenbridge_marked_${DateTime.now().millisecondsSinceEpoch}');
        where = '相册';
      } catch (_) {}

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已保存到$where（${(bytes.length / 1024).round()} KB）')),
      );
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('保存失败：$e')));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('水印与文字'),
        actions: [
          IconButton(
            tooltip: '保存',
            onPressed: _saving ? null : _save,
            icon: _saving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.save_outlined),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: Center(
              child: RepaintBoundary(
                key: _boundaryKey,
                child: Stack(
                  children: [
                    Image.file(
                      File(widget.imagePath),
                      fit: BoxFit.contain,
                      width: MediaQuery.of(context).size.width - 24,
                    ),
                    if (_watermarkText.isNotEmpty)
                      Positioned.fill(
                        child: Align(
                          alignment: _alignment,
                          child: Padding(
                            padding: const EdgeInsets.all(14),
                            child: Text(
                              _watermarkText,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: _fontSize,
                                fontWeight: FontWeight.bold,
                                color: _color.withValues(alpha: _opacity),
                                shadows: const [
                                  Shadow(
                                    offset: Offset(1, 1),
                                    blurRadius: 3,
                                    color: Colors.black87,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: _textCtrl,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                    labelText: '水印文字',
                    hintText: '例如：客厅电视',
                    prefixIcon: Icon(Icons.text_fields),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    const Text('位置'),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Wrap(
                        spacing: 2,
                        children: [
                          for (var i = 0; i < _positions.length; i++)
                            IconButton(
                              iconSize: 20,
                              color: _alignment == _positions[i]
                                  ? Theme.of(context).colorScheme.primary
                                  : null,
                              icon: Icon(_positionIcon(i)),
                              onPressed: () => setState(() => _alignment = _positions[i]),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
                Row(
                  children: [
                    const Text('字号'),
                    Expanded(
                      child: Slider(
                        value: _fontSize,
                        min: 16,
                        max: 72,
                        onChanged: (v) => setState(() => _fontSize = v),
                      ),
                    ),
                    Text('${_fontSize.round()}'),
                  ],
                ),
                Row(
                  children: [
                    const Text('透明'),
                    Expanded(
                      child: Slider(
                        value: _opacity,
                        min: 0.2,
                        max: 1,
                        onChanged: (v) => setState(() => _opacity = v),
                      ),
                    ),
                    Text('${(_opacity * 100).round()}%'),
                  ],
                ),
                Row(
                  children: [
                    const Text('颜色'),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Row(
                        children: [
                          for (final c in _colors)
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: GestureDetector(
                                onTap: () => setState(() => _color = c),
                                child: Container(
                                  width: 28,
                                  height: 28,
                                  decoration: BoxDecoration(
                                    color: c,
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: _color == c
                                          ? Theme.of(context).colorScheme.primary
                                          : Colors.grey,
                                      width: 2,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    Switch(
                      value: _withTimestamp,
                      onChanged: (v) => setState(() => _withTimestamp = v),
                    ),
                    const Text('时间'),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  IconData _positionIcon(int i) => const [
        Icons.north_west,
        Icons.north_east,
        Icons.circle,
        Icons.south_west,
        Icons.south_east,
      ][i];
}
