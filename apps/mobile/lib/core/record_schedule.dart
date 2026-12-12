import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 按时间段定时录制（Pro，与既有「延迟+时长」定时录制同一门控：
/// 手动录制免费、定时录制注册版，防批量滥用且与推流门控一致）。
///
/// 模型：频道快照（名称/地址/播放头）+ 本地时区开始/结束时间。
/// 持久化到应用支持目录 JSON；触发状态机为纯函数（假时钟可单测）。
///
/// 诚实边界：App 必须保持运行（Android 无专用录制前台服务，
/// 退后台可能被系统回收；Windows 需 App 开着），UI 明示，
/// 不假装关 App 也能录。同一时间只录一路：创建时与已有待执行
/// 任务重叠直接拦下说明；到点时若正手动录制则跳过并记日志。
enum RecordScheduleStatus { pending, recording, done, failed, skipped, cancelled }

class RecordSchedule {
  const RecordSchedule({
    required this.id,
    required this.channelName,
    required this.url,
    this.headers = const {},
    this.group = '',
    required this.startAtMs,
    required this.endAtMs,
    this.status = RecordScheduleStatus.pending,
    this.note = '',
  });

  final String id;
  final String channelName;
  final String url;
  final Map<String, String> headers;
  final String group;

  /// 本地时区墙钟时间对应的 epoch ms（设备时区）。
  final int startAtMs;
  final int endAtMs;
  final RecordScheduleStatus status;

  /// 完成/失败/跳过原因（状态日志，持久化供回看）。
  final String note;

  DateTime get startAt => DateTime.fromMillisecondsSinceEpoch(startAtMs);
  DateTime get endAt => DateTime.fromMillisecondsSinceEpoch(endAtMs);
  Duration get duration => Duration(milliseconds: endAtMs - startAtMs);

  RecordSchedule copyWith({RecordScheduleStatus? status, String? note}) =>
      RecordSchedule(
        id: id,
        channelName: channelName,
        url: url,
        headers: headers,
        group: group,
        startAtMs: startAtMs,
        endAtMs: endAtMs,
        status: status ?? this.status,
        note: note ?? this.note,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': channelName,
        'url': url,
        'headers': headers,
        'group': group,
        'start': startAtMs,
        'end': endAtMs,
        'status': status.name,
        'note': note,
      };

  factory RecordSchedule.fromJson(Map<String, dynamic> j) => RecordSchedule(
        id: j['id'] as String? ?? '',
        channelName: j['name'] as String? ?? '',
        url: j['url'] as String? ?? '',
        headers: ((j['headers'] as Map?) ?? const {})
            .map((k, v) => MapEntry('$k', '$v')),
        group: j['group'] as String? ?? '',
        startAtMs: (j['start'] as num?)?.toInt() ?? 0,
        endAtMs: (j['end'] as num?)?.toInt() ?? 0,
        status: RecordScheduleStatus.values.firstWhere(
          (e) => e.name == j['status'],
          orElse: () => RecordScheduleStatus.pending,
        ),
        note: j['note'] as String? ?? '',
      );
}

/// 两段时间是否重叠（纯函数，端点相接不算重叠）。
bool schedulesOverlap(RecordSchedule a, RecordSchedule b) =>
    a.startAtMs < b.endAtMs && b.startAtMs < a.endAtMs;

/// 与已有待执行/录制中任务冲突的第一条（纯函数），无冲突 null。
RecordSchedule? scheduleConflict(
    RecordSchedule candidate, List<RecordSchedule> existing) {
  for (final e in existing) {
    if (e.id == candidate.id) continue;
    if (e.status != RecordScheduleStatus.pending &&
        e.status != RecordScheduleStatus.recording) {
      continue;
    }
    if (schedulesOverlap(candidate, e)) return e;
  }
  return null;
}

enum ScheduleAction { none, start, stop, skipMissed, skipConflict }

/// 触发状态机（纯函数，假时钟可单测）：给定当前时间与录制状态，
/// 决定一条任务现在该做什么。
/// - pending 且已过结束时间：错过（App 当时没开）→ skipMissed
/// - pending 且到开始时间：正录制中 → skipConflict；否则 start
/// - recording 且到结束时间：stop
ScheduleAction scheduleAction(
  RecordSchedule s, {
  required DateTime now,
  required bool recordingBusy,
}) {
  final nowMs = now.millisecondsSinceEpoch;
  return switch (s.status) {
    RecordScheduleStatus.pending => nowMs >= s.endAtMs
        ? ScheduleAction.skipMissed
        : (nowMs >= s.startAtMs
            ? (recordingBusy
                ? ScheduleAction.skipConflict
                : ScheduleAction.start)
            : ScheduleAction.none),
    RecordScheduleStatus.recording =>
      nowMs >= s.endAtMs ? ScheduleAction.stop : ScheduleAction.none,
    _ => ScheduleAction.none,
  };
}

/// 校验新建任务（纯函数）：返回错误原因 key，null 为可创建。
/// end 必须晚于 start；结束时间已过去不允许；时长上限 12 小时
/// （防误设整天录制占满存储）。
String? validateSchedule({
  required DateTime start,
  required DateTime end,
  required DateTime now,
}) {
  if (!end.isAfter(start)) return 'end-not-after-start';
  if (!end.isAfter(now)) return 'already-ended';
  if (end.difference(start) > const Duration(hours: 12)) return 'too-long';
  return null;
}

/// 任务列表持久化（应用支持目录 JSON，只存元数据不存媒体）。
class RecordScheduleStore {
  static List<RecordSchedule> _items = [];
  static bool _loaded = false;

  static List<RecordSchedule> get items => List.unmodifiable(_items);

  static Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}${Platform.pathSeparator}.sb_record_schedules');
  }

  static Future<List<RecordSchedule>> load() async {
    if (_loaded) return items;
    _loaded = true;
    try {
      final f = await _file();
      if (await f.exists()) {
        final list = jsonDecode(await f.readAsString()) as List;
        _items = list
            .whereType<Map<String, dynamic>>()
            .map(RecordSchedule.fromJson)
            .where((e) => e.id.isNotEmpty && e.url.isNotEmpty)
            .toList()
          ..sort((a, b) => a.startAtMs.compareTo(b.startAtMs));
      }
    } catch (_) {
      _items = [];
    }
    return items;
  }

  static Future<void> save(List<RecordSchedule> next) async {
    _items = [...next]..sort((a, b) => a.startAtMs.compareTo(b.startAtMs));
    // 只保留最近 50 条（含已完成日志），防无限增长
    if (_items.length > 50) {
      _items = _items.sublist(_items.length - 50);
    }
    try {
      await (await _file())
          .writeAsString(jsonEncode(_items.map((e) => e.toJson()).toList()));
    } catch (_) {}
  }

  static Future<void> upsert(RecordSchedule s) async {
    final next = [..._items];
    final i = next.indexWhere((e) => e.id == s.id);
    if (i >= 0) {
      next[i] = s;
    } else {
      next.add(s);
    }
    await save(next);
  }

  static Future<void> remove(String id) =>
      save(_items.where((e) => e.id != id).toList());
}
