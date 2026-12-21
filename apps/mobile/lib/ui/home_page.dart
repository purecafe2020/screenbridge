import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../core/adb_bridge.dart';
import '../core/app_data.dart';
import '../core/app_theme.dart';
import '../core/disclaimer.dart';

import '../core/parse_backend.dart';
import '../core/play_history.dart';
import '../core/stream_player.dart';
import '../core/updater.dart';
import 'about_page.dart';
import 'device_page.dart';
import 'guide_page.dart';
import 'loop_push_page.dart';
import 'magnet_page.dart';
import 'profile_page.dart';
import 'self_host_guide.dart';
import 'settings_page.dart';
import 'stream_page.dart';
import '../core/l10n.dart';
import '../core/obs_relay.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final AdbBridge _api = AdbBridge();

  List<AdbDevice> _devices = const [];
  SavedDevice? _lastDevice;
  bool _scanning = false;
  String? _status;
  Timer? _poll;

  /// 自建解析后端探活结果：null=未配置或还没查完，true/false 如实显示。
  bool? _backendOnline;
  bool _checkingBackend = false;

  @override
  void initState() {
    super.initState();
    // 启动即加载上次设备并自动发现，省掉用户等待 30 秒手动扫描
    _loadLastDevice();
    _scan();
    _checkBackend();
    Disclaimer.shouldShow().then((show) {
      if (show && mounted) Disclaimer.show(context, onAccepted: () {});
    });
    // 便携模式回退提示：检测到 portable.txt 但目录不可写、已回退
    // 系统目录时明说，别让用户以为数据在 portable-data/ 里。
    if (AppData.portableFallbackReason != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(S.tr(
              '检测到 portable.txt，但程序目录不可写，数据已回退到系统目录。请把程序移到可写文件夹（如桌面/文档）再运行。')),
          duration: const Duration(seconds: 8),
        ));
      });
    }
    // 延迟检查更新，避免和发现/连接抢资源；失败时会静默跳过
    Future<void>.delayed(const Duration(seconds: 4), () {
      if (!mounted) return;
      Updater.checkAndPrompt(context);
    });
  }

  Future<void> _loadLastDevice() async {
    try {
      final d = await _api.lastDevice();
      if (!mounted) return;
      setState(() => _lastDevice = d);
    } catch (_) {}
  }

  @override
  void dispose() {
    _poll?.cancel();
    _api.stopDiscovery();
    super.dispose();
  }

  // -------------------------------------------------------------------------
  // 发现
  // -------------------------------------------------------------------------

  Future<void> _scan() async {
    if (Platform.isWindows) {
      setState(() {
        _scanning = false;
        _status = S.tr('桌面版暂不支持自动发现，请点右下角「手动连接」输入电视 IP');
      });
      return;
    }

    setState(() {
      _scanning = true;
      _devices = const [];
      _status = S.tr('正在搜索无线调试设备…');
    });

    try {
      await _api.startDiscovery();
    } on AdbException catch (e) {
      setState(() {
        _scanning = false;
        _status = e.message;
      });
      return;
    }

    // 轮询 30 秒：mDNS 是一条条冒出来的，不能只取一次快照
    var ticks = 0;
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(milliseconds: 1200), (t) async {
      ticks++;
      if (!mounted) {
        t.cancel();
        return;
      }
      try {
        final result = await _api.devices();
        if (!mounted) return;
        setState(() {
          _devices = result.devices;
          if (result.devices.isEmpty) {
            _status = S.tr('搜索中…（{s}）', {'s': result.status});
          } else {
            _status = null;
          }
        });
      } catch (_) {
        // 单次轮询失败忽略
      }

      if (ticks >= 25) {
        t.cancel();
        if (!mounted) return;
        setState(() {
          _scanning = false;
          if (_devices.isEmpty) {
            _status = S.tr(
                '没有发现设备。\n\n请确认：\n1. 电视已开启「无线调试」\n2. 手机与电视连在同一个 Wi-Fi\n3. 路由器未开启 AP 隔离\n\n仍搜不到可点右下角手动连接。');
          }
        });
      }
    });
  }

  // -------------------------------------------------------------------------
  // 配对
  // -------------------------------------------------------------------------

  Future<String?> _askPairingCode(AdbDevice device) {
    final controller = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('输入电视上的配对码')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(S.tr(
                '电视屏幕「无线调试」页面显示的 6 位数字。\n地址：{ep}', {'ep': device.endpoint})),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              keyboardType: TextInputType.number,
              maxLength: 6,
              decoration: InputDecoration(
                labelText: S.tr('配对码'),
                counterText: '',
                hintText: '000000',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: Text(S.tr('取消'))),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: Text(S.tr('配对')),
          ),
        ],
      ),
    );
  }

  Future<void> _pairAndConnect(AdbDevice device) async {
    final code = await _askPairingCode(device);
    if (code == null || code.length != 6) return;

    setState(() => _scanning = true);
    try {
      await _api.pair(device.host, device.port, code);
      _toast(S.tr('配对成功，正在查找可连接端口…'));

      final target = await _awaitConnectEndpoint(device.host);
      if (target == null) {
        _toast(S.tr('配对成功，但未自动发现可连接端口，请手动输入 IP'));
        return;
      }
      _openDevice(target);
    } on AdbException catch (e) {
      _toast(e.message);
    } catch (e) {
      _toast(S.tr('配对失败：{e}', {'e': '$e'}));
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  /// 配对成功后，Android 11+ 会新暴露一个 `_adb-tls-connect._tcp` 端点。
  /// 它和配对端口不是同一个端口，必须重新发现。
  Future<AdbDevice?> _awaitConnectEndpoint(String host) async {
    for (var i = 0; i < 15; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 800));
      try {
        final result = await _api.devices();
        for (final d in result.devices) {
          if (!d.isPairing && d.host == host) return d;
        }
      } catch (_) {}
    }
    return null;
  }

  // -------------------------------------------------------------------------
  // 配对（桌面端）
  // -------------------------------------------------------------------------

  Future<void> _showPairDialog() async {
    final hostCtrl = TextEditingController();
    final portCtrl = TextEditingController(text: '5555');
    final codeCtrl = TextEditingController();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('配对新设备')),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(S.tr(
                  '电视上：开发者选项 → 无线调试 →「使用配对码配对设备」，会显示一对 IP、端口和 6 位码。\n\n填到下面完成配对后，再用「手动连接」填电视无线调试主页显示的连接端口。')),
              const SizedBox(height: 12),
              TextField(
                controller: hostCtrl,
                decoration: InputDecoration(labelText: S.tr('IP 地址')),
              ),
              TextField(
                controller: portCtrl,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(labelText: S.tr('配对端口')),
              ),
              TextField(
                controller: codeCtrl,
                keyboardType: TextInputType.number,
                maxLength: 6,
                decoration: InputDecoration(
                  labelText: S.tr('6 位配对码'),
                  counterText: '',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(S.tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(S.tr('配对')),
          ),
        ],
      ),
    );

    if (ok != true || !mounted) return;
    final host = hostCtrl.text.trim();
    final port = int.tryParse(portCtrl.text.trim()) ?? 0;
    final code = codeCtrl.text.trim();
    if (host.isEmpty || port == 0 || code.length != 6) {
      _toast(S.tr('请填写 IP、配对端口和 6 位配对码'));
      return;
    }

    _toast(S.tr('正在配对…'));
    try {
      await _api.pair(host, port, code);
      _toast(S.tr('配对成功！现在点「手动连接」，填电视无线调试页的连接端口'));
    } on AdbException catch (e) {
      _toast(e.message);
    }
  }

  // -------------------------------------------------------------------------
  // 手动连接
  // -------------------------------------------------------------------------

  /// 跳转到统一设置页（语言/授权/水印/客服）。
  Future<void> _showSettings() async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => const SettingsPage(),
    ));
    // 设置里可能改了解析服务地址，回来重新探活刷新状态
    if (mounted) _checkBackend();
  }

  /// 自建解析后端探活（轻量 /health，3 秒超时）。未配置不查。
  Future<void> _checkBackend() async {
    if (!ParseBackend.configured) {
      if (mounted) setState(() => _backendOnline = null);
      return;
    }
    if (mounted) setState(() => _checkingBackend = true);
    final ok = await ParseBackend.checkHealth();
    if (!mounted) return;
    setState(() {
      _backendOnline = ok;
      _checkingBackend = false;
    });
  }

  /// 首页「自建配置」入口：未配置先看自建引导，已配置去设置改地址。
  Future<void> _openSelfHost() async {
    if (ParseBackend.configured) {
      await _showSettings();
    } else {
      await showSelfHostGuide(context);
      if (mounted) _checkBackend();
    }
  }

  /// 首页最近播放直达源流页并自动续播；回来刷新列表（可能已删除/更新断点）。
  Future<void> _openRecent(PlayHistoryEntry e) async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => StreamPage(initialEntry: e),
    ));
    if (mounted) setState(() {});
  }

  Future<void> _manualConnect() async {
    final controller = TextEditingController();
    final raw = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('手动连接')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(S.tr(
                '输入电视 IP，端口留空默认 5555。\n\n注意：不要填「使用配对码配对设备」那个端口，\n那是配对用的，不能用来连接。')),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              decoration: InputDecoration(
                labelText: S.tr('IP[:端口]'),
                hintText: '192.168.1.23',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: Text(S.tr('取消'))),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: Text(S.tr('连接')),
          ),
        ],
      ),
    );

    if (raw == null || raw.isEmpty) return;
    final parts = raw.split(':');
    final host = parts.first;
    final port = parts.length > 1 ? (int.tryParse(parts[1]) ?? 5555) : 5555;
    _openDevice(AdbDevice(
        name: host,
        host: host,
        port: port,
        kind: 'connect',
        service: 'manual'));
  }

  void _openDevice(AdbDevice device) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => DevicePage(host: device.host, port: device.port),
    ));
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
    final pairing = _devices.where((d) => d.isPairing).toList();
    final connectable = _devices.where((d) => !d.isPairing).toList();
    final cs = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Text('ScreenBridge',
            style: Theme.of(context)
                .textTheme
                .titleMedium
                ?.copyWith(fontSize: 17, fontWeight: FontWeight.w600)),
        actions: [
          const ThemeToggleButton(),
          IconButton(
            tooltip: S.tr('我的'),
            onPressed: () {
              Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const ProfilePage(),
              ));
            },
            icon: const Icon(Icons.account_circle_outlined),
          ),
          IconButton(
            tooltip: S.tr('设置'),
            onPressed: _showSettings,
            icon: const Icon(Icons.settings_outlined),
          ),
          // 次要入口收进溢出菜单：配对（桌面）/指南/重新扫描/关于，功能不丢。
          PopupMenuButton<String>(
            tooltip: S.tr('更多'),
            icon: const Icon(Icons.more_vert),
            onSelected: (v) {
              switch (v) {
                case 'pair':
                  _showPairDialog();
                case 'guide':
                  Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => const GuidePage(),
                  ));
                case 'rescan':
                  if (!_scanning) _scan();
                case 'about':
                  Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => const AboutPage(),
                  ));
              }
            },
            itemBuilder: (_) => [
              if (Platform.isWindows)
                PopupMenuItem(value: 'pair', child: Text(S.tr('配对新设备'))),
              PopupMenuItem(value: 'guide', child: Text(S.tr('设备连接指南'))),
              PopupMenuItem(
                value: 'rescan',
                enabled: !_scanning,
                child: Text(S.tr('重新扫描')),
              ),
              PopupMenuItem(value: 'about', child: Text(S.tr('关于'))),
            ],
          ),
        ],
      ),
      floatingActionButton: _scanning
          ? null
          : FloatingActionButton.extended(
              onPressed: _manualConnect,
              icon: const Icon(Icons.edit_location_alt_outlined),
              label: Text(S.tr('手动连接')),
            ),
      body: Column(
        children: [
          if (_scanning) const LinearProgressIndicator(),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
              children: [
                _buildHero(),
                const SizedBox(height: 16),
                _buildTiles(),
                if (PlayHistory.items.isNotEmpty) _recentRow(),
                const SizedBox(height: 16),
                _selfHostCard(),
                const SizedBox(height: 8),
                if (_lastDevice != null) _lastDeviceCard(),
                if (_devices.isEmpty)
                  _emptyDevices(cs)
                else ...[
                  if (pairing.isNotEmpty)
                    _sectionHeader(S.tr('待配对'), S.tr('首次使用需要输入电视上的配对码')),
                  ...pairing.map(_deviceTile),
                  if (connectable.isNotEmpty)
                    _sectionHeader(S.tr('可直接连接'), S.tr('已配对过的设备')),
                  ...connectable.map(_deviceTile),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 极简 hero：原型标题 + 一行定位说明，不放与四宫格重复的按钮。
  Widget _buildHero() {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            S.tr('电视画面，一键到手机'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleLarge
                ?.copyWith(fontSize: 19, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          Text(
            S.tr('零安装抓大屏 · 源流解析 · OBS 交付'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
                fontSize: 12, color: theme.colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  /// 四宫格（2×2）优先入口：抓大屏 / 源流解析 / 推流 / 磁力。
  Widget _buildTiles() {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: _tile(
                icon: Icons.tv_outlined,
                label: S.tr('抓大屏'),
                subtitle: S.tr('截图 · 录像'),
                onTap: _onDirectMode,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _tile(
                icon: Icons.link,
                label: S.tr('源流解析'),
                subtitle: S.tr('贴链接即播'),
                onTap: () async {
                  await Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const StreamPage()),
                  );
                  // 源流页可能新增/更新最近播放，回来刷新
                  if (mounted) setState(() {});
                },
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: _tile(
                icon: Icons.cast_outlined,
                label: S.tr('推流'),
                subtitle: S.tr('OBS 交付优先'),
                onTap: _showPushSheet,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _tile(
                icon: Icons.hub_outlined,
                label: S.tr('磁力'),
                subtitle: S.tr('边下边播'),
                proBadge: true,
                onTap: () {
                  Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => const MagnetPage(),
                  ));
                },
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// 推流入口：OBS 交付为主（固定地址、换频道不用改 OBS），
  /// 官方 RTMP 播单推流为辅，排在后面。
  void _showPushSheet() {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.cast_connected),
              title: Text(S.tr('交付 OBS（推荐）')),
              subtitle: Text(S.tr('选一个频道播放，点捕获条「OBS」→「交付 OBS」复制固定地址 {u}，OBS 媒体源填一次即可',
                  {'u': ObsRelay.fixedObsUrl})),
              onTap: () async {
                Navigator.pop(ctx);
                await Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const StreamPage()),
                );
                if (mounted) setState(() {});
              },
            ),
            ListTile(
              leading: const Icon(Icons.playlist_play),
              title: Text(S.tr('播单推流（官方 RTMP）')),
              subtitle: Text(S.tr('无人直播，推到自己直播间的推流地址')),
              onTap: () {
                Navigator.pop(ctx);
                Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => const LoopPushPage(),
                ));
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _tile({
    required IconData icon,
    required String label,
    required String subtitle,
    required VoidCallback onTap,
    bool proBadge = false,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Material(
      color: cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          constraints: const BoxConstraints(minHeight: 92),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(icon, size: 20, color: cs.onSurface),
                  const Spacer(),
                  if (proBadge)
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: cs.inverseSurface,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        'Pro',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: cs.onInverseSurface,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelLarge
                    ?.copyWith(fontSize: 13, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall
                    ?.copyWith(fontSize: 11, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 无设备时的状态说明 + 扫描按钮（原空状态，收紧为卡片）。
  Widget _emptyDevices(ColorScheme cs) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        children: [
          Icon(Icons.tv_off_outlined, size: 40, color: cs.onSurfaceVariant),
          const SizedBox(height: 12),
          Text(
            _status ?? S.tr('在电视上打开「无线调试」，然后点下方按钮扫描'),
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(
                fontSize: 12, color: cs.onSurfaceVariant, height: 1.5),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _scanning ? null : _scan,
            icon: const Icon(Icons.wifi_find, size: 18),
            label: Text(_scanning ? S.tr('搜索中…') : S.tr('开始搜索')),
          ),
        ],
      ),
    );
  }

  /// 自建配置入口：显示解析后端配置与探活状态（不假装已连接）。
  Widget _selfHostCard() {
    final configured = ParseBackend.configured;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final (dotColor, status) = !configured
        ? (cs.onSurfaceVariant, S.tr('未配置，点此看自建引导'))
        : _checkingBackend
            ? (Colors.amber, S.tr('正在检查连接…'))
            : _backendOnline == true
                ? (Colors.green, S.tr('已连接 · {u}', {'u': ParseBackend.url}))
                : _backendOnline == false
                    ? (Colors.red, S.tr('连不上 · {u}', {'u': ParseBackend.url}))
                    : (cs.onSurfaceVariant, ParseBackend.url);
    return Material(
      color: cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        onTap: _openSelfHost,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Row(
            children: [
              Icon(Icons.dns_outlined, size: 20, color: cs.onSurface),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(S.tr('自建配置'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelLarge?.copyWith(
                            fontSize: 13, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                              color: dotColor, shape: BoxShape.circle),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            status,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                                fontSize: 11, color: cs.onSurfaceVariant),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (configured)
                IconButton(
                  tooltip: S.tr('重新检查'),
                  icon: const Icon(Icons.refresh, size: 18),
                  onPressed: _checkingBackend ? null : _checkBackend,
                ),
              Icon(Icons.chevron_right, size: 18, color: cs.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }

  /// 最近播放横排（首页快捷）：点一下直达源流页续播，长按删除。
  Widget _recentRow() {
    return Padding(
      padding: const EdgeInsets.only(top: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(children: [
              Expanded(child: Text(S.tr('最近播放'),
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Theme.of(context).colorScheme.onSurfaceVariant))),
              TextButton(
                onPressed: () async {
                  await PlayHistory.clear();
                  if (mounted) setState(() {});
                },
                child: Text(S.tr('清空')),
              ),
            ]),
          ),
          SizedBox(
            height: 36,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: PlayHistory.items.length,
              separatorBuilder: (_, __) => const SizedBox(width: 6),
              itemBuilder: (_, i) {
                final e = PlayHistory.items[i];
                final label = e.positionSec > 0
                    ? '${e.name} · ${formatPlaybackTime(Duration(seconds: e.positionSec))}'
                    : e.name;
                return InkWell(
                  onTap: () => _openRecent(e),
                  onLongPress: () async {
                    await PlayHistory.remove(e.url);
                    if (mounted) setState(() {});
                  },
                  child: Chip(
                    avatar: const Icon(Icons.play_arrow, size: 16),
                    label: Text(
                      label.length > 24 ? '${label.substring(0, 24)}…' : label,
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    deleteIcon: const Icon(Icons.close, size: 14),
                    onDeleted: () async {
                      await PlayHistory.remove(e.url);
                      if (mounted) setState(() {});
                    },
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    visualDensity: VisualDensity.compact,
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// 点「截图/录屏」卡片：有已保存设备就直接连，否则引导扫描
  void _onDirectMode() {
    if (_lastDevice != null) {
      _toast(S.tr('点下方「快速连接」进入电视截图/录屏'));
      return;
    }
    if (_devices.isNotEmpty) {
      _toast(S.tr('点下方设备列表进入电视截图/录屏'));
      return;
    }
    _scan();
    _toast(S.tr('正在搜索电视，连上后即可截图/录屏'));
  }

  Widget _lastDeviceCard() {
    final d = _lastDevice!;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Material(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: ListTile(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            leading: Icon(Icons.history, size: 20, color: cs.onSurface),
            title: Text(
              S.tr('快速连接 · {name}',
                  {'name': d.name.isEmpty ? d.endpoint : d.name}),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelLarge
                  ?.copyWith(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            subtitle: Text(d.endpoint,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall
                    ?.copyWith(fontSize: 11, color: cs.onSurfaceVariant)),
            onTap: () => _openDevice(AdbDevice(
              name: d.name,
              host: d.host,
              port: d.port,
              kind: 'connect',
              service: 'saved',
            )),
            trailing: IconButton(
              tooltip: S.tr('忘记此设备'),
              icon: const Icon(Icons.delete_outline, size: 20),
              onPressed: () async {
                await _api.forgetDevice(d.key);
                if (!mounted) return;
                setState(() => _lastDevice = null);
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _sectionHeader(String title, String subtitle) {
    return Padding(
      padding: const EdgeInsets.only(top: 20, bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context)
                  .textTheme
                  .labelLarge
                  ?.copyWith(fontSize: 13, fontWeight: FontWeight.w600)),
          const SizedBox(height: 2),
          Text(subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ],
      ),
    );
  }

  Widget _deviceTile(AdbDevice d) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: ListTile(
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            leading: Icon(d.isPairing ? Icons.link : Icons.tv_outlined,
                size: 20, color: cs.onSurface),
            title: Text(d.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelLarge
                    ?.copyWith(fontSize: 13, fontWeight: FontWeight.w600)),
            subtitle: Text('${d.endpoint} · ${d.service}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall
                    ?.copyWith(fontSize: 11, color: cs.onSurfaceVariant)),
            trailing:
                Icon(Icons.chevron_right, size: 18, color: cs.onSurfaceVariant),
            onTap: _scanning
                ? null
                : () async {
                    if (d.isPairing) {
                      await _pairAndConnect(d);
                    } else {
                      _openDevice(d);
                    }
                  },
          ),
        ),
      ),
    );
  }
}
