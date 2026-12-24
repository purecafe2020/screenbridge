// 解析限流工具：响应体封顶 + 解析总时限。
// 自建解析网关已撤除（2026-12-25 做减法）；本文件只保留
// App 内解析共用的限流原语，不含任何后端地址/配置。
import 'dart:async';

/// 响应体大小上限（字节）。播放列表/页面抓取一律流式计数、
/// 超限即中止，绝不把无界响应整包读进内存（审计缺陷 6）。
/// IPTV 大列表可达数 MB，16MiB 足够容纳数万频道；
/// 单条链接的页面/接口响应远小于 1MiB。
const int kMaxPlaylistBytes = 16 * 1024 * 1024;
const int kMaxParserResponseBytes = 1024 * 1024;

/// 响应体超过上限。调用方应如实报错，不得拿截断内容冒充完整。
class BodyTooLargeException implements Exception {
  const BodyTooLargeException(this.limitBytes);
  final int limitBytes;
  @override
  String toString() => 'response body exceeds $limitBytes bytes';
}

/// 解析总时限：串行多次尝试（重定向跳、客户端轮换、回退尝试）
/// 共享同一个截止时刻，而不是每次尝试各拿一份超时叠加。
/// 时钟可注入，纯逻辑可单测。
class ParseDeadline {
  ParseDeadline(Duration total, {DateTime Function()? now})
      : _now = now ?? DateTime.now,
        _end = (now ?? DateTime.now)().add(total);

  final DateTime Function() _now;
  final DateTime _end;

  Duration get remaining {
    final r = _end.difference(_now());
    return r.isNegative ? Duration.zero : r;
  }

  bool get expired => remaining == Duration.zero;

  /// 单次尝试可用超时：不超过总剩余，也不超单次上限。
  /// 已到期返回 [Duration.zero]，调用方应直接放弃该尝试。
  Duration timeoutFor(Duration perAttemptCap) {
    final r = remaining;
    return r < perAttemptCap ? r : perAttemptCap;
  }

  /// 在总时限内等待 [future]；到期抛 [TimeoutException]。
  Future<T> run<T>(Future<T> future) {
    final r = remaining;
    if (r == Duration.zero) {
      return Future.error(
          TimeoutException('parse deadline exceeded', Duration.zero));
    }
    return future.timeout(r);
  }
}

/// 流式读取响应体并强制上限。
///
/// - [trim] 为 false（默认）：超过 [maxBytes] 立即取消订阅并抛
///   [BodyTooLargeException]——截断的播放列表会静默丢频道，不可接受。
/// - [trim] 为 true：只保留前 [maxBytes] 字节并取消订阅后正常返回
///   （探活排空等只关心状态码的场景）。
/// - 给了 [deadline] 时整个读取受总时限约束（含慢速滴流）。
Future<List<int>> readCappedBytes(
  Stream<List<int>> stream, {
  required int maxBytes,
  bool trim = false,
  ParseDeadline? deadline,
}) async {
  final out = <int>[];
  final completer = Completer<List<int>>();
  late StreamSubscription<List<int>> sub;
  Timer? timer;
  void finish(void Function() complete) {
    timer?.cancel();
    sub.cancel();
    if (!completer.isCompleted) complete();
  }

  if (deadline != null) {
    final r = deadline.remaining;
    if (r == Duration.zero) {
      throw TimeoutException('parse deadline exceeded', Duration.zero);
    }
    timer = Timer(r, () {
      finish(() => completer.completeError(
          TimeoutException('parse deadline exceeded', Duration.zero)));
    });
  }
  sub = stream.listen(
    (chunk) {
      if (out.length + chunk.length > maxBytes) {
        if (trim) {
          out.addAll(chunk.sublist(0, maxBytes - out.length));
          finish(() => completer.complete(out));
        } else {
          finish(
              () => completer.completeError(BodyTooLargeException(maxBytes)));
        }
        return;
      }
      out.addAll(chunk);
    },
    onError: (Object e, StackTrace st) =>
        finish(() => completer.completeError(e, st)),
    onDone: () => finish(() => completer.complete(out)),
    cancelOnError: true,
  );
  return completer.future;
}
