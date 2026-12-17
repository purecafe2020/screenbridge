import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/player_layout.dart';
import 'package:screenbridge_mobile/core/stream_resolver.dart';
import 'package:screenbridge_mobile/core/web_share_resolver.dart';

void main() {
  test('portrait short video keeps portrait aspect', () {
    expect(playerWindowAspect(720, 1280), closeTo(9 / 16, 0.001));
    expect(isPortraitVideo(720, 1280), isTrue);
    expect(isPortraitVideo(1920, 1080), isFalse);
    expect(playerWindowAspect(null, null), closeTo(16 / 9, 0.001));
  });
  test('hongguo recognized for honest refusal', () {
    expect(isHongguoUrl('https://novelquickapp.com/s/abc'), isTrue);
    expect(isHongguoUrl('https://www.hongguoduanju.com/player/1'), isTrue);
    expect(isHongguoUrl('https://www.kuaishou.com/short-video/1'), isFalse);
    expect(const PlatformStreamResolver().canHandle('https://novelquickapp.com/s/abc'), isTrue);
  });
  test('kuaishou webshare claimed', () {
    expect(webSharePlatformFor('https://www.kuaishou.com/short-video/abc')?.id, 'kuaishou');
    expect(webSharePlatformFor('https://v.kuaishou.com/abc')?.id, 'kuaishou');
  });
}
