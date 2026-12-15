import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/hls_recorder.dart' show StreamChannel;
import '../core/l10n.dart';
import '../core/license.dart';
import '../core/magnet_client.dart';
import '../core/magnet_local.dart';
import '../core/pricing.dart';
import 'stream_page.dart';

/// 磁力任务中心（默认路线，零配置）：内置 libtorrent 引擎本机
/// 下载，贴磁力 → 选文件 → 边下边播 → 媒体库。无需自建服务器。
/// 服务器下载（网关+qBittorrent）为可选高级项，仅在网关磁力
/// 已配置时从右上角进入。
///
/// 边界：只处理用户自己粘贴的磁力链接，不提供搜索/索引/推荐；
/// 文件只落本机。创建任务是注册版功能（防滥用），查看免费。
class MagnetPage extends StatefulWidget {
  const MagnetPage({super.key, this.initialMagnet});

  /// 从源流页识别到磁力链接时带入：进页自动走添加流程
  /// （合规确认与注册版门控仍在流程内，不绕过）。
  final String? initialMagnet;

  @override
  State<MagnetPage> createState() => _MagnetPageState();
}

class _MagnetPageState extends State<MagnetPage> {
  final TextEditingController _magnetCtrl = TextEditingController();
  Timer? _pollTimer;
  List<MagnetTask> _tasks = const [];
  List<LocalLibraryFile> _library = const [];
  int _usedBytes = 0;
  bool _gatewayMagnetAvailable = false;
  bool _loading = true;
  bool _adding = false;

  @override
  void initState() {
    super.initState();
    MagnetConsent.load();
    _boot();
    _pollTimer = Timer.periodic(
        const Duration(seconds: 2), (_) => _refresh(silent: true));
    final initial = widget.initialMagnet;
    if (initial != null && initial.isNotEmpty) {
      _magnetCtrl.text = initial;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _addFlow();
      });
    }
  }

  Future<void> _boot() async {
    await MagnetLocal.ensureStarted();
    // 高级入口只在网关磁力真配置好时出现，默认零配置不打扰。
    if (MagnetClient.backendConfigured) {
      final health = await MagnetClient.health();
      if (mounted && health != null && health.configured) {
        setState(() => _gatewayMagnetAvailable = true);
      }
    }
    await _refresh();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _magnetCtrl.dispose();
    super.dispose();
  }

  Future<void> _refresh({bool silent = false}) async {
    if (!MagnetLocal.available) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    final tasks = MagnetLocal.list();
    final library = await MagnetLocal.library();
    final used = await MagnetLocal.usedBytes();
    if (!mounted) return;
    setState(() {
      _tasks = tasks;
      _library = library;
      _usedBytes = used;
      _loading = false;
    });
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  void _showUpgradeDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('注册版功能')),
        content: Text(
          '${S.tr('创建磁力下载任务属于注册版功能；查看已有任务进度与媒体库免费。')}\n\n'
          '${S.tr('在「关于」页输入授权码即可解锁。')} '
          '${S.tr('一次性买断 {p}', {'p': Pricing.buyoutShort})}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(S.tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(S.tr('明白了')),
          ),
        ],
      ),
    );
  }

  Future<bool> _ensureConsent() async {
    await MagnetConsent.load();
    if (MagnetConsent.consented) return true;
    if (!mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('磁力下载确认')),
        content: Text(S.tr(
            '磁力任务只下载你自己粘贴的链接，下载在本机进行、文件只落本机。\n\n· 只下载你有权获取的内容，版权责任自负；\n· 本工具不提供资源搜索、索引或推荐，也不内置任何来源；\n· 做种默认分享率 1.0 或 24 小时先到为准，达到自动停止。')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(S.tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(S.tr('我已了解并同意')),
          ),
        ],
      ),
    );
    if (ok == true) await MagnetConsent.accept();
    return ok == true;
  }

  Future<void> _addFlow() async {
    final magnet = extractMagnetLink(_magnetCtrl.text);
    if (magnet == null) {
      _toast(S.tr('不是合法的磁力链接（需要 magnet:?xt=urn:btih:… 形态）'));
      return;
    }
    if (!MagnetLocal.available) {
      _toast(MagnetLocal.unavailableReason);
      return;
    }
    if (!License.canMagnet) {
      _showUpgradeDialog();
      return;
    }
    if (!await _ensureConsent() || !mounted) return;
    setState(() => _adding = true);
    try {
      final id = await MagnetLocal.add(magnet);
      _magnetCtrl.clear();
      await _refresh(silent: true);
      if (!mounted) return;
      _toast(magnetHasHttpsTracker(magnet)
          ? S.tr('任务已添加。提醒：该链接含 https tracker，精简引擎可能不支持，若长时间找不到做种者属正常（DHT 仍可用）。')
          : S.tr('任务已添加，正在获取元数据…'));
      final files = await _waitForFiles(id);
      if (!mounted) return;
      if (files == null) {
        _toast(S.tr('元数据还没到达（做种者少或网络慢），任务已暂停保留，稍后点任务的「文件」再选'));
        return;
      }
      await _selectFiles(id, files);
    } catch (e) {
      _toast('$e');
    } finally {
      if (mounted) setState(() => _adding = false);
      _refresh(silent: true);
    }
  }

  Future<List<MagnetFile>?> _waitForFiles(int id) async {
    var cancelled = false;
    final dialogFuture = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 16),
            Expanded(child: Text(S.tr('正在获取元数据（文件列表）…'))),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              cancelled = true;
              Navigator.pop(ctx);
            },
            child: Text(S.tr('稍后再选')),
          ),
        ],
      ),
    );
    List<MagnetFile>? result;
    for (var i = 0; i < 30 && !cancelled && mounted; i++) {
      final r = MagnetLocal.files(id);
      if (r.ready) {
        result = r.files;
        break;
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    if (mounted && !cancelled) {
      Navigator.of(context, rootNavigator: true).pop();
    }
    await dialogFuture;
    return cancelled ? null : result;
  }

  /// 文件选择：媒体默认勾选；每个媒体文件可直接边下边播。
  Future<void> _selectFiles(int id, List<MagnetFile> files) async {
    final checked = <int, bool>{
      for (final f in files) f.index: f.priority > 0 && f.isMedia,
    };
    if (checked.values.every((v) => !v)) {
      for (final f in files) {
        checked[f.index] = f.isMedia;
      }
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text(S.tr('选择要下载的文件')),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final f in files)
                  CheckboxListTile(
                    dense: true,
                    value: checked[f.index] ?? false,
                    onChanged: (v) =>
                        setLocal(() => checked[f.index] = v ?? false),
                    title: Text(f.name,
                        maxLines: 2, overflow: TextOverflow.ellipsis),
                    subtitle: Text(
                        '${_fmtBytes(f.size)} · ${(f.progress * 100).toStringAsFixed(0)}%'),
                    secondary: f.isMedia
                        ? IconButton(
                            icon: const Icon(Icons.play_arrow),
                            tooltip: S.tr('边下边播'),
                            onPressed: () {
                              Navigator.pop(ctx, false);
                              _playTaskFile(id, f);
                            },
                          )
                        : null,
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(S.tr('稍后再选')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(S.tr('开始下载')),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    await MagnetLocal.applySelection(
        id, [for (final f in files) checked[f.index] ?? false]);
    _toast(S.tr('已开始下载'));
    _refresh(silent: true);
  }

  Future<void> _playTaskFile(int id, MagnetFile f) async {
    // 边下边播先确保该文件在下载队列里。
    final r = MagnetLocal.files(id);
    if (r.ready) {
      await MagnetLocal.applySelection(id, [
        for (final e in r.files) e.index == f.index || e.priority > 0,
      ]);
    } else {
      await MagnetLocal.resume(id);
    }
    final url = await MagnetLocal.streamUrl(id, f);
    if (!mounted) return;
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => StreamPage(
        initialChannel: StreamChannel(name: f.name.split('/').last, url: url),
      ),
    ));
  }

  Future<void> _openFiles(MagnetTask t) async {
    final id = int.tryParse(t.hash) ?? -1;
    final r = MagnetLocal.files(id);
    if (!mounted) return;
    if (!r.ready) {
      _toast(S.tr('元数据还没到达，稍后再试'));
      return;
    }
    await _selectFiles(id, r.files);
  }

  Future<void> _delete(MagnetTask t) async {
    final id = int.tryParse(t.hash) ?? -1;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('删除任务')),
        content: Text(t.name, maxLines: 3, overflow: TextOverflow.ellipsis),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(S.tr('取消')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'delete'),
            child: Text(S.tr('只删任务')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'deleteFiles'),
            child: Text(S.tr('连文件一起删')),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return;
    await MagnetLocal.remove(id, deleteFiles: choice == 'deleteFiles');
    _refresh(silent: true);
  }

  void _playLibraryFile(LocalLibraryFile f) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => StreamPage(
        initialChannel: StreamChannel(
          name: f.name,
          url: Uri.file(f.path).toString(),
        ),
      ),
    ));
  }

  static String _fmtBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var v = bytes.toDouble();
    var i = 0;
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    return '${v.toStringAsFixed(v >= 100 ? 0 : 1)} ${units[i]}';
  }

  static String _fmtEta(int sec) {
    if (sec <= 0 || sec >= 8640000) return '—';
    if (sec < 60) return '${sec}s';
    if (sec < 3600) return '${sec ~/ 60}m';
    return '${sec ~/ 3600}h${(sec % 3600) ~/ 60}m';
  }

  String _stateLabel(MagnetTask t) {
    switch (t.state) {
      case 'downloading':
        return S.tr('下载中');
      case 'metaDL':
        return S.tr('获取元数据中');
      case 'pausedDL':
        return S.tr('已暂停');
      case 'uploading':
        return S.tr('做种中');
      case 'pausedUP':
        return S.tr('已完成');
      case 'checkingDL':
        return S.tr('校验中');
      case 'error':
        return S.tr('出错（文件缺失或磁盘问题）');
      default:
        return t.state;
    }
  }

  Widget _taskCard(MagnetTask t) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final id = int.tryParse(t.hash) ?? -1;
    final pct = (t.progress * 100).clamp(0, 100).toStringAsFixed(1);
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    t.name.isEmpty ? S.tr('获取元数据中') : t.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                IconButton(
                  icon: Icon(t.isPaused ? Icons.play_arrow : Icons.pause),
                  tooltip: t.isPaused ? S.tr('继续') : S.tr('暂停'),
                  onPressed: () async {
                    if (t.isPaused) {
                      await MagnetLocal.resume(id);
                    } else {
                      await MagnetLocal.pause(id);
                    }
                    _refresh(silent: true);
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.folder_open_outlined),
                  tooltip: S.tr('文件'),
                  onPressed: () => _openFiles(t),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline),
                  tooltip: S.tr('删除'),
                  onPressed: () => _delete(t),
                ),
              ],
            ),
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: t.progress.clamp(0.0, 1.0),
              minHeight: 6,
              borderRadius: BorderRadius.circular(3),
            ),
            const SizedBox(height: 8),
            Text(
              '${_stateLabel(t)} · $pct% · '
              '${_fmtBytes(t.downloaded)} / ${_fmtBytes(t.size)}'
              '${t.isComplete ? '' : ' · ↓${_fmtBytes(t.dlSpeed)}/s · ${S.tr('剩余')} ${_fmtEta(t.etaSec)}'}'
              ' · ↑${_fmtBytes(t.upSpeed)}/s'
              ' · ${S.tr('分享率')} ${t.ratio.toStringAsFixed(2)}'
              ' · ${S.tr('做种者')} ${t.numSeeds}',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: cs.onSurfaceVariant, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          S.tr('磁力任务'),
          style: theme.textTheme.titleMedium
              ?.copyWith(fontSize: 17, fontWeight: FontWeight.w600),
        ),
        actions: [
          if (_gatewayMagnetAvailable)
            IconButton(
              icon: const Icon(Icons.dns_outlined),
              tooltip: S.tr('服务器下载（高级）'),
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const GatewayMagnetPage(),
              )),
            ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: S.tr('刷新'),
            onPressed: () => _refresh(),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () => _refresh(),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _magnetCtrl,
                      minLines: 1,
                      maxLines: 3,
                      decoration: InputDecoration(
                        labelText: S.tr('磁力链接'),
                        hintText: 'magnet:?xt=urn:btih:…',
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          icon: const Icon(Icons.content_paste),
                          tooltip: S.tr('粘贴'),
                          onPressed: () async {
                            final data =
                                await Clipboard.getData(Clipboard.kTextPlain);
                            final text = data?.text ?? '';
                            if (text.isNotEmpty) {
                              setState(() => _magnetCtrl.text = text);
                            }
                          },
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    onPressed: _adding ? null : _addFlow,
                    child: Text(_adding ? S.tr('添加中…') : S.tr('添加')),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                S.tr('内置引擎本机下载、边下边播，无需自建服务器；只处理你自己粘贴的链接，文件只落本机。'),
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: cs.onSurfaceVariant, height: 1.5),
              ),
            ),
            if (!License.canMagnet)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Text(
                  S.tr('创建磁力下载任务属于注册版功能；查看已有任务进度与媒体库免费。'),
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            if (_usedBytes > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Text(
                  S.tr('本机磁力文件占用 {s}（删任务时选「连文件一起删」可清理）',
                      {'s': _fmtBytes(_usedBytes)}),
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            if (!_loading && !MagnetLocal.available)
              Card(
                margin: const EdgeInsets.all(16),
                color: cs.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    children: [
                      Icon(Icons.error_outline, color: cs.onErrorContainer),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          MagnetLocal.unavailableReason,
                          style: TextStyle(
                              color: cs.onErrorContainer, height: 1.5),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(32),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_tasks.isEmpty && MagnetLocal.available)
              Padding(
                padding: const EdgeInsets.all(32),
                child: Center(
                  child: Text(
                    S.tr('还没有下载任务，贴一条磁力链接开始'),
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              ),
            for (final t in _tasks) _taskCard(t),
            if (_library.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
                child: Text(
                  S.tr('媒体库（已下载文件）'),
                  style: theme.textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              for (final f in _library)
                ListTile(
                  leading: const Icon(Icons.movie_outlined),
                  title:
                      Text(f.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                  subtitle: Text(_fmtBytes(f.size)),
                  trailing: IconButton(
                    icon: const Icon(Icons.play_arrow),
                    tooltip: S.tr('播放'),
                    onPressed: () => _playLibraryFile(f),
                  ),
                  onTap: () => _playLibraryFile(f),
                ),
            ],
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

/// 服务器下载（高级，可选）：贴磁力 → 自建网关转交用户自己的
/// qBittorrent 下载。默认路线是本机内置引擎（零配置，见
/// [MagnetPage]）；本页只在用户已配置解析网关且网关磁力可用时
/// 从磁力页右上角进入，不再是默认路径。
class GatewayMagnetPage extends StatefulWidget {
  const GatewayMagnetPage({super.key});

  @override
  State<GatewayMagnetPage> createState() => _GatewayMagnetPageState();
}

class _GatewayMagnetPageState extends State<GatewayMagnetPage> {
  final TextEditingController _magnetCtrl = TextEditingController();
  Timer? _pollTimer;
  List<MagnetTask> _tasks = const [];
  List<LibraryFile> _library = const [];
  MagnetHealth? _health;
  String? _error;
  String _errorGuidance = '';
  bool _loading = true;
  bool _adding = false;

  @override
  void initState() {
    super.initState();
    MagnetConsent.load();
    _refresh();
    _pollTimer = Timer.periodic(
        const Duration(seconds: 3), (_) => _refresh(silent: true));
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _magnetCtrl.dispose();
    super.dispose();
  }

  Future<void> _refresh({bool silent = false}) async {
    if (!MagnetClient.backendConfigured) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = S.tr('尚未配置解析服务，磁力任务需要自建网关');
        _errorGuidance = S.tr(
            '先在「设置 → 解析服务」填你的自建网关地址（如 http://192.168.0.1:8090），网关再连你自己的 qBittorrent。');
      });
      return;
    }
    try {
      final tasks = await MagnetClient.list();
      List<LibraryFile> library = _library;
      try {
        library = await MagnetClient.library();
      } on MagnetException {
        // 媒体库未配置下载目录时任务列表照常可用，不连带报错
      }
      final health = await MagnetClient.health();
      if (!mounted) return;
      setState(() {
        _tasks = tasks;
        _library = library;
        _health = health;
        _loading = false;
        _error = null;
        _errorGuidance = '';
      });
    } on MagnetException catch (e) {
      if (!mounted) return;
      // 轮询失败保留旧列表，只在首次/手动刷新时亮错误区
      if (!silent || _tasks.isEmpty) {
        setState(() {
          _loading = false;
          _error = e.message;
          _errorGuidance = e.guidance;
        });
      }
    }
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  void _showUpgradeDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('注册版功能')),
        content: Text(
          '${S.tr('创建磁力下载任务属于注册版功能；查看已有任务进度与媒体库免费。')}\n\n'
          '${S.tr('在「关于」页输入授权码即可解锁。')} '
          '${S.tr('一次性买断 {p}', {'p': Pricing.buyoutShort})}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(S.tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(S.tr('明白了')),
          ),
        ],
      ),
    );
  }

  Future<bool> _ensureConsent() async {
    await MagnetConsent.load();
    if (MagnetConsent.consented) return true;
    if (!mounted) return false;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('磁力下载确认')),
        content: Text(S.tr(
            '磁力任务只下载你自己粘贴的链接，下载发生在你自己的服务器上。\n\n· 只下载你有权获取的内容，版权责任自负；\n· 本工具不提供资源搜索、索引或推荐，也不内置任何来源；\n· 做种默认分享率 1.0 或 24 小时先到为准，可在 qBittorrent 里调整。')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(S.tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(S.tr('我已了解并同意')),
          ),
        ],
      ),
    );
    if (ok == true) await MagnetConsent.accept();
    return ok == true;
  }

  /// 添加流程：注册版门控 → 合规确认（首次）→ 网关添加（先暂停）
  /// → 轮询元数据 → 选文件 → 应用勾选并开始下载。
  Future<void> _addFlow() async {
    final magnet = extractMagnetLink(_magnetCtrl.text);
    if (magnet == null) {
      _toast(S.tr('不是合法的磁力链接（需要 magnet:?xt=urn:btih:… 形态）'));
      return;
    }
    if (!License.canMagnet) {
      _showUpgradeDialog();
      return;
    }
    if (!await _ensureConsent() || !mounted) return;
    setState(() => _adding = true);
    try {
      final hash = await MagnetClient.add(magnet);
      _magnetCtrl.clear();
      await _refresh(silent: true);
      if (!mounted) return;
      _toast(magnetHasHttpsTracker(magnet)
          ? S.tr('任务已添加。提醒：该链接含 https tracker，精简引擎可能不支持，若长时间找不到做种者属正常（DHT 仍可用）。')
          : S.tr('任务已添加，正在获取元数据…'));
      final files = await _waitForFiles(hash);
      if (!mounted) return;
      if (files == null) {
        _toast(S.tr('元数据还没到达（做种者少或网络慢），任务已暂停保留，稍后点任务的「文件」再选'));
        return;
      }
      await _selectFiles(hash, files);
    } on MagnetException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _errorGuidance = e.guidance;
      });
    } finally {
      if (mounted) setState(() => _adding = false);
      _refresh(silent: true);
    }
  }

  /// 轮询文件列表等元数据（最多约 60 秒）；用户可取消等待，
  /// 任务保持暂停、之后可从任务卡片再选文件。
  Future<List<MagnetFile>?> _waitForFiles(String hash) async {
    var cancelled = false;
    final dialogFuture = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 16),
            Expanded(child: Text(S.tr('正在获取元数据（文件列表）…'))),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              cancelled = true;
              Navigator.pop(ctx);
            },
            child: Text(S.tr('稍后再选')),
          ),
        ],
      ),
    );
    List<MagnetFile>? result;
    for (var i = 0; i < 30 && !cancelled && mounted; i++) {
      try {
        final r = await MagnetClient.files(hash);
        if (r.ready) {
          result = r.files;
          break;
        }
      } on MagnetException {
        break;
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    if (mounted && !cancelled) {
      Navigator.of(context, rootNavigator: true).pop();
    }
    await dialogFuture;
    return cancelled ? null : result;
  }

  /// 文件选择：媒体文件默认勾选，样本/说明默认不勾；
  /// 确认后未勾选设为跳过（priority 0），并开始下载。
  Future<void> _selectFiles(String hash, List<MagnetFile> files) async {
    final checked = <int, bool>{
      for (final f in files) f.index: f.isMedia,
    };
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text(S.tr('选择要下载的文件')),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final f in files)
                  CheckboxListTile(
                    dense: true,
                    value: checked[f.index] ?? false,
                    onChanged: (v) =>
                        setLocal(() => checked[f.index] = v ?? false),
                    title: Text(f.name,
                        maxLines: 2, overflow: TextOverflow.ellipsis),
                    subtitle: Text(_fmtBytes(f.size)),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(S.tr('稍后再选')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(S.tr('开始下载')),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) {
      if (mounted) _toast(S.tr('任务保持暂停，点任务的「文件」可再选'));
      return;
    }
    try {
      final skip = [
        for (final f in files)
          if (!(checked[f.index] ?? false)) f.index,
      ];
      final take = [
        for (final f in files)
          if (checked[f.index] ?? false) f.index,
      ];
      if (skip.isNotEmpty) {
        await MagnetClient.control(hash, 'filePrio',
            fileIds: skip, priority: 0);
      }
      if (take.isNotEmpty) {
        await MagnetClient.control(hash, 'filePrio',
            fileIds: take, priority: 1);
      }
      await MagnetClient.control(hash, 'resume');
      _toast(S.tr('已开始下载'));
    } on MagnetException catch (e) {
      _toast(e.toString());
    }
    _refresh(silent: true);
  }

  Future<void> _openFiles(MagnetTask task) async {
    try {
      final r = await MagnetClient.files(task.hash);
      if (!mounted) return;
      if (!r.ready) {
        _toast(S.tr('元数据还没到达，稍后再试'));
        return;
      }
      await _selectFiles(task.hash, r.files);
    } on MagnetException catch (e) {
      _toast(e.toString());
    }
  }

  Future<void> _control(MagnetTask task, String action) async {
    try {
      await MagnetClient.control(task.hash, action);
    } on MagnetException catch (e) {
      _toast(e.toString());
    }
    _refresh(silent: true);
  }

  Future<void> _delete(MagnetTask task) async {
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('删除任务')),
        content: Text(task.name, maxLines: 3, overflow: TextOverflow.ellipsis),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(S.tr('取消')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'delete'),
            child: Text(S.tr('只删任务')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'deleteFiles'),
            child: Text(S.tr('连文件一起删')),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return;
    await _control(task, choice);
  }

  void _playLibraryFile(LibraryFile f) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => StreamPage(
        initialChannel: StreamChannel(
          name: f.name,
          url: MagnetClient.libraryFileUrl(f.id),
        ),
      ),
    ));
  }

  static String _fmtBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var v = bytes.toDouble();
    var i = 0;
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    return '${v.toStringAsFixed(v >= 100 ? 0 : 1)} ${units[i]}';
  }

  static String _fmtEta(int sec) {
    if (sec <= 0 || sec >= 8640000) return '—';
    if (sec < 60) return '${sec}s';
    if (sec < 3600) return '${sec ~/ 60}m';
    return '${sec ~/ 3600}h${(sec % 3600) ~/ 60}m';
  }

  String _stateLabel(MagnetTask t) {
    switch (t.state) {
      case 'downloading':
      case 'forcedDL':
        return S.tr('下载中');
      case 'metaDL':
        return S.tr('获取元数据中');
      case 'stalledDL':
        return S.tr('等待做种者');
      case 'pausedDL':
      case 'stoppedDL':
        return S.tr('已暂停');
      case 'uploading':
      case 'forcedUP':
        return S.tr('做种中');
      case 'stalledUP':
        return S.tr('做种中（无人下载）');
      case 'pausedUP':
      case 'stoppedUP':
        return S.tr('已完成');
      case 'checkingDL':
      case 'checkingUP':
      case 'checkingResumeData':
        return S.tr('校验中');
      case 'queuedDL':
      case 'queuedUP':
        return S.tr('排队中');
      case 'error':
      case 'missingFiles':
        return S.tr('出错（文件缺失或磁盘问题）');
      default:
        return t.state;
    }
  }

  Widget _taskCard(MagnetTask t) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final pct = (t.progress * 100).clamp(0, 100).toStringAsFixed(1);
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    t.name.isEmpty ? t.hash : t.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                IconButton(
                  icon: Icon(t.isPaused ? Icons.play_arrow : Icons.pause),
                  tooltip: t.isPaused ? S.tr('继续') : S.tr('暂停'),
                  onPressed: () => _control(t, t.isPaused ? 'resume' : 'pause'),
                ),
                IconButton(
                  icon: const Icon(Icons.folder_open_outlined),
                  tooltip: S.tr('文件'),
                  onPressed: () => _openFiles(t),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline),
                  tooltip: S.tr('删除'),
                  onPressed: () => _delete(t),
                ),
              ],
            ),
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: t.progress.clamp(0.0, 1.0),
              minHeight: 6,
              borderRadius: BorderRadius.circular(3),
            ),
            const SizedBox(height: 8),
            Text(
              '${_stateLabel(t)} · $pct% · '
              '${_fmtBytes(t.downloaded)} / ${_fmtBytes(t.size)}'
              '${t.isComplete ? '' : ' · ↓${_fmtBytes(t.dlSpeed)}/s · ${S.tr('剩余')} ${_fmtEta(t.etaSec)}'}'
              ' · ↑${_fmtBytes(t.upSpeed)}/s'
              ' · ${S.tr('分享率')} ${t.ratio.toStringAsFixed(2)}',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: cs.onSurfaceVariant, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }

  Widget _libraryTile(LibraryFile f) {
    return ListTile(
      leading: Icon(
        f.kind == 'audio'
            ? Icons.audiotrack_outlined
            : f.kind == 'subtitle'
                ? Icons.subtitles_outlined
                : Icons.movie_outlined,
      ),
      title: Text(f.name, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(_fmtBytes(f.size)),
      trailing: f.playable
          ? IconButton(
              icon: const Icon(Icons.play_arrow),
              tooltip: S.tr('播放'),
              onPressed: () => _playLibraryFile(f),
            )
          : null,
      onTap: f.playable ? () => _playLibraryFile(f) : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final health = _health;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          S.tr('服务器下载（高级）'),
          style: theme.textTheme.titleMedium
              ?.copyWith(fontSize: 17, fontWeight: FontWeight.w600),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: S.tr('刷新'),
            onPressed: () => _refresh(),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () => _refresh(),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _magnetCtrl,
                      minLines: 1,
                      maxLines: 3,
                      decoration: InputDecoration(
                        labelText: S.tr('磁力链接'),
                        hintText: 'magnet:?xt=urn:btih:…',
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          icon: const Icon(Icons.content_paste),
                          tooltip: S.tr('粘贴'),
                          onPressed: () async {
                            final data =
                                await Clipboard.getData(Clipboard.kTextPlain);
                            final text = data?.text ?? '';
                            if (text.isNotEmpty) {
                              setState(() => _magnetCtrl.text = text);
                            }
                          },
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    onPressed: _adding ? null : _addFlow,
                    child: Text(_adding ? S.tr('添加中…') : S.tr('添加')),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                S.tr('下载发生在你自己的服务器（qBittorrent）上，文件不出你的网络；只处理你自己粘贴的链接。'),
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: cs.onSurfaceVariant, height: 1.5),
              ),
            ),
            if (!License.canMagnet)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Text(
                  S.tr('创建磁力下载任务属于注册版功能；查看已有任务进度与媒体库免费。'),
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            if (health != null && health.diskFreeBytes != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Text(
                  S.tr('服务器磁盘剩余 {s}', {'s': _fmtBytes(health.diskFreeBytes!)}),
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            if (_error != null)
              Card(
                margin: const EdgeInsets.all(16),
                color: cs.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.error_outline, color: cs.onErrorContainer),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _error!,
                              style: TextStyle(
                                  color: cs.onErrorContainer,
                                  fontWeight: FontWeight.w600),
                            ),
                          ),
                        ],
                      ),
                      if (_errorGuidance.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Text(
                          _errorGuidance,
                          style: TextStyle(
                              color: cs.onErrorContainer, height: 1.5),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(32),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_tasks.isEmpty && _error == null)
              Padding(
                padding: const EdgeInsets.all(32),
                child: Center(
                  child: Text(
                    S.tr('还没有下载任务，贴一条磁力链接开始'),
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
              ),
            for (final t in _tasks) _taskCard(t),
            if (_library.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
                child: Text(
                  S.tr('媒体库（已下载文件）'),
                  style: theme.textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              for (final f in _library) _libraryTile(f),
            ],
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}
