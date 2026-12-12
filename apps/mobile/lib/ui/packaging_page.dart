import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:path_provider/path_provider.dart';

import '../core/l10n.dart';
import '../core/packaging.dart';

/// 个人包装：昵称/Logo/标题模板/配色 → 生成封面卡图片
/// （播单封面，也可上传到直播间作封面）。只加自己的品牌，
/// 不去除/遮挡他人水印或标识。
class PackagingPage extends StatefulWidget {
  const PackagingPage({super.key});

  @override
  State<PackagingPage> createState() => _PackagingPageState();
}

class _PackagingPageState extends State<PackagingPage> {
  final GlobalKey _cardKey = GlobalKey();
  PackagingSettings _settings = PackagingSettings();
  final TextEditingController _nicknameCtrl = TextEditingController();
  final TextEditingController _titleCtrl = TextEditingController();
  bool _loaded = false;

  static const _bgChoices = [
    0xFF101418, 0xFF1B2A4A, 0xFF3A1C4D, 0xFF0E3B2E, 0xFF4A1F1F, 0xFFF5F2EA,
  ];
  static const _accentChoices = [
    0xFF7BD88F, 0xFF6EC3FF, 0xFFFFC46B, 0xFFFF8FA3, 0xFFB79CFF, 0xFF222222,
  ];

  @override
  void initState() {
    super.initState();
    PackagingStore.load().then((s) {
      if (!mounted) return;
      setState(() {
        _settings = s;
        _nicknameCtrl.text = s.nickname;
        _titleCtrl.text = s.titleTemplate;
        _loaded = true;
      });
    });
  }

  @override
  void dispose() {
    _nicknameCtrl.dispose();
    _titleCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    _settings.nickname = _nicknameCtrl.text.trim();
    _settings.titleTemplate = _titleCtrl.text.trim().isEmpty
        ? '{nickname} 的直播间'
        : _titleCtrl.text.trim();
    await PackagingStore.save(_settings);
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _pickLogo() async {
    const group = XTypeGroup(
      label: 'image',
      extensions: ['png', 'jpg', 'jpeg', 'webp'],
    );
    final file = await openFile(acceptedTypeGroups: [group]);
    if (file == null || !mounted) return;
    setState(() => _settings.logoPath = file.path);
    await _save();
  }

  Future<void> _renderCover() async {
    await _save();
    try {
      final boundary = _cardKey.currentContext!.findRenderObject()
          as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: 3);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      if (bytes == null) throw Exception('render failed');
      final dir = await getApplicationDocumentsDirectory();
      final file = File('${dir.path}${Platform.pathSeparator}sb_cover.png');
      await file.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
      _settings.coverPath = file.path;
      await PackagingStore.save(_settings);
      _toast(S.tr('封面卡已生成，可在播单页查看，也可上传到直播间作封面'));
    } catch (e) {
      _toast(S.tr('封面卡生成失败：{e}', {'e': '$e'}));
    }
  }

  @override
  Widget build(BuildContext context) {
    final title = renderTitleTemplate(
      _titleCtrl.text.isEmpty ? '{nickname} 的直播间' : _titleCtrl.text,
      nickname: _nicknameCtrl.text.trim(),
    );
    final bg = Color(_settings.bgColorValue);
    final accent = Color(_settings.accentColorValue);
    final onBg = bg.computeLuminance() > 0.5 ? Colors.black87 : Colors.white;
    return Scaffold(
      appBar: AppBar(title: Text(S.tr('个人包装'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // 封面卡预览（16:9）
          RepaintBoundary(
            key: _cardKey,
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: Container(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [bg, Color.lerp(bg, accent, 0.35)!],
                  ),
                  borderRadius: BorderRadius.circular(12),
                ),
                padding: const EdgeInsets.all(24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (_settings.logoPath.isNotEmpty &&
                        File(_settings.logoPath).existsSync())
                      ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Image.file(
                          File(_settings.logoPath),
                          width: 72,
                          height: 72,
                          fit: BoxFit.cover,
                        ),
                      ),
                    const SizedBox(height: 16),
                    Text(
                      title.isEmpty ? S.tr('我的直播间') : title,
                      style: TextStyle(
                        color: onBg,
                        fontSize: 32,
                        fontWeight: FontWeight.bold,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 8),
                    Container(width: 64, height: 4, color: accent),
                    if (_nicknameCtrl.text.trim().isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        _nicknameCtrl.text.trim(),
                        style: TextStyle(color: onBg.withValues(alpha: 0.8), fontSize: 16),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _nicknameCtrl,
            decoration: InputDecoration(
              labelText: S.tr('昵称'),
              border: const OutlineInputBorder(),
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _titleCtrl,
            decoration: InputDecoration(
              labelText: S.tr('标题模板'),
              helperText: S.tr('可用 {nickname} 与 {date} 占位'),
              border: const OutlineInputBorder(),
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              OutlinedButton.icon(
                onPressed: _loaded ? _pickLogo : null,
                icon: const Icon(Icons.image_outlined),
                label: Text(S.tr('选择 Logo/头像')),
              ),
              if (_settings.logoPath.isNotEmpty)
                IconButton(
                  icon: const Icon(Icons.clear),
                  onPressed: () async {
                    setState(() => _settings.logoPath = '');
                    await _save();
                  },
                ),
            ],
          ),
          const SizedBox(height: 12),
          Text(S.tr('背景色'), style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            children: [
              for (final c in _bgChoices)
                _swatch(c, _settings.bgColorValue, (v) {
                  setState(() => _settings.bgColorValue = v);
                  _save();
                }),
            ],
          ),
          const SizedBox(height: 12),
          Text(S.tr('强调色'), style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            children: [
              for (final c in _accentChoices)
                _swatch(c, _settings.accentColorValue, (v) {
                  setState(() => _settings.accentColorValue = v);
                  _save();
                }),
            ],
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(S.tr('片头每轮都播')),
            subtitle: Text(S.tr('关：片头只在开播时播一次；片尾每轮末尾播')),
            value: _settings.introEachLoop,
            onChanged: (v) {
              setState(() => _settings.introEachLoop = v);
              _save();
            },
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: _loaded ? _renderCover : null,
            icon: const Icon(Icons.photo_camera_outlined),
            label: Text(S.tr('生成封面卡')),
          ),
          const SizedBox(height: 16),
          Text(
            S.tr('说明：包装只加你自己的品牌（昵称/Logo/标题/片头片尾），'
                '不去除或遮挡他人水印与品牌标识。封面卡可作播单封面，'
                '也可上传到直播间作封面；把封面卡做成片头短片（静帧+静音）'
                '需要编码管线，排在包装二期，当前可用自己的片头视频文件代替。'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }

  Widget _swatch(int value, int selected, void Function(int) onPick) {
    return GestureDetector(
      onTap: () => onPick(value),
      child: Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          color: Color(value),
          shape: BoxShape.circle,
          border: Border.all(
            color: value == selected ? Colors.white : Colors.grey,
            width: value == selected ? 3 : 1,
          ),
        ),
      ),
    );
  }
}
