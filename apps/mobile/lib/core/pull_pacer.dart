import 'dart:math';

/// 播放节奏限速（token bucket）：googlevideo 地址全速拉取
/// 会被限流/403——VM 实测（2026-12-21）4MiB 分块全速拉
/// 约 12.5MiB 后 403，按约 1x 播放速度 +10s 缓冲拉取
/// 稳定。本模块给上游拉取加令牌桶：先给一段突发额度
/// （快速起播/seek 后立刻有约 15–20s 媒体），之后平均
/// 拉取速度封顶在约 2x 估算码率，领先播放太多时暂停
/// 上游拉取（调用方 await reserve 返回的等待），而不是
/// 把整文件全速拖下来再被 CDN 掐。
///
/// 纯逻辑、无 IO：时钟可注入，单测用假时钟验证令牌
/// 数学。调用方负责真正 delay、断开竞速与诊断计数。

/// 从媒体 URL 查询参数提取码率提示（纯函数）：
/// googlevideo videoplayback 地址通常带 `dur`（秒）、
/// `clen`（总字节）、有时带 `bitrate`（bps）。缺失/畸形
/// 返回 null，调用方回退角色默认，绝不猜。
({int? totalBytes, double? durationSeconds, int? bitrateBps}) mediaHintsFromUrl(
    String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) {
    return (totalBytes: null, durationSeconds: null, bitrateBps: null);
  }
  final q = uri.queryParameters;
  final clen = int.tryParse(q['clen'] ?? '');
  final dur = double.tryParse(q['dur'] ?? '');
  final bitrate = int.tryParse(q['bitrate'] ?? '');
  return (
    totalBytes: (clen != null && clen > 0) ? clen : null,
    durationSeconds: (dur != null && dur > 0) ? dur : null,
    bitrateBps: (bitrate != null && bitrate > 0) ? bitrate : null,
  );
}

/// 估算媒体码率（字节/秒，纯函数）：优先显式 bitrate，
/// 其次 total/duration；都拿不到返回 null。
/// duration 过小（<1s，畸形提示）不采信，防算出天文
/// 码率把限速顶穿。
double? estimatedBitrateBytesPerSec({
  int? totalBytes,
  double? durationSeconds,
  int? bitrateBps,
}) {
  if (bitrateBps != null && bitrateBps > 0) return bitrateBps / 8;
  if (totalBytes != null &&
      totalBytes > 0 &&
      durationSeconds != null &&
      durationSeconds >= 1) {
    return totalBytes / durationSeconds;
  }
  return null;
}

const int _kib = 1024;
const int _mib = 1024 * 1024;

/// 播放拉取限速（字节/秒，纯函数）：约 2x 估算码率。
/// - 下限防 VBR 峰值/低码率源被饿死（video 384KiB/s
///   ≈3Mbps、audio 48KiB/s≈384kbps）；
/// - 上限防畸形提示顶穿（video 12MiB/s≈100Mbps，
///   4K 高码率 2x 仍在限内不被饿；audio 512KiB/s）；
/// - 无估算时角色默认：video 1MiB/s（覆盖 1080p 约
///   2x）、audio 64KiB/s（覆盖 256kbps 约 2x），远低于
///   全速拉取的几十 MB/s。
double playbackPaceRateBytesPerSec({
  required String role,
  int? totalBytes,
  double? durationSeconds,
  int? bitrateBps,
}) {
  final est = estimatedBitrateBytesPerSec(
    totalBytes: totalBytes,
    durationSeconds: durationSeconds,
    bitrateBps: bitrateBps,
  );
  if (role == 'audio') {
    if (est == null) return 64.0 * _kib;
    return (2 * est).clamp(48.0 * _kib, 512.0 * _kib);
  }
  if (est == null) return 1.0 * _mib;
  return (2 * est).clamp(384.0 * _kib, 12.0 * _mib);
}

/// 播放突发额度（字节，纯函数）：约 18s 媒体，快速
/// 起播/seek 不等令牌。video 封顶 12MiB——突发本身是
/// 全速拉取，VM 实测约 12.5MiB 全速后 403，突发不
/// 能顶到触发线；无估算默认 video 8MiB / audio 512KiB。
int playbackPaceBurstBytes({
  required String role,
  int? totalBytes,
  double? durationSeconds,
  int? bitrateBps,
}) {
  final est = estimatedBitrateBytesPerSec(
    totalBytes: totalBytes,
    durationSeconds: durationSeconds,
    bitrateBps: bitrateBps,
  );
  if (role == 'audio') {
    if (est == null) return 512 * _kib;
    return (18 * est).round().clamp(256 * _kib, 2 * _mib);
  }
  if (est == null) return 8 * _mib;
  return (18 * est).round().clamp(4 * _mib, 12 * _mib);
}

/// 用户主动下载/缓存限速（字节/秒，纯函数）：可以比
/// 播放快（约 4x 码率），但 googlevideo 上不许无限
/// 全速。video 默认 4MiB/s、封顶 8MiB/s；audio 默认
/// 512KiB/s、封顶 1MiB/s。
double downloadPaceRateBytesPerSec({
  required String role,
  int? totalBytes,
  double? durationSeconds,
  int? bitrateBps,
}) {
  final est = estimatedBitrateBytesPerSec(
    totalBytes: totalBytes,
    durationSeconds: durationSeconds,
    bitrateBps: bitrateBps,
  );
  if (role == 'audio') {
    if (est == null) return 512.0 * _kib;
    return (4 * est).clamp(256.0 * _kib, 1.0 * _mib);
  }
  if (est == null) return 4.0 * _mib;
  return (4 * est).clamp(2.0 * _mib, 8.0 * _mib);
}

/// 下载突发额度（字节，纯函数）：固定值，同样不顶
/// 全速触发线。
int downloadPaceBurstBytes({required String role}) =>
    role == 'audio' ? 2 * _mib : 8 * _mib;

/// 限速下的上游分块大小（纯函数）：约 4s 限速额度一
/// 块，等待粒度细（audio 不再一口气全速拉 4MiB 再
/// 长等），下限 256KiB 防请求数爆炸，上限为调用方
/// 原分块（video 常规码率下仍是 4MiB，不变）。
int pacedChunkBytes({
  required double rateBytesPerSec,
  required int maxChunkBytes,
}) {
  final target = (rateBytesPerSec * 4).round();
  if (target >= maxChunkBytes) return maxChunkBytes;
  final floor = min(256 * _kib, maxChunkBytes);
  return target < floor ? floor : target;
}

/// 令牌桶限速器。reserve 在拉取前调用：额度够返回
/// Duration.zero 立即拉；不够返回应等待时长，调用方
/// 等完再拉。允许令牌为负（欠账）：分块大于突发额度
/// 时不死锁，等待时长按欠额/速率算，平均拉取速度
/// 恒 ≤ 突发 + 速率×时间。
class PullPacer {
  PullPacer({
    required double rateBytesPerSec,
    required this.burstBytes,
    int Function()? nowMs,
  })  : rateBytesPerSec = rateBytesPerSec < 1 ? 1 : rateBytesPerSec,
        _nowMs = nowMs ?? _monotonicMs,
        _tokens = burstBytes.toDouble() {
    _lastMs = _nowMs();
  }

  static final Stopwatch _clock = Stopwatch()..start();
  static int _monotonicMs() => _clock.elapsedMilliseconds;

  /// 当前限速（字节/秒）；总长/时长后知时可 updateRate。
  double rateBytesPerSec;

  /// 突发额度上限（字节），令牌攒不超过此值——暂停
  /// 一夜回来也不能一口气全速拉超突发。
  final int burstBytes;

  final int Function() _nowMs;
  double _tokens;
  late int _lastMs;

  /// 发生过等待的 reserve 次数与累计等待（诊断用）。
  int pacedWaits = 0;
  int pacedWaitMs = 0;

  void _refill() {
    final now = _nowMs();
    final elapsed = now - _lastMs;
    if (elapsed <= 0) return;
    _lastMs = now;
    _tokens = min(
      burstBytes.toDouble(),
      _tokens + rateBytesPerSec * elapsed / 1000,
    );
  }

  /// 当前令牌（可为负=欠账），诊断/单测用。
  double get tokens {
    _refill();
    return _tokens;
  }

  /// 预留 [bytes] 的拉取额度，返回拉取前应等待时长。
  /// 等待计入 pacedWaits/pacedWaitMs（>0 才计）。
  Duration reserve(int bytes) {
    if (bytes <= 0) return Duration.zero;
    _refill();
    _tokens -= bytes;
    if (_tokens >= 0) return Duration.zero;
    final waitMs = (-_tokens / rateBytesPerSec * 1000).ceil();
    if (waitMs > 0) {
      pacedWaits++;
      pacedWaitMs += waitMs;
    }
    return Duration(milliseconds: waitMs);
  }

  /// 实际拉取多于预留时补记欠账（如上游忽略 Range
  /// 整文件返回，实际转发远超预留分块）。
  void charge(int bytes) {
    if (bytes <= 0) return;
    _refill();
    _tokens -= bytes;
  }

  /// 实际拉取少于预留时退还（短块/EOF/丢弃重拉），
  /// 退还不超过突发上限。
  void refund(int bytes) {
    if (bytes <= 0) return;
    _refill();
    _tokens = min(burstBytes.toDouble(), _tokens + bytes);
  }

  /// 后知总长/时长时修正限速：先按旧速率结算已流逝
  /// 时间，再换新速率，不 retroactively 改账。
  void updateRate(double newRateBytesPerSec) {
    _refill();
    rateBytesPerSec = newRateBytesPerSec < 1 ? 1 : newRateBytesPerSec;
  }
}
