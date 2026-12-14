import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 响应体大小上限（字节）。播放列表/页面抓取一律流式计数、
/// 超限即中止，绝不把无界响应整包读进内存（审计缺陷 6）。
/// IPTV 大列表可达数 MB，16MiB 足够容纳数万频道；
/// 解析服务 JSON/文本响应远小于 1MiB。
const int kMaxPlaylistBytes = 16 * 1024 * 1024;
const int kMaxParserResponseBytes = 1024 * 1024;
const int kMaxHealthBytes = 64 * 1024;

/// 响应体超过上限。调用方应如实报错，不得拿截断内容冒充完整。
class BodyTooLargeException implements Exception {
  const BodyTooLargeException(this.limitBytes);
  final int limitBytes;
  @override
  String toString() => 'response body exceeds $limitBytes bytes';
}

/// 解析总时限：串行多次尝试（重定向跳、客户端轮换、回退后端）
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
          finish(() =>
              completer.completeError(BodyTooLargeException(maxBytes)));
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

/// 解析服务后端（可选）：兼容 NFD 风格的 /parser?url= 直链解析 API。
///
/// 留空 = 引导模式：贴分享链接时只显示「怎么拿直链」的引导；
/// 配置后 = 贴分享链接自动发给该服务换直链并直接播放。
///
/// 隐私边界：配置后，用户贴的链接会发送到该后端，请只填自己信任的服务；
/// 登录态 / Cookie 永远不出本机（需要 Cookie 的内容请自建服务并在服务侧配置）。
/// 偏好存在应用私有目录，离线可用、无后端。
class ParseBackend {
  ParseBackend._();

  static String _url = '';

  static String get url => _url;
  static bool get configured => _url.isNotEmpty;

  /// 地址归一化：用户常只填 IP:端口（如 192.168.0.1:8090），
  /// 无协议头时 Uri.parse 会当相对路径、HttpClient 直接抛异常，
  /// 探活与解析都会误判失败。无协议自动补 http://（局域网自建场景）。
  static String normalize(String raw) {
    final v = raw.trim();
    if (v.isEmpty) return v;
    if (v.contains('://')) return v;
    return 'http://$v';
  }

  /// 启动时加载。
  static Future<void> load() async {
    try {
      final f = await _file();
      if (!f.existsSync()) return;
      _url = normalize(f.readAsStringSync());
    } catch (_) {}
  }

  /// 健康检查地址：网关根路径无主页，/health 才是探活端点。
  /// 用户填的地址可能带尾斜杠，统一收口避免双斜杠。
  static String healthUrl(String base) {
    var b = base.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return '$b/health';
  }

  /// 探活：GET /health 返回 200 视为在线。未配置直接返回 false；
  /// 超时/连不上如实返回 false，不假装已连接。
  static Future<bool> checkHealth({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (!configured) return false;
    // 总时限：连接+请求+排空共享一份 timeout，不再三段叠加。
    final deadline = ParseDeadline(timeout);
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await deadline.run(client.getUrl(Uri.parse(healthUrl(_url))));
      final resp = await deadline.run(req.close());
      // 排空但封顶：异常服务回巨大响应体也不能拖住探活。
      await readCappedBytes(resp,
          maxBytes: kMaxHealthBytes, trim: true, deadline: deadline);
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 保存；传空串 = 清除（回引导模式）。
  static Future<void> save(String url) async {
    _url = normalize(url);
    try {
      final f = await _file();
      if (_url.isEmpty) {
        if (f.existsSync()) f.deleteSync();
      } else {
        await f.writeAsString(_url);
      }
    } catch (_) {}
  }

  static Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}${Platform.pathSeparator}.sb_parse_backend');
  }
}
