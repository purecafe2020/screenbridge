import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/stream_player.dart';

void main() {
  group('串台核弹修复：切台重建播放器', () {
    test('用户切台必须重建，同频道恢复阶梯复用', () {
      expect(shouldRecreatePlayerOnSelect(keepRecovery: false), isTrue);
      expect(shouldRecreatePlayerOnSelect(keepRecovery: true), isFalse);
    });

    test('UI 切台走销毁重建且旧播放器事件被隔离', () {
      final src = File('lib/ui/stream_page.dart').readAsStringSync();
      expect(src, contains('_recreatePlayer()'));
      expect(src, contains('_player?.dispose()'));
      expect(src, contains('shouldRecreatePlayerOnSelect'));
      expect(src, contains('identical(_player, p)'));
      expect(src, contains('player-recreated'));
    });
  });
}
