import 'dart:async';

import 'package:flutter/material.dart';

import '../core/adb_bridge.dart';
import '../core/license.dart';
import '../core/live_push.dart';
import '../core/pricing.dart';
import '../core/rtmp.dart';
import 'about_page.dart';
import 'loop_push_page.dart';
import 'rtmp_push_guide_dialog.dart';
import '../core/l10n.dart';

/// 直播推流页（v0.18）：
/// - 电视画面推流（免费）：把已连接电视的画面推到用户自己的直播间；
/// - 解析流转推（注册版）：把正在播放的解析直播流转推到用户自己的
///   RTMP 地址，只转推用户有权分发的内容，首次需合规确认。
///
/// 推流码只进内存、不落盘、界面默认隐藏；服务器地址会记住。
class LivePushPage extends StatefulWidget {
  const LivePushPage.tv({super.key})
      : kind = PushSourceKind.tvScreen,
        sourceUrl = null,
        sourceHeaders = const {},
        sourceName = '',
        startOffsetSec = 0,
        guideId = null;

  const LivePushPage.relay({
    super.key,
    required this.sourceUrl,
    this.sourceHeaders = const {},
    this.sourceName = '',
    this.startOffsetSec = 0,
    this.guideId,
  }) : kind = PushSourceKind.relayStream;

  final PushSourceKind kind;
  final String? sourceUrl;
  final Map<String, String> sourceHeaders;
  final String sourceName;

  /// 点播转推起始位置（秒，当前播放点）；直播忽略。
  final double startOffsetSec;

  /// OBS 面板选的官方平台 id（rtmp_push_guide 条目）；
  /// 非空时进页自动打开推流地址指南并展开该平台。
  final String? guideId;

  @override
  State<LivePushPage> createState() => _LivePushPageState();
}

class _LivePushPageState extends State<LivePushPage> {
  final TextEditingController _serverCtrl = TextEditingController();
  final TextEditingController _keyCtrl = TextEditingController();
  bool _keyVisible = false;
  LivePushSession? _session;
  Timer? _ticker;
  String? _error;

  bool get _isRelay => widget.kind == PushSourceKind.relayStream;

  @override
  void initState() {
    super.initState();
    _session = LivePushSession.active;
    PushTargetStore.loadServer().then((v) {
      if (mounted && v.isNotEmpty && _serverCtrl.text.isEmpty) {
        _serverCtrl.text = v;
      }
    });
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _session != null) setState(() {});
    });
    // 从 OBS 面板选了官方平台进来：直接展开该平台的
    // 推流地址获取指南，省得再点一次「如何获取」。
    if (widget.guideId != null && _session == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showGuide();
      });
    }
  }

  void _showGuide() {
    showRtmpPushGuide(
      context,
      initialEntryId: widget.guideId,
      onUse: (server, key) {
        if (server.isNotEmpty) _serverCtrl.text = server;
        if (key.isNotEmpty) _keyCtrl.text = key;
        setState(() => _error = null);
        _toast(S.tr('已填入推流地址'));
      },
    );
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _serverCtrl.dispose();
    _keyCtrl.dispose();
    super.dispose();
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _start() async {
    setState(() => _error = null);
    final RtmpTarget target;
    try {
      target = parseRtmpTarget(_serverCtrl.text, _keyCtrl.text);
    } on RtmpTargetException catch (e) {
      setState(() => _error = e.message);
      return;
    }
    if (_isRelay) {
      final gate = relayGate(
          isPro: License.isPro, consented: RelayConsent.consented);
      if (gate == RelayGate.needsPro) {
        _showUpgradeDialog();
        return;
      }
      if (gate == RelayGate.needsConsent) {
        final ok = await _showRelayConsent();
        if (!ok || !mounted) return;
      }
    }
    await PushTargetStore.saveServer(_serverCtrl.text);
    try {
      final session = _isRelay
          ? await LivePushSession.startRelay(
              target,
              sourceUrl: widget.sourceUrl!,
              sourceHeaders: widget.sourceHeaders,
              startOffsetSec: widget.startOffsetSec,
              onChanged: () {
                if (mounted) setState(() {});
              },
            )
          : await LivePushSession.startTvPush(
              target,
              adb: AdbBridge(),
              onChanged: () {
                if (mounted) setState(() {});
              },
            );
      if (!mounted) return;
      setState(() => _session = session);
      _toast(S.tr('已开始推流'));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _session = LivePushSession.active;
        _error = e is RtmpTargetException ? e.message : '$e';
      });
    }
  }

  Future<void> _stop() async {
    final session = _session ?? LivePushSession.active;
    await session?.stop(adb: AdbBridge());
    if (!mounted) return;
    setState(() {
      _session = null;
      _error = null;
    });
    _toast(S.tr('推流已停止'));
  }

  /// 转推首次合规确认：只转推自己有权分发的内容，责任自负。
  Future<bool> _showRelayConsent() async {
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('转推合规确认')),
        content: SingleChildScrollView(
          child: Text(S.tr(
              '转推是把你解析到的直播流，推送到你自己填写的 RTMP 地址（你自己的直播间）。\n\n'
              '请确认：\n'
              '· 只转推你有权分发的内容（你自己的直播、已获授权的内容）；\n'
              '· 未经授权转播他人直播内容可能侵犯版权，责任由你自行承担；\n'
              '· 本工具不提供任何直播源，也不与任何平台账号打通。\n\n'
              '点击「我确认」表示你已阅读并接受以上约定。')),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(S.tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(S.tr('我确认')),
          ),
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
          '${S.tr('把解析到的直播流转推到你自己的直播间，属于注册版功能。电视画面推流免费可用。')}\n\n'
          '${S.tr('在「关于」页输入授权码即可解锁。')} ${S.tr('一次性买断 {p}', {'p': Pricing.buyoutShort})}',
        ),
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

  String _formatDuration(Duration d) {
    final h = d.inHours;
    final m = (d.inMinutes % 60).toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final session = _session ?? LivePushSession.active;
    final phase = session?.state.phase ?? PushPhase.idle;
    final active = phase == PushPhase.connecting ||
        phase == PushPhase.live ||
        phase == PushPhase.stopping;
    return Scaffold(
      appBar: AppBar(
        title: Text(_isRelay ? S.tr('转推到我的直播间') : S.tr('电视画面推流')),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_isRelay && widget.sourceName.isNotEmpty)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.live_tv_outlined),
              title: Text(widget.sourceName),
              subtitle: Text(S.tr('转推你有权分发的内容到你自己的直播间')),
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: active ? null : _showGuide,
              icon: const Icon(Icons.help_outline, size: 18),
              label: Text(S.tr('如何获取推流地址')),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _serverCtrl,
            enabled: !active,
            decoration: InputDecoration(
              labelText: S.tr('推流服务器地址'),
              hintText: 'rtmp://…',
              helperText: S.tr('在你直播间后台的「开播设置」里获取'),
              border: const OutlineInputBorder(),
            ),
            keyboardType: TextInputType.url,
            autocorrect: false,
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _keyCtrl,
            enabled: !active,
            obscureText: !_keyVisible,
            decoration: InputDecoration(
              labelText: S.tr('推流码'),
              helperText: S.tr('只保存在内存里，不会存到手机上'),
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                icon: Icon(
                    _keyVisible ? Icons.visibility_off : Icons.visibility),
                onPressed: () => setState(() => _keyVisible = !_keyVisible),
              ),
            ),
            autocorrect: false,
          ),
          const SizedBox(height: 16),
          if (_error != null) ...[
            Text(_error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
            const SizedBox(height: 12),
          ],
          if (session != null && session.state.phase == PushPhase.error) ...[
            Text(session.state.errorMessage ?? '',
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
            const SizedBox(height: 12),
          ],
          if (active && session != null)
            Card(
              child: ListTile(
                leading: Icon(
                  phase == PushPhase.live
                      ? Icons.fiber_manual_record
                      : Icons.hourglass_top,
                  color: phase == PushPhase.live ? Colors.red : null,
                ),
                title: Text(phase == PushPhase.live
                    ? S.tr('推流中 {t}',
                        {'t': _formatDuration(session.liveDuration)})
                    : S.tr('正在连接推流服务器…')),
                subtitle: Text(
                  '${session.target.masked}'
                  '${phase == PushPhase.live && session.bitrateKbps > 0 ? ' · ${session.bitrateKbps.round()} kbps' : ''}',
                ),
              ),
            ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: active
                ? (phase == PushPhase.stopping ? null : _stop)
                : _start,
            icon: Icon(active ? Icons.stop_circle_outlined : Icons.podcasts),
            label: Text(active ? S.tr('停止推流') : S.tr('开始推流')),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const LoopPushPage()),
            ),
            icon: const Icon(Icons.playlist_play),
            label: Text(S.tr('无人推流直播（播单循环）')),
          ),
          const SizedBox(height: 20),
          Text(
            _isRelay
                ? S.tr('说明：转推的是你当前解析播放的这一条直播流，目标是你自己的直播间。'
                    '只转推你有权分发的内容；同时只能转推一路；转推内容不保存在手机上。'
                    '目前支持 TS 分段的 HLS 源（H.264 + AAC）。')
                : S.tr('说明：把已连接电视的画面实时推到你自己的直播间，电视端不用装任何东西。'
                    '只有画面、没有声音（电视录屏不采集音频）；电视端单次录制上限约 3 分钟，'
                    '到期会自动续上，续上瞬间画面可能短暂停顿。'
                    '受 DRM 保护的内容系统层面无法截取，推流同样会是黑屏。'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
