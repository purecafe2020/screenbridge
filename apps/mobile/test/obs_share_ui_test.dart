// OBS 多选面板 + 分享中性图标回归（东培 2026-12-21 反馈）：
// 1. 捕获条删「更多」（只有转推、与首页推流重复），OBS 点按
//    开多选面板：交付 OBS 首行一键 + 官方平台在下。
// 2. 官方平台点按进转推页并展开该平台推流地址指南。
// 3. 分享渠道不用品牌色圆头像，改中性图标格，选中才 primary；
//    渠道顺序（按语言）与保存入口不变。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/l10n.dart';
import 'package:screenbridge_mobile/core/rtmp_push_guide.dart';
import 'package:screenbridge_mobile/core/share_channels.dart';

String _src(String path) => File(path).readAsStringSync();

void main() {
  tearDown(() => S.lang = 'zh');

  group('OBS 多选面板（捕获条无重复推流入口）', () {
    final stream = _src('lib/ui/stream_page.dart');

    test('捕获条 OBS 开面板，不再直达交付；「更多」转推格已删', () {
      expect(stream, contains('onTap: _obsBusy ? null : _showObsSheet'));
      expect(stream, isNot(contains("tooltip: S.tr('更多')")));
      expect(stream, isNot(contains("value: 'relay'")));
    });

    test('面板首行交付 OBS，官方平台来自指南条目并带推流码警告', () {
      expect(stream, contains("S.tr('交付 OBS（推荐）')"));
      expect(stream, contains('for (final e in rtmpPushGuideEntries)'));
      expect(stream, contains('_openRelay(guideId: e.id)'));
      expect(stream, contains('推流码等同密码'));
      // 交付中可在面板里换源（首行）或停止，状态条照常。
      expect(stream, contains("S.tr('交付 OBS（交付中）')"));
      expect(stream, contains('_stopObsDelivery()'));
      expect(stream, contains('_buildObsStatusBar()'));
    });

    test('官方平台六家齐全，转推页按 guideId 展开指南', () {
      expect(rtmpPushGuideEntries.map((e) => e.id),
          ['bilibili', 'douyin', 'kuaishou', 'youtube', 'twitch', 'wechat']);
      final live = _src('lib/ui/live_push_page.dart');
      expect(live, contains('this.guideId'));
      expect(live, contains('initialEntryId: widget.guideId'));
      final guide = _src('lib/ui/rtmp_push_guide_dialog.dart');
      expect(
          guide, contains('initiallyExpanded: e.id == widget.initialEntryId'));
    });

    test('首页推流入口保留（OBS 优先 + 播单官方 RTMP）', () {
      final home = _src('lib/ui/home_page.dart');
      expect(home, contains("S.tr('交付 OBS（推荐）')"));
      expect(home, contains("S.tr('播单推流（官方 RTMP）')"));
    });

    test('面板新文案英文不回退中文', () {
      S.lang = 'en';
      for (final key in [
        '交付 OBS（交付中）',
        '点按换源到当前频道并复制地址，OBS 地址不变',
        '本地中继固定地址 {u}，点按复制，OBS 媒体源填一次即可',
        '停止本地中继，OBS 画面随即中断',
        '官方平台推流（自己的直播间）',
      ]) {
        expect(S.tr(key), isNot(key), reason: key);
      }
    });
  });

  group('分享中性图标（无品牌色）', () {
    test('渠道数据不再带品牌色字段', () {
      final channels = _src('lib/core/share_channels.dart');
      expect(channels, isNot(contains('Color(')));
      expect(channels, isNot(contains('onColor')));
    });

    test('分享面板与队列用中性图标格，选中才 primary', () {
      final flow = _src('lib/ui/share_flow.dart');
      expect(flow, isNot(contains('CircleAvatar')));
      expect(flow, isNot(contains('ch.color')));
      expect(flow, isNot(contains('channel.color')));
      expect(flow, contains('cs.surfaceContainer'));
      expect(flow, contains('cs.outlineVariant'));
      expect(flow, contains('_channelMark(ctx, ch, selected: picked)'));
      expect(flow, contains('selected: isCurrent'));
    });

    test('渠道顺序按语言不变，保存恒在末尾', () {
      expect(primaryChannels('zh').map((c) => c.id),
          ['wechat', 'moments', 'qq', 'weibo', 'bilibili', 'douyin', 'save']);
      expect(primaryChannels('en').map((c) => c.id), [
        'x',
        'facebook',
        'youtube',
        'reddit',
        'whatsapp',
        'telegram',
        'save'
      ]);
      expect(channelsFirst('zh').last.id, 'save');
      expect(shareChannels.every((c) => c.initial.isNotEmpty), isTrue);
    });
  });
}
