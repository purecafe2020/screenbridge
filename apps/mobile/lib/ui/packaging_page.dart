import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import '../core/app_data.dart';

import '../core/l10n.dart';
import '../core/packaging.dart';
import '../core/smart_fill.dart';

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

  Future<void> _pickBgm() async {
    const group = XTypeGroup(
      label: 'audio',
      extensions: ['aac', 'm4a', 'mp4', 'mov'],
    );
    final file = await openFile(acceptedTypeGroups: [group]);
    if (file == null || !mounted) return;
    setState(() => _settings.bgmPath = file.path);
    await _save();
  }

  /// 选一张图（竖屏图/截图）按智能填充合成 16:9 封面卡：
  /// 模糊/镜像补两侧，画面完整不拉伸。关闭时原图直存。
  Future<void> _coverFromImage() async {
    const group = XTypeGroup(
      label: 'image',
      extensions: ['png', 'jpg', 'jpeg', 'webp'],
    );
    final file = await openFile(acceptedTypeGroups: [group]);
    if (file == null || !mounted) return;
    try {
      final bytes = await File(file.path).readAsBytes();
      final out = await smartFillImageBytes(bytes,
          mode: _settings.smartFillMode);
      final dir = await AppData.documents();
      final cover =
          File('${dir.path}${Platform.pathSeparator}sb_cover.png');
      await cover.writeAsBytes(out, flush: true);
      _settings.coverPath = cover.path;
      await PackagingStore.save(_settings);
      if (mounted) setState(() {});
      _toast(S.tr('封面卡已生成，可在播单页查看，也可上传到直播间作封面'));
    } catch (e) {
      _toast(S.tr('封面卡生成失败：{e}', {'e': '$e'}));
    }
  }

  Future<void> _renderCover() async {
    await _save();
    try {
      final boundary = _cardKey.currentContext!.findRenderObject()
          as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: 3);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      if (bytes == null) throw Exception('render failed');
      final dir = await AppData.documents();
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
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(S.tr('推流时 Logo 作水印（右上角）')),
            subtitle: Text(S.tr('需桌面版本机 ffmpeg 转码；没有则不叠水印照常推流')),
            value: _settings.watermarkEnabled,
            onChanged: _loaded
                ? (v) {
                    setState(() => _settings.watermarkEnabled = v);
                    _save();
                  }
                : null,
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
          const SizedBox(height: 12),
          Text(S.tr('竖屏智能填充'),
              style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 4),
          SegmentedButton<SmartFillMode>(
            segments: [
              ButtonSegment(
                  value: SmartFillMode.off, label: Text(S.tr('关闭'))),
              ButtonSegment(
                  value: SmartFillMode.blur, label: Text(S.tr('模糊填充'))),
              ButtonSegment(
                  value: SmartFillMode.mirror,
                  label: Text(S.tr('镜像填充'))),
            ],
            selected: {_settings.smartFillMode},
            onSelectionChanged: _loaded
                ? (v) {
                    setState(() => _settings.smartFillMode = v.first);
                    _save();
                  }
                : null,
          ),
          const SizedBox(height: 4),
          Text(
            S.tr('封面图立即生效：竖图补成 16:9，画面完整不拉伸。'
                '视频推流合成填充需要转码管线，当前推流仍为原画面。'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          Text(S.tr('配乐/配音（无人推流）'),
              style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 4),
          Row(
            children: [
              OutlinedButton.icon(
                onPressed: _loaded ? _pickBgm : null,
                icon: const Icon(Icons.library_music_outlined),
                label: Text(S.tr('选择配乐文件')),
              ),
              if (_settings.bgmPath.isNotEmpty)
                IconButton(
                  icon: const Icon(Icons.clear),
                  onPressed: () async {
                    setState(() => _settings.bgmPath = '');
                    await _save();
                  },
                ),
            ],
          ),
          if (_settings.bgmPath.isNotEmpty)
            Text(
              _settings.bgmPath.split(Platform.pathSeparator).last,
              style: Theme.of(context).textTheme.bodySmall,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          Text(
            S.tr('支持 AAC 文件（.aac/.m4a），循环铺到无声源上；'
                '源本身有声音时混音需要转码管线，会如实跳过配乐。'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _loaded ? _coverFromImage : null,
            icon: const Icon(Icons.crop_landscape_outlined),
            label: Text(S.tr('选图片生成封面（智能填充）')),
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
