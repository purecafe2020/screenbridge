import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/playback_probe.dart';

void main() {
  group('探针内容分类', () {
    test('HLS 清单首字节', () {
      expect(
          classifyProbeContent(
              statusCode: 200,
              contentType: 'application/octet-stream',
              head: utf8.encode('#EXTM3U\n#EXT-X-VERSION:3')),
          ProbeContentKind.hlsPlaylist);
    });
    test('MP4 ftyp', () {
      final head = [0, 0, 0, 24, ...utf8.encode('ftypisom')];
      expect(
          classifyProbeContent(
              statusCode: 206, contentType: 'video/mp4', head: head),
          ProbeContentKind.mp4);
    });
    test('HTML 错误页与 403', () {
      expect(
          classifyProbeContent(
              statusCode: 200,
              contentType: 'text/html',
              head: utf8.encode('<!DOCTYPE html><html>')),
          ProbeContentKind.htmlError);
      expect(
          classifyProbeContent(
              statusCode: 403, contentType: '', head: utf8.encode('no')),
          ProbeContentKind.forbidden);
    });
    test('TS 同步字节', () {
      expect(
          classifyProbeContent(
              statusCode: 200, contentType: '', head: List.filled(189, 0)..[0]=0x47..[188]=0x47),
          ProbeContentKind.ts);
    });
    test('只探 http(s) 非本机地址', () {
      expect(shouldProbePlaybackUrl('https://cdn.example.com/v.mp4'), isTrue);
      expect(shouldProbePlaybackUrl('http://127.0.0.1:18080/sph'), isFalse);
      expect(shouldProbePlaybackUrl('/tmp/merged.flv'), isFalse);
      expect(shouldProbePlaybackUrl('file:///tmp/v.mp4'), isFalse);
    });
  });

  group('mpv 失败分类', () {
    test('四类真机错误', () {
      expect(
          classifyMpvFailure(
              'error [stream] Refusing to load potentially unsafe URL'),
          MpvFailureKind.unsafePlaylist);
      expect(classifyMpvFailure('fatal [lavf] Unknown lavf format'),
          MpvFailureKind.unknownLavfFormat);
      expect(classifyMpvFailure('error [playlist] Failed to create file cache'),
          MpvFailureKind.fileCache);
      expect(classifyMpvFailure('error [lavf] avformat_open_input() failed'),
          MpvFailureKind.avformatOpen);
    });
    test('TLS 与 403', () {
      expect(classifyMpvFailure('certificate verify failed'),
          MpvFailureKind.tlsCert);
      expect(classifyMpvFailure('HTTP error 403 Forbidden'),
          MpvFailureKind.http403);
    });
  });

  group('修复阶梯决策', () {
    test('unsafe -> 放行清单 -> 重解析 -> 放弃', () {
      expect(
          nextRepairAction(MpvFailureKind.unsafePlaylist,
              tried: {}, attempts: 0),
          RepairAction.unsafePlaylists);
      expect(
          nextRepairAction(MpvFailureKind.unsafePlaylist,
              tried: {RepairAction.unsafePlaylists}, attempts: 1),
          RepairAction.reResolve);
    });
    test('unknown lavf -> 清强制 -> 强制 -> 重解析', () {
      expect(
          nextRepairAction(MpvFailureKind.unknownLavfFormat,
              tried: {}, attempts: 0),
          RepairAction.clearDemuxer);
      expect(
          nextRepairAction(MpvFailureKind.unknownLavfFormat,
              tried: {RepairAction.clearDemuxer}, attempts: 1),
          RepairAction.forceHlsDemuxer);
    });
    test('最多 4 次（含中转兜底一级）', () {
      expect(
          nextRepairAction(MpvFailureKind.avformatOpen, tried: {}, attempts: 4),
          isNull);
    });
    test('选项覆盖合并', () {
      const a = PlaybackOptionOverrides(forceHlsDemuxer: true);
      final b = a.merge(const PlaybackOptionOverrides(cacheOnDisk: false));
      expect(b.forceHlsDemuxer, isTrue);
      expect(b.cacheOnDisk, isFalse);
    });
  });
  eglTests();
}

// 2026-12-14 真机：X 播放 EGL 失败修复阶梯
void eglTests() {
  group('EGL 硬解失败', () {
    test('分类 dxva2-egl', () {
      expect(
          classifyMpvFailure(
              'error [libmpv_render/dxva2-egl] Failed to create EGL surface'),
          MpvFailureKind.eglSurface);
    });
    test('阶梯先软解后重解析', () {
      expect(
          nextRepairAction(MpvFailureKind.eglSurface, tried: {}, attempts: 0),
          RepairAction.hwdecOff);
      expect(
          nextRepairAction(MpvFailureKind.eglSurface,
              tried: {RepairAction.hwdecOff}, attempts: 1),
          RepairAction.reResolve);
    });
    test('hwdecOff 覆盖合并', () {
      const a = PlaybackOptionOverrides(hwdecOff: true);
      expect(a.merge(const PlaybackOptionOverrides()).hwdecOff, isTrue);
    });
  });
}
