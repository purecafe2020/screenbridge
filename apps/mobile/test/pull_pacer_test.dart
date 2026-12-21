import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/pull_pacer.dart';

const kib = 1024;
const mib = 1024 * 1024;

void main() {
  group('PullPacer 令牌桶（假时钟）', () {
    test('突发额度内零等待，超额按速率等待且计诊断', () {
      var now = 0;
      final pacer =
          PullPacer(rateBytesPerSec: 1000, burstBytes: 5000, nowMs: () => now);
      expect(pacer.reserve(4000), Duration.zero);
      expect(pacer.reserve(1000), Duration.zero);
      // 额度耗尽：再拉 2000 须等 2s
      expect(pacer.reserve(2000), const Duration(seconds: 2));
      expect(pacer.pacedWaits, 1);
      expect(pacer.pacedWaitMs, 2000);
      // 等满 2s 后令牌回到 0，下一块继续按速率等
      now += 2000;
      expect(pacer.tokens, 0);
      expect(pacer.reserve(1000), const Duration(seconds: 1));
    });

    test('分块大于突发不死锁：欠账等待', () {
      var now = 0;
      final pacer =
          PullPacer(rateBytesPerSec: 1000, burstBytes: 500, nowMs: () => now);
      // 4MiB 式大块对小突发：等 (2000-500)/1000=1.5s
      expect(pacer.reserve(2000), const Duration(milliseconds: 1500));
      now += 1500;
      expect(pacer.tokens, 0);
    });

    test('令牌攒不超过突发上限（长暂停回来不全速）', () {
      var now = 0;
      final pacer =
          PullPacer(rateBytesPerSec: 1000, burstBytes: 5000, nowMs: () => now);
      pacer.reserve(5000);
      now += 60 * 1000; // 暂停一分钟
      expect(pacer.tokens, 5000);
      expect(pacer.reserve(5000), Duration.zero);
      expect(pacer.reserve(1000), const Duration(seconds: 1));
    });

    test('平均拉取封顶：突发+速率×时间', () {
      var now = 0;
      final pacer =
          PullPacer(rateBytesPerSec: 1000, burstBytes: 5000, nowMs: () => now);
      var pulled = 0;
      // 模拟调用方：reserve 后等满再拉，拉取本身耗时 0
      for (var i = 0; i < 10; i++) {
        final wait = pacer.reserve(2000);
        now += wait.inMilliseconds;
        pulled += 2000;
        expect(pulled, lessThanOrEqualTo(5000 + now), // 1000B/s=1B/ms
            reason: 't=${now}ms pulled=$pulled');
      }
      expect(pulled, 20000);
      expect(now, 15000); // (20000-5000)/1000 = 15s
    });

    test('refund 退还不超上限，charge 补记欠账', () {
      var now = 0;
      final pacer =
          PullPacer(rateBytesPerSec: 1000, burstBytes: 5000, nowMs: () => now);
      pacer.reserve(5000);
      pacer.refund(3000); // 短块退还
      expect(pacer.tokens, 3000);
      pacer.refund(99999);
      expect(pacer.tokens, 5000); // 封顶
      pacer.charge(7000); // 整文件 200 多拉
      expect(pacer.tokens, -2000);
      expect(pacer.reserve(1000), const Duration(seconds: 3));
    });

    test('updateRate 先按旧速率结算再换新速率', () {
      var now = 0;
      final pacer =
          PullPacer(rateBytesPerSec: 1000, burstBytes: 10000, nowMs: () => now);
      pacer.reserve(10000);
      now += 2000; // 旧速率攒 2000
      pacer.updateRate(4000);
      expect(pacer.tokens, 2000);
      now += 1000; // 新速率攒 4000
      expect(pacer.tokens, 6000);
    });

    test('reserve(0)/负数零等待不计数', () {
      final pacer = PullPacer(rateBytesPerSec: 1000, burstBytes: 100);
      expect(pacer.reserve(0), Duration.zero);
      expect(pacer.reserve(-5), Duration.zero);
      expect(pacer.pacedWaits, 0);
    });
  });

  group('mediaHintsFromUrl', () {
    test('googlevideo dur/clen/bitrate 提取', () {
      final h = mediaHintsFromUrl(
          'https://rr1---sn-x.googlevideo.com/videoplayback?dur=212.5&clen=12345678&bitrate=5041828&sig=x');
      expect(h.durationSeconds, 212.5);
      expect(h.totalBytes, 12345678);
      expect(h.bitrateBps, 5041828);
    });
    test('缺失/畸形返回 null 不猜', () {
      final h = mediaHintsFromUrl('https://example.com/a.mp4?dur=abc&clen=-1');
      expect(h.durationSeconds, isNull);
      expect(h.totalBytes, isNull);
      expect(h.bitrateBps, isNull);
      expect(mediaHintsFromUrl('not a url').totalBytes, isNull);
    });
  });

  group('playbackPaceRate/Burst', () {
    test('total/duration 约 2x：1080p 与 4K 不被饿', () {
      // 1080p ~5Mbps: 600s 共 375MB
      final r1080 = playbackPaceRateBytesPerSec(
          role: 'video', totalBytes: 375000000, durationSeconds: 600);
      expect(r1080, closeTo(2 * 625000, 1));
      // 4K ~20Mbps: 600s 共 1.5GB，2x=5MB/s 在上限内
      final r4k = playbackPaceRateBytesPerSec(
          role: 'video', totalBytes: 1500000000, durationSeconds: 600);
      expect(r4k, closeTo(5000000, 1));
      expect(r4k, greaterThan(2500000)); // >1x 码率，不饿
    });
    test('下限防饿死低码率/音频，上限防畸形提示顶穿', () {
      // 144p ~100kbps：2x 只有 25KiB/s，抬到下限
      expect(
          playbackPaceRateBytesPerSec(
              role: 'video', totalBytes: 7500000, durationSeconds: 600),
          384.0 * kib);
      // 音频 128kbps：2x=32KiB/s，抬到 48KiB/s
      expect(
          playbackPaceRateBytesPerSec(
              role: 'audio', totalBytes: 9600000, durationSeconds: 600),
          48.0 * kib);
      // 畸形：duration=1s 配大文件，封顶 12MiB/s
      expect(
          playbackPaceRateBytesPerSec(
              role: 'video', totalBytes: 500 * mib, durationSeconds: 1),
          12.0 * mib);
      // duration<1 不采信，回退默认
      expect(
          playbackPaceRateBytesPerSec(
              role: 'video', totalBytes: 500 * mib, durationSeconds: 0.5),
          1.0 * mib);
    });
    test('无估算角色默认', () {
      expect(playbackPaceRateBytesPerSec(role: 'video'), 1.0 * mib);
      expect(playbackPaceRateBytesPerSec(role: 'audio'), 64.0 * kib);
      expect(playbackPaceBurstBytes(role: 'video'), 8 * mib);
      expect(playbackPaceBurstBytes(role: 'audio'), 512 * kib);
    });
    test('突发约 18s 媒体且封顶不顶全速触发线', () {
      // 1080p 625000B/s * 18 = 11.25MB
      expect(
          playbackPaceBurstBytes(
              role: 'video', totalBytes: 375000000, durationSeconds: 600),
          11250000);
      // 4K 18s=45MB，封顶 12MiB（VM 约 12.5MiB 全速 403）
      expect(
          playbackPaceBurstBytes(
              role: 'video', totalBytes: 1500000000, durationSeconds: 600),
          12 * mib);
      // 音频 128kbps 18s=288KB
      expect(
          playbackPaceBurstBytes(
              role: 'audio', totalBytes: 9600000, durationSeconds: 600),
          288000);
    });
    test('bitrate 提示优先于 total/duration', () {
      expect(
          playbackPaceRateBytesPerSec(
              role: 'audio',
              totalBytes: 999999999,
              durationSeconds: 10,
              bitrateBps: 128000),
          48.0 * kib); // 2x128kbps=32KiB/s 抬下限
    });
  });

  group('downloadPaceRate/Burst', () {
    test('下载约 4x 码率、默认与封顶', () {
      expect(downloadPaceRateBytesPerSec(role: 'video'), 4.0 * mib);
      expect(downloadPaceRateBytesPerSec(role: 'audio'), 512.0 * kib);
      // 1080p 4x=2.5MB/s
      expect(
          downloadPaceRateBytesPerSec(
              role: 'video', totalBytes: 375000000, durationSeconds: 600),
          closeTo(2500000, 1));
      // 4K 4x=10MB/s 封顶 8MiB/s，不无限全速
      expect(
          downloadPaceRateBytesPerSec(
              role: 'video', totalBytes: 1500000000, durationSeconds: 600),
          8.0 * mib);
      expect(downloadPaceBurstBytes(role: 'video'), 8 * mib);
      expect(downloadPaceBurstBytes(role: 'audio'), 2 * mib);
      // 下载恒快于播放同源
      expect(
          downloadPaceRateBytesPerSec(
              role: 'video', totalBytes: 375000000, durationSeconds: 600),
          greaterThan(playbackPaceRateBytesPerSec(
              role: 'video', totalBytes: 375000000, durationSeconds: 600)));
    });
  });

  group('pacedChunkBytes', () {
    test('约 4s 额度一块，上下限', () {
      // audio 64KiB/s -> 256KiB（下限）
      expect(
          pacedChunkBytes(rateBytesPerSec: 64.0 * kib, maxChunkBytes: 4 * mib),
          256 * kib);
      // video 1MiB/s -> 4MiB 整块不变
      expect(
          pacedChunkBytes(rateBytesPerSec: 1.0 * mib, maxChunkBytes: 4 * mib),
          4 * mib);
      // 4K 5MB/s -> 封顶原分块
      expect(pacedChunkBytes(rateBytesPerSec: 5000000, maxChunkBytes: 4 * mib),
          4 * mib);
      // 小分块配置（单测）不被下限顶大
      expect(pacedChunkBytes(rateBytesPerSec: 1000, maxChunkBytes: 1000), 1000);
    });
  });
}
