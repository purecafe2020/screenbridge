import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../core/ffmpeg_loop.dart';
import '../core/license.dart';
import '../core/live_push.dart';
import '../core/loop_push.dart';
import '../core/packaging.dart';
import '../core/play_history.dart';
import '../core/pricing.dart';
import '../core/rtmp.dart';
import 'about_page.dart';
import 'packaging_page.dart';
import 'dart:io';
import '../core/l10n.dart';

/// 无人推流直播（播单循环推流，注册版）：自建播单（本地
/// H.264+AAC MP4/MOV、HLS 频道/地址），按序推到自己的 RTMP
/// 地址，播完自动下一条，可循环。合规闸门与转推共用。
class LoopPushPage extends StatefulWidget {
  const LoopPushPage({super.key});

  @override
  State<LoopPushPage> createState() => _LoopPushPageState();
}

class _TargetDraft {
  _TargetDraft({this.presetId = 'custom', String server = '', this.name = ''})
      : serverCtrl = TextEditingController(text: server),
        keyCtrl = TextEditingController();
  String presetId;
  String name;
  final TextEditingController serverCtrl;
  final TextEditingController keyCtrl;
  bool keyVisible = false;
  void dispose() {
    serverCtrl.dispose();
    keyCtrl.dispose();
  }
}

class _LoopPushPageState extends State<LoopPushPage> {
  final List<_TargetDraft> _targets = [_TargetDraft()];
  List<LoopItem> _items = [];
  bool _loop = true;
  LoopPushSession? _session;
  PackagingSettings _packaging = PackagingSettings();
  Timer? _ticker;
  String? _error;

  bool get _active =>
      _session != null && _session!.state.isActive;

  @override
  void initState() {
    super.initState();
    _session = LoopPushSession.active;
    LoopPlaylistStore.load().then((v) {
      if (mounted) {
        setState(() {
          _items = v.items;
          _loop = v.loop;
        });
      }
    });
    PushTargetsStore.load().then((list) {
      if (!mounted || list.isEmpty) return;
      setState(() {
        for (final t in _targets) {
          t.dispose();
        }
        _targets
          ..clear()
          ..addAll(list.map((j) => _TargetDraft(
                presetId: j['preset'] ?? 'custom',
                server: j['server'] ?? '',
                name: j['name'] ?? '',
              )));
      });
    });
    PackagingStore.load().then((v) {
      if (mounted) setState(() => _packaging = v);
    });
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _session != null) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    for (final t in _targets) {
      t.dispose();
    }
    super.dispose();
  }

  Future<void> _persist() => LoopPlaylistStore.save(_items, _loop);

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text)));
  }

  String _newId() =>
      '${DateTime.now().millisecondsSinceEpoch}-${_items.length}';

  Future<void> _addLocalFiles() async {
    const group = XTypeGroup(
      label: 'video',
      extensions: ['mp4', 'mov', 'm4v', 'mkv', 'webm', 'avi', 'flv', 'ts'],
    );
    final files = await openFiles(acceptedTypeGroups: [group]);
    if (files.isEmpty || !mounted) return;
    setState(() {
      for (final f in files) {
        _items.add(LoopItem(
          id: _newId(),
          kind: LoopItemKind.localFile,
          title: f.name,
          source: f.path,
        ));
      }
    });
    await _persist();
  }

  /// 文件夹整批加入（脚本原理）：选一个文件夹，里面视频
  /// 按文件名自然序进播单，循环推流即无人循环。已在播单
  /// 的跳过，不重复。
  Future<void> _addFolder() async {
    final dir = await getDirectoryPath();
    if (dir == null || !mounted) return;
    final List<String> paths;
    try {
      paths = loopFolderVideoPaths(Directory(dir)
          .listSync(followLinks: false)
          .whereType<File>()
          .map((f) => f.path));
    } catch (e) {
      _toast(S.tr('读取文件夹失败：{e}', {'e': '$e'}));
      return;
    }
    if (paths.isEmpty) {
      _toast(S.tr('这个文件夹里没有视频文件'));
      return;
    }
    final existing = _items.map((i) => i.source).toSet();
    var added = 0;
    setState(() {
      for (final path in paths) {
        if (existing.contains(path)) continue;
        _items.add(LoopItem(
          id: _newId(),
          kind: LoopItemKind.localFile,
          title: path.split(RegExp(r'[/\\]')).last,
          source: path,
        ));
        added++;
      }
    });
    await _persist();
    _toast(S.tr('已加入 {n} 个视频', {'n': '$added'}));
  }

  Future<void> _addHlsUrl() async {
    final urlCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('添加 HLS 频道')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: urlCtrl,
              decoration: InputDecoration(
                labelText: S.tr('HLS 地址（m3u8）'),
                hintText: 'https://…/index.m3u8',
              ),
              keyboardType: TextInputType.url,
              autocorrect: false,
            ),
            TextField(
              controller: nameCtrl,
              decoration: InputDecoration(labelText: S.tr('名称（可空）')),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(S.tr('取消'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(S.tr('添加'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final url = urlCtrl.text.trim();
    if (!url.startsWith('http')) {
      _toast(S.tr('请输入 http:// 或 https:// 开头的地址'));
      return;
    }
    setState(() {
      _items.add(LoopItem(
        id: _newId(),
        kind: LoopItemKind.hlsUrl,
        title: nameCtrl.text.trim().isEmpty ? url : nameCtrl.text.trim(),
        source: url,
      ));
    });
    await _persist();
  }

  Future<void> _addFromRecent() async {
    await PlayHistory.load();
    final entries = PlayHistory.items
        .where((e) => e.url.toLowerCase().contains('.m3u8'))
        .toList();
    if (!mounted) return;
    if (entries.isEmpty) {
      _toast(S.tr('最近播放里没有 HLS 频道，先去源流解析播放一条'));
      return;
    }
    final picked = await showModalBottomSheet<PlayHistoryEntry>(
      context: context,
      builder: (ctx) => ListView(
        shrinkWrap: true,
        children: [
          ListTile(title: Text(S.tr('从最近播放添加 HLS 频道'))),
          for (final e in entries)
            ListTile(
              leading: const Icon(Icons.live_tv_outlined),
              title: Text(e.name.isEmpty ? e.url : e.name,
                  maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(e.url, maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () => Navigator.pop(ctx, e),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _items.add(LoopItem(
        id: _newId(),
        kind: LoopItemKind.hlsUrl,
        title: picked.name.isEmpty ? picked.url : picked.name,
        source: picked.url,
        headers: picked.headers,
      ));
    });
    await _persist();
  }

  Future<void> _start() async {
    setState(() => _error = null);
    final configs = <LoopTargetConfig>[];
    for (final draft in _targets) {
      if (draft.serverCtrl.text.trim().isEmpty &&
          draft.keyCtrl.text.trim().isEmpty) {
        continue;
      }
      try {
        final preset = pushPresets.firstWhere((p) => p.id == draft.presetId,
            orElse: () => pushPresets.last);
        configs.add(LoopTargetConfig(
          name: draft.name.isNotEmpty ? draft.name : S.tr(preset.name),
          target: parseRtmpTarget(draft.serverCtrl.text, draft.keyCtrl.text),
        ));
      } on RtmpTargetException catch (e) {
        setState(() => _error = e.message);
        return;
      }
    }
    if (configs.isEmpty) {
      setState(() => _error = S.tr('至少添加一个推流通道'));
      return;
    }
    final gate =
        relayGate(isPro: License.isPro, consented: RelayConsent.consented);
    if (gate == RelayGate.needsPro) {
      _showUpgradeDialog();
      return;
    }
    if (gate == RelayGate.needsConsent) {
      final ok = await _showConsent();
      if (!ok || !mounted) return;
    }
    await PushTargetsStore.save(_targets
        .map((t) => {
              'preset': t.presetId,
              'name': t.name,
              'server': t.serverCtrl.text.trim(),
            })
        .toList());
    await _persist();
    try {
      final session = await LoopPushSession.start(
        configs,
        items: _items,
        loop: _loop,
        introEachLoop: _packaging.introEachLoop,
        smartFillMode: _packaging.smartFillMode,
        bgmPath: _packaging.bgmPath,
        watermarkPath:
            _packaging.watermarkEnabled ? _packaging.logoPath : '',
        onChanged: () {
          if (mounted) setState(() {});
        },
      );
      if (!mounted) return;
      setState(() => _session = session);
      _toast(S.tr('已开始无人推流'));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _session = LoopPushSession.active;
        _error = '$e';
      });
    }
  }

  Future<void> _stop() async {
    await (_session ?? LoopPushSession.active)?.stop();
    if (!mounted) return;
    setState(() {
      _session = null;
      _error = null;
    });
    _toast(S.tr('无人推流已停止'));
  }

  Future<bool> _showConsent() async {
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('转推合规确认')),
        content: SingleChildScrollView(
          child: Text(S.tr(
              '无人推流直播是把你播单里的内容（本地文件 / 你添加的频道），循环推送到你自己填写的 RTMP 地址（你自己的直播间）。\n\n'
              '请确认：\n'
              '· 只推你有权分发的内容（你自己的作品、已获授权的内容）；\n'
              '· 未经授权直播他人内容可能侵犯版权，责任由你自行承担；\n'
              '· 本工具不提供任何直播源，也不与任何平台账号打通；\n'
              '· 直播平台对无人/循环直播的规则由你自行遵守。\n\n'
              '点击「我确认」表示你已阅读并接受以上约定。')),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(S.tr('取消'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(S.tr('我确认'))),
        ],
      ),
    );
    if (ok == true) await RelayConsent.grant();
    return ok == true;
  }

  void _showUpgradeDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('注册版功能')),
        content: Text(
          '${S.tr('无人推流直播（播单循环推流）属于注册版功能。电视画面推流免费可用。')}\n\n'
          '${S.tr('在「关于」页输入授权码即可解锁。')} ${S.tr('一次性买断 {p}', {'p': Pricing.buyoutShort})}',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: Text(S.tr('稍后'))),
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

  String _formatDuration(Duration d) {
    final h = d.inHours;
    final m = (d.inMinutes % 60).toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final session = _session ?? LoopPushSession.active;
    final engine = session?.engine;
    return Scaffold(
      appBar: AppBar(title: Text(S.tr('无人推流直播'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_packaging.coverPath.isNotEmpty &&
              File(_packaging.coverPath).existsSync()) ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Image.file(File(_packaging.coverPath),
                  height: 140, width: double.infinity, fit: BoxFit.cover),
            ),
            const SizedBox(height: 12),
          ],
          Row(
            children: [
              Expanded(
                child: Text(S.tr('播单（按顺序推，播完自动下一条）'),
                      style: Theme.of(context).textTheme.titleMedium),
              ),
              OutlinedButton.icon(
                onPressed: _active
                    ? null
                    : () async {
                        await Navigator.of(context).push(
                          MaterialPageRoute(
                              builder: (_) => const PackagingPage()),
                        );
                        final v = await PackagingStore.load();
                        if (mounted) setState(() => _packaging = v);
                      },
                icon: const Icon(Icons.brush_outlined),
                label: Text(S.tr('个人包装')),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_items.isEmpty)
            Text(S.tr('播单是空的：添加本地视频文件或 HLS 频道。'),
                style: Theme.of(context).textTheme.bodySmall),
          ReorderableListView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: _items.length,
            onReorderItem: _active
                ? (_, __) {}
                : (oldIndex, newIndex) {
                    setState(() {
                      final item = _items.removeAt(oldIndex);
                      _items.insert(newIndex, item);
                    });
                    _persist();
                  },
            itemBuilder: (ctx, i) {
              final item = _items[i];
              final isCurrent = _active && engine?.currentItem == item;
              return ListTile(
                key: ValueKey(item.id),
                leading: Icon(
                  item.kind == LoopItemKind.localFile
                      ? Icons.movie_outlined
                      : Icons.live_tv_outlined,
                  color: isCurrent ? Colors.red : null,
                ),
                title: Text(item.title,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(
                  item.status.isNotEmpty
                      ? item.status
                      : item.source,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    PopupMenuButton<LoopItemSlot>(
                      initialValue: item.slot,
                      enabled: !_active,
                      tooltip: S.tr('包装槽位'),
                      icon: Icon(
                        item.slot == LoopItemSlot.intro
                            ? Icons.start
                            : item.slot == LoopItemSlot.outro
                                ? Icons.flag_outlined
                                : Icons.more_horiz,
                        size: 20,
                      ),
                      onSelected: (v) {
                        setState(() => item.slot = v);
                        _persist();
                      },
                      itemBuilder: (_) => [
                        PopupMenuItem(
                            value: LoopItemSlot.none,
                            child: Text(S.tr('普通条目'))),
                        PopupMenuItem(
                            value: LoopItemSlot.intro,
                            child: Text(S.tr('设为片头'))),
                        PopupMenuItem(
                            value: LoopItemSlot.outro,
                            child: Text(S.tr('设为片尾'))),
                      ],
                    ),
                    Switch(
                      value: item.enabled,
                      onChanged: _active
                          ? null
                          : (v) {
                              setState(() => item.enabled = v);
                              _persist();
                            },
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline),
                      onPressed: _active
                          ? null
                          : () {
                              setState(() => _items.removeAt(i));
                              _persist();
                            },
                    ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: _active ? null : _addLocalFiles,
                icon: const Icon(Icons.folder_open_outlined),
                label: Text(S.tr('添加本地视频')),
              ),
              OutlinedButton.icon(
                onPressed: _active ? null : _addFolder,
                icon: const Icon(Icons.folder_outlined),
                label: Text(S.tr('添加文件夹（整批循环）')),
              ),
              OutlinedButton.icon(
                onPressed: _active ? null : _addHlsUrl,
                icon: const Icon(Icons.link),
                label: Text(S.tr('添加 HLS 频道')),
              ),
              OutlinedButton.icon(
                onPressed: _active ? null : _addFromRecent,
                icon: const Icon(Icons.history),
                label: Text(S.tr('从最近播放添加')),
              ),
            ],
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(S.tr('循环播放播单')),
            subtitle: Text(S.tr('关：整单播完自动停止')),
            value: _loop,
            onChanged: _active
                ? null
                : (v) {
                    setState(() => _loop = v);
                    _persist();
                  },
          ),
          const Divider(),
          Text(S.tr('推流通道（可同时推多个直播间）'),
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          for (var ti = 0; ti < _targets.length; ti++) ...[
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _targets[ti].presetId,
                    decoration: InputDecoration(
                      labelText: S.tr('平台'),
                      border: const OutlineInputBorder(),
                    ),
                    items: [
                      for (final preset in pushPresets)
                        DropdownMenuItem(
                          value: preset.id,
                          child: Text(S.tr(preset.name)),
                        ),
                    ],
                    onChanged: _active
                        ? null
                        : (v) {
                            if (v == null) return;
                            setState(() {
                              _targets[ti].presetId = v;
                              final preset =
                                  pushPresets.firstWhere((p) => p.id == v);
                              if (preset.server.isNotEmpty) {
                                _targets[ti].serverCtrl.text = preset.server;
                              }
                            });
                          },
                  ),
                ),
                if (_targets.length > 1)
                  IconButton(
                    icon: const Icon(Icons.remove_circle_outline),
                    onPressed: _active
                        ? null
                        : () => setState(() {
                              _targets.removeAt(ti).dispose();
                            }),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              S.tr(pushPresets
                  .firstWhere((p) => p.id == _targets[ti].presetId,
                      orElse: () => pushPresets.last)
                  .guidance),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _targets[ti].serverCtrl,
              enabled: !_active,
              decoration: InputDecoration(
                labelText: S.tr('推流服务器地址'),
                hintText: 'rtmp://…',
                border: const OutlineInputBorder(),
              ),
              keyboardType: TextInputType.url,
              autocorrect: false,
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _targets[ti].keyCtrl,
              enabled: !_active,
              obscureText: !_targets[ti].keyVisible,
              decoration: InputDecoration(
                labelText: S.tr('推流码'),
                helperText: S.tr('只保存在内存里，不会存到手机上'),
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  icon: Icon(_targets[ti].keyVisible
                      ? Icons.visibility_off
                      : Icons.visibility),
                  onPressed: () => setState(
                      () => _targets[ti].keyVisible = !_targets[ti].keyVisible),
                ),
              ),
              autocorrect: false,
            ),
            if (_active && session != null && ti < session.channels.length)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  session.channels[ti].live
                      ? S.tr('● {n} 推流中', {'n': session.channels[ti].name})
                      : S.tr('○ {n} 已断开，自动重连中：{e}', {
                          'n': session.channels[ti].name,
                          'e': session.channels[ti].status
                        }),
                  style: TextStyle(
                    color: session.channels[ti].live
                        ? Colors.green
                        : Theme.of(context).colorScheme.error,
                  ),
                ),
              ),
            const SizedBox(height: 16),
          ],
          OutlinedButton.icon(
            onPressed: _active
                ? null
                : () => setState(() => _targets.add(_TargetDraft())),
            icon: const Icon(Icons.add),
            label: Text(S.tr('添加推流通道')),
          ),
          const SizedBox(height: 16),
          if (_error != null) ...[
            Text(_error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
            const SizedBox(height: 12),
          ],
          if (_active && session != null && engine != null)
            Card(
              child: ListTile(
                leading: const Icon(Icons.fiber_manual_record,
                    color: Colors.red),
                title: Text(S.tr('无人推流中 {t} · 第 {n} 轮',
                    {
                      't': _formatDuration(session.liveDuration),
                      'n': '${engine.loopCount + 1}'
                    })),
                subtitle: Text(
                  '${engine.currentItem?.title ?? ''} · '
                  '${S.tr('本条已推 {t}', {'t': _formatDuration(engine.itemElapsed)})}\n'
                  '${session.targets.map((t) => '${t.name} ${t.target.masked}').join('\n')}',
                ),
              ),
            ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _active ? _stop : _start,
            icon: Icon(_active ? Icons.stop_circle_outlined : Icons.podcasts),
            label: Text(_active ? S.tr('停止推流') : S.tr('开始无人推流')),
          ),
          if (engine != null && engine.log.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text(S.tr('推流日志'),
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            for (final line in engine.log.reversed.take(20))
              Text(line, style: Theme.of(context).textTheme.bodySmall),
          ],
          const SizedBox(height: 20),
          Text(
            S.tr('说明：本地 H.264 + AAC 的 MP4/MOV 直接推；桌面版探测到本机 ffmpeg 时，其他格式/编码、大文件自动转码推，个人包装里开启后 Logo 作水印叠右上角（ffmpeg 放程序同目录或加入 PATH）。'
                '网络条目支持 TS 分段的 HLS 源，直播频道没有结束点会一直推。'
                '条目切换不是帧级无缝，会有短暂间隔。推流期间保持唤醒；'
                '安卓退后台仍可能被系统回收，建议保持 App 在前台。'
                '只推你有权分发的内容，直播平台对无人直播的规则由你自行遵守。'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
