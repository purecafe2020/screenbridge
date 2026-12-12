import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/record_schedule.dart';

RecordSchedule item(
  String id,
  int startMin,
  int endMin, {
  RecordScheduleStatus status = RecordScheduleStatus.pending,
}) {
  final base = DateTime(2026, 12, 12, 20).millisecondsSinceEpoch;
  return RecordSchedule(
    id: id,
    channelName: '频道$id',
    url: 'https://example.com/$id.m3u8',
    headers: const {'Referer': 'https://example.com/'},
    startAtMs: base + startMin * 60000,
    endAtMs: base + endMin * 60000,
    status: status,
  );
}

DateTime at(int min) => DateTime(2026, 12, 12, 20).add(Duration(minutes: min));

void main() {
  group('schedule model', () {
    test('json round-trip keeps snapshot + status + note', () {
      final s = item('1', 0, 30).copyWith(
          status: RecordScheduleStatus.done, note: '已按计划录制并保存');
      final back = RecordSchedule.fromJson(s.toJson());
      expect(back.channelName, '频道1');
      expect(back.url, s.url);
      expect(back.headers['Referer'], 'https://example.com/');
      expect(back.startAtMs, s.startAtMs);
      expect(back.status, RecordScheduleStatus.done);
      expect(back.note, '已按计划录制并保存');
    });

    test('unknown status falls back to pending', () {
      final j = item('1', 0, 30).toJson()..['status'] = 'bogus';
      expect(RecordSchedule.fromJson(j).status,
          RecordScheduleStatus.pending);
    });
  });

  group('overlap', () {
    test('overlapping pending conflicts, touching endpoints do not', () {
      expect(scheduleConflict(item('2', 15, 45), [item('1', 0, 30)]),
          isNotNull);
      expect(scheduleConflict(item('2', 30, 60), [item('1', 0, 30)]),
          isNull);
    });

    test('done/cancelled tasks do not block', () {
      expect(
          scheduleConflict(item('2', 15, 45), [
            item('1', 0, 30, status: RecordScheduleStatus.done),
            item('3', 0, 30, status: RecordScheduleStatus.cancelled),
          ]),
          isNull);
    });

    test('editing itself is not a conflict', () {
      expect(scheduleConflict(item('1', 0, 30), [item('1', 0, 30)]),
          isNull);
    });
  });

  group('trigger state machine (fake clock)', () {
    test('pending: none → start → recording stop at end', () {
      final s = item('1', 10, 40);
      expect(scheduleAction(s, now: at(5), recordingBusy: false),
          ScheduleAction.none);
      expect(scheduleAction(s, now: at(10), recordingBusy: false),
          ScheduleAction.start);
      final rec = s.copyWith(status: RecordScheduleStatus.recording);
      expect(scheduleAction(rec, now: at(39), recordingBusy: true),
          ScheduleAction.none);
      expect(scheduleAction(rec, now: at(40), recordingBusy: true),
          ScheduleAction.stop);
    });

    test('missed window while app closed → skipMissed', () {
      expect(
          scheduleAction(item('1', 10, 40),
              now: at(41), recordingBusy: false),
          ScheduleAction.skipMissed);
    });

    test('busy at start → skipConflict (one recording at a time)', () {
      expect(
          scheduleAction(item('1', 10, 40), now: at(10), recordingBusy: true),
          ScheduleAction.skipConflict);
    });

    test('terminal states never act', () {
      for (final st in [
        RecordScheduleStatus.done,
        RecordScheduleStatus.failed,
        RecordScheduleStatus.skipped,
        RecordScheduleStatus.cancelled,
      ]) {
        expect(
            scheduleAction(item('1', 10, 40, status: st),
                now: at(20), recordingBusy: false),
            ScheduleAction.none);
      }
    });
  });

  group('validate', () {
    test('end must be after start and in future, max 12h', () {
      expect(
          validateSchedule(start: at(10), end: at(10), now: at(0)),
          'end-not-after-start');
      expect(validateSchedule(start: at(-60), end: at(-30), now: at(0)),
          'already-ended');
      expect(
          validateSchedule(
              start: at(0), end: at(13 * 60), now: at(-10)),
          'too-long');
      expect(validateSchedule(start: at(10), end: at(40), now: at(0)),
          isNull);
      // 已开始但未结束（立即录到结束）允许
      expect(validateSchedule(start: at(-5), end: at(30), now: at(0)),
          isNull);
    });
  });
}
