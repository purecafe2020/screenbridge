import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/playback_probe.dart';
import 'package:screenbridge_mobile/core/stream_player.dart';

void main() {
  group('isLiveDuration 直播判断', () {
    test('时长 0 或未知 → 直播', () {
      expect(isLiveDuration(Duration.zero), isTrue);
    });
    test('有时长 → 点播', () {
      expect(isLiveDuration(const Duration(minutes: 3)), isFalse);
    });
  });

  group('nextChannelIndex 频道切换', () {
    test('下一个/上一个正常移动', () {
      expect(nextChannelIndex(0, 5, 1), 1);
      expect(nextChannelIndex(3, 5, -1), 2);
    });
    test('首尾循环', () {
      expect(nextChannelIndex(4, 5, 1), 0);
      expect(nextChannelIndex(0, 5, -1), 4);
    });
    test('无频道或下标无效 → -1 不切换', () {
      expect(nextChannelIndex(0, 0, 1), -1);
      expect(nextChannelIndex(-1, 5, 1), -1);
      expect(nextChannelIndex(5, 5, 1), -1);
    });
  });

  group('formatPlaybackTime 时间格式化', () {
    test('分:秒', () {
      expect(formatPlaybackTime(Duration.zero), '0:00');
      expect(formatPlaybackTime(const Duration(seconds: 65)), '1:05');
      expect(
          formatPlaybackTime(const Duration(minutes: 12, seconds: 3)), '12:03');
    });
    test('超过一小时带小时位', () {
      expect(
          formatPlaybackTime(const Duration(hours: 1, minutes: 2, seconds: 3)),
          '1:02:03');
    });
    test('负数钳到 0', () {
      expect(formatPlaybackTime(const Duration(seconds: -5)), '0:00');
    });
  });

  group('mergePlaybackHeaders 播放头合并', () {
    test('画面头与声音头合并，声音头覆盖同名', () {
      final merged = mergePlaybackHeaders(
        {'Referer': 'https://a/', 'User-Agent': 'ua-video'},
        {'User-Agent': 'ua-audio'},
      );
      expect(merged, {'Referer': 'https://a/', 'User-Agent': 'ua-audio'});
    });
    test('键名大小写不敏感去重，不留重复 UA', () {
      final merged = mergePlaybackHeaders(
        {'user-agent': 'ua-1'},
        {'User-Agent': 'ua-2'},
      );
      expect(merged.length, 1);
      expect(merged.values.single, 'ua-2');
    });
    test('空输入返回空表', () {
      expect(mergePlaybackHeaders(null, null), isEmpty);
    });
  });

  group('splitPlaybackHeaders UA/Referer 走 mpv 属性', () {
    test('UA 与 Referer 被拆出，其余留在 header-fields', () {
      final split = splitPlaybackHeaders({
        'User-Agent': 'ua',
        'Referer': 'https://www.douyin.com/',
        'X-Custom': '1',
      });
      expect(split.userAgent, 'ua');
      expect(split.referrer, 'https://www.douyin.com/');
      expect(split.rest, {'X-Custom': '1'});
    });
    test('大小写不敏感，referrer 拼法也认', () {
      final split =
          splitPlaybackHeaders({'user-agent': 'ua', 'referrer': 'https://x/'});
      expect(split.userAgent, 'ua');
      expect(split.referrer, 'https://x/');
      expect(split.rest, isEmpty);
    });
    test('无 UA/Referer 时为 null（播放器复位）', () {
      final split = splitPlaybackHeaders(const {});
      expect(split.userAgent, isNull);
      expect(split.referrer, isNull);
    });
  });

  group('formatPlaybackError 播放失败诊断', () {
    test('403 归类 + 合流频道 + 主机，不含完整签名地址', () {
      final msg = formatPlaybackError(
        'Failed to open https://rr1.googlevideo.com/videoplayback?sig=secret. HTTP error 403 Forbidden',
        url: 'https://rr1.googlevideo.com/videoplayback?sig=secret',
        separateAudio: true,
      );
      expect(msg, contains('403'));
      expect(msg, contains('合流频道'));
      expect(msg, contains('rr1.googlevideo.com'));
    });
    test('404 与网络错误分别归类', () {
      expect(
          formatPlaybackError('HTTP error 404 Not Found',
              url: 'https://cdn.example.com/a.mp4', group: '抖音'),
          contains('404'));
      expect(
          formatPlaybackError('Connection timed out',
              url: 'https://cdn.example.com/a.mp4'),
          contains('连不上'));
    });
    test('证书错误优先归类（即使原文含 Failed to open）+ 阶段标注', () {
      const err =
          'TLS certificate verification failed. Failed to open https://rr5---sn-a5msen7.googlevideo.com/videoplayback?expire=1';
      expect(isTlsCertError(err), isTrue);
      final msg = formatPlaybackError(err,
          url:
              'https://rr5---sn-a5msen7.googlevideo.com/videoplayback?expire=1',
          separateAudio: true,
          stageNote: '（含跳过证书校验重试仍失败）');
      expect(msg, contains('证书校验失败'));
      expect(msg, contains('跳过证书校验重试仍失败'));
      expect(msg, contains('合流频道'));
    });
    test('HLS 格式误探不误判证书（OLED 清单真机形态）', () {
      const err = 'error [ffmpeg/demuxer] mov,mp4,m4a,3gp,3g2,mj2: '
          'error reading header | error [lavf] avformat_open_input() failed | '
          'error [cplayer] Failed to recognize file format';
      expect(isFormatError(err), isTrue);
      expect(isTlsCertError(err), isFalse);
      final msg = formatPlaybackError(err,
          url: 'https://manifest.googlevideo.com/api/manifest/hls/x');
      expect(msg, contains('格式不支持'));
      expect(msg, isNot(contains('证书')));
    });
    test('needsForcedHlsDemuxer 只认无扩展名清单', () {
      expect(
          needsForcedHlsDemuxer(
              'https://manifest.googlevideo.com/api/manifest/hls/playlist/x'),
          isTrue);
      expect(
          playbackDemuxerProperties(
                  'https://manifest.googlevideo.com/api/manifest/hls/x')[
              'demuxer-lavf-format'],
          'hls');
      // 普通合成流/合流地址（可播视频走的路）不强制，防回归
      expect(
          needsForcedHlsDemuxer(
              'https://rr3.googlevideo.com/videoplayback?expire=1'),
          isFalse);
      expect(
          needsForcedHlsDemuxer('https://video.twimg.com/x/pl.m3u8'), isFalse);
      // MP4/m4s 显式 mov 提示（B站 durl 206 却 format
      // unrecognized：覆盖上一频道 HLS 强制残留）；不写空串
      expect(
          playbackDemuxerProperties('https://cdn.example.com/a.mp4')[
              'demuxer-lavf-format'],
          'mov');
      expect(
          playbackDemuxerProperties(
                  'https://upos-sz-mirror.bilivideo.com/x.m4s?e=1')[
              'demuxer-lavf-format'],
          'mov');
      expect(
          playbackDemuxerProperties(
                  'https://aweme.snssdk.com/aweme/v1/play/?video_id=1')[
              'demuxer-lavf-format'],
          'mov');
      expect(
          playbackDemuxerProperties('https://cdn.example.com/a.flv')[
              'demuxer-lavf-format'],
          'flv');
      expect(
          playbackDemuxerProperties(
                  'https://manifest.googlevideo.com/api/manifest/hls/x')[
              'reset-on-next-file'],
          'demuxer-lavf-format');
    });
    test('load-unsafe-playlists 只放行 http(s) 解析流', () {
      // X twimg master 清单跨主机绝对地址被 mpv 默认拒绝
      expect(
          playbackPlaylistProperties(
                  'https://video.twimg.com/ext_tw_video/pl.m3u8')[
              'load-unsafe-playlists'],
          'yes');
      // 外挂音轨是网络流同样放行
      expect(
          playbackPlaylistProperties('/tmp/merged.flv',
              audioUrl:
                  'https://cdn.example.com/a.m3u8')['load-unsafe-playlists'],
          'yes');
      // 合并产物本地单文件复位，不放宽本地播放列表
      expect(
          playbackPlaylistProperties(
              '/tmp/merged.flv')['load-unsafe-playlists'],
          'no');
    });
    test('hwdec 软解修复与 audio-files 预置值', () {
      expect(
          playbackHwdecProperties(
              const PlaybackOptionOverrides(hwdecOff: true))['hwdec'],
          'no');
      expect(playbackHwdecProperties(const PlaybackOptionOverrides())['hwdec'],
          'auto-safe');
      // 预置走 change-list clr+append 原始地址：append 单
      // 元素不转义，绝不能加 %<字节长>% 前缀（属性/命令
      // 接口不解析，整串变坏文件名，2026-12-15 真机回归）
      expect(audioFilesPresetCommands(''), [
        ['change-list', 'audio-files', 'clr'],
      ]);
      expect(
          audioFilesPresetCommands('http://127.0.0.1:34512/1797312785171689-3'),
          [
            ['change-list', 'audio-files', 'clr'],
            [
              'change-list',
              'audio-files',
              'append',
              'http://127.0.0.1:34512/1797312785171689-3'
            ],
          ]);
      // 含逗号/分号的地址也原样单元素追加，不切碎不转义
      expect(audioFilesPresetCommands('https://e/a,b;c').last.last,
          'https://e/a,b;c');
      // 空外部文件名假错误（抖音真机：播放正常报失败）
      expect(isEmptyExternalFileError("Cannot open file '': Invalid argument"),
          isTrue);
      expect(isEmptyExternalFileError('Failed to open .'), isTrue);
      expect(isEmptyExternalFileError('Can not open external file .'), isTrue);
      expect(isEmptyExternalFileError('Failed to open https://e/a.m4a'), isFalse);
      expect(
          isExternalAudioError("Cannot open file '': Invalid argument"), isTrue);
      expect(isExternalAudioError('Can not open external file.'), isTrue);
      expect(isExternalAudioError('error running command audio-add'), isTrue);
      expect(isExternalAudioError('HTTP error 403'), isFalse);
    });
    test('playbackCacheProperties 有目录才开磁盘缓存', () {
      final withDir = playbackCacheProperties(r'C:\Users\x\mpv-cache');
      expect(withDir['cache'], 'yes');
      expect(withDir['cache-on-disk'], 'yes');
      expect(withDir['cache-dir'], r'C:\Users\x\mpv-cache');
      // 建不出目录：关磁盘缓存保播放，不再 Failed to create file cache
      final noDir = playbackCacheProperties(null);
      expect(noDir['cache-on-disk'], 'no');
      expect(noDir.containsKey('cache-dir'), isFalse);
      expect(playbackCacheProperties('')['cache-on-disk'], 'no');
    });
    test('外挂音轨清单 + HLS 画面一并强制 hls demuxer', () {
      expect(
          playbackDemuxerProperties('https://cdn.example.com/v.m3u8',
                  audioUrl:
                      'https://manifest.googlevideo.com/api/manifest/hls/a')[
              'demuxer-lavf-format'],
          'hls');
      // 画面 mp4 + 音轨清单不强制，免探坏画面
      expect(
          playbackDemuxerProperties('https://cdn.example.com/v.mp4',
              audioUrl: 'https://manifest.googlevideo.com/api/manifest/hls/a'),
          isEmpty);
    });
    test('hasRealTrackId 占位轨不算挂载成功', () {
      // media_kit 默认 Tracks 含 auto/no 占位，旧验证恒真
      // 导致合流/X 独立音轨无声也不提示（Windows 真机）
      expect(hasRealTrackId(['auto', 'no']), isFalse);
      expect(hasRealTrackId(const []), isFalse);
      expect(hasRealTrackId(['auto', 'no', '1']), isTrue);
    });
    test('isTlsCertError 不误伤普通错误', () {
      expect(isTlsCertError('HTTP error 403 Forbidden'), isFalse);
      expect(isTlsCertError('Connection timed out'), isFalse);
      // P1: 裸 handshake 不再触发跳过证书校验
      expect(isTlsCertError('SSL handshake failed'), isFalse);
    });
    test('未知错误保留原文截断', () {
      final msg =
          formatPlaybackError('x' * 200, url: 'https://cdn.example.com/a.mp4');
      expect(msg, contains('播放器报错'));
      expect(msg.length, lessThan(220));
    });
  });

  group('watchdogNextStage 播放看门狗回退', () {
    PlaybackFallbackStage? next(
      PlaybackFallbackStage stage, {
      int elapsedSec = 11,
      bool advanced = false,
      bool canLower = true,
      bool backend = true,
    }) =>
        watchdogNextStage(
          stage: stage,
          elapsed: Duration(seconds: elapsedSec),
          positionAdvanced: advanced,
          canLowerQuality: canLower,
          backendConfigured: backend,
        );

    test('位置已推进永不触发', () {
      expect(next(PlaybackFallbackStage.primary, advanced: true), isNull);
    });
    test('未到 10 秒不触发', () {
      expect(next(PlaybackFallbackStage.primary, elapsedSec: 9), isNull);
    });
    test('回退顺序：限高 -> 解析服务 -> 如实报错', () {
      expect(next(PlaybackFallbackStage.primary),
          PlaybackFallbackStage.lowerQuality);
      expect(next(PlaybackFallbackStage.lowerQuality),
          PlaybackFallbackStage.backend);
      expect(next(PlaybackFallbackStage.backend), PlaybackFallbackStage.giveUp);
      expect(next(PlaybackFallbackStage.giveUp), isNull);
    });
    test('open/挂载进行中不抢先降级（1080 合流被降 360p 真机）', () {
      expect(
          watchdogNextStage(
            stage: PlaybackFallbackStage.primary,
            elapsed: const Duration(seconds: 17),
            positionAdvanced: false,
            canLowerQuality: true,
            backendConfigured: true,
            openInFlight: true,
          ),
          isNull);
      // open 返回后仍没推进：立即回退，不无限等
      expect(
          watchdogNextStage(
            stage: PlaybackFallbackStage.primary,
            elapsed: const Duration(seconds: 17),
            positionAdvanced: false,
            canLowerQuality: true,
            backendConfigured: true,
          ),
          PlaybackFallbackStage.lowerQuality);
    });
    test('不支持限高时跳过该级', () {
      expect(next(PlaybackFallbackStage.primary, canLower: false),
          PlaybackFallbackStage.backend);
    });
    test('没配解析服务时跳过该级', () {
      expect(next(PlaybackFallbackStage.lowerQuality, backend: false),
          PlaybackFallbackStage.giveUp);
      expect(
          next(PlaybackFallbackStage.primary, canLower: false, backend: false),
          PlaybackFallbackStage.giveUp);
    });
  });

  group('playbackNetworkProperties 最小网络属性集', () {
    test('已知良好集 + ffmpeg http 重连补全（2026-12-15 深度测试）', () {
      final props = playbackNetworkProperties();
      expect(
          props.keys, containsAll(['network-timeout', 'cache-pause-initial']));
      // HLS 分段/RST 断连重连；不含 at_eof/http_error 重试
      expect(props['stream-lavf-o'], contains('reconnect_streamed=1'));
      expect(props['stream-lavf-o'],
          contains('reconnect_on_network_error=1'));
      expect(props['stream-lavf-o'], isNot(contains('reconnect_at_eof')));
      expect(
          props['stream-lavf-o'], isNot(contains('reconnect_on_http_error')));
      // http-proxy 每次都写空串复位，防上一形态残留
      expect(props['http-proxy'], '');
    });
    test('有代理才加 http-proxy', () {
      expect(
          playbackNetworkProperties(
              proxy: 'http://127.0.0.1:7890')['http-proxy'],
          'http://127.0.0.1:7890');
      expect(playbackNetworkProperties(proxy: '')['http-proxy'], '');
    });
  });

  group('代理解析', () {
    test('环境变量优先 HTTPS_PROXY 并补 scheme', () {
      expect(parseProxyFromEnv({'HTTPS_PROXY': '127.0.0.1:7890'}),
          'http://127.0.0.1:7890');
      // mpv http-proxy 不认 socks，喂进去请求畸形，直接不用
      expect(parseProxyFromEnv({'https_proxy': 'socks5://127.0.0.1:1080'}),
          isNull);
      expect(parseProxyFromEnv({}), isNull);
    });
    test('Windows ProxyServer 单值与分协议形态', () {
      expect(
          parseWindowsProxyServer('127.0.0.1:7890'), 'http://127.0.0.1:7890');
      expect(
          parseWindowsProxyServer('http=127.0.0.1:8080;https=127.0.0.1:7890'),
          'http://127.0.0.1:7890');
      expect(parseWindowsProxyServer(''), isNull);
    });
  });

  group('formatMpvLogDiagnostic 日志诊断', () {
    test('只取 error/warn、脱敏 URL、限行数', () {
      final out = formatMpvLogDiagnostic([
        'info [cplayer] Playing https://video.twimg.com/a/b.mp4?sig=secret',
        'warn [ffmpeg] Failed to open https://video.twimg.com/a/b.mp4?sig=secret',
        'error [lavf] HTTP error 403 Forbidden',
      ]);
      expect(out, contains('video.twimg.com'));
      expect(out, isNot(contains('sig=secret')));
      expect(out, contains('403'));
      expect(out, isNot(contains('Playing')));
    });
    test('无可用行返回空串', () {
      expect(formatMpvLogDiagnostic(['info [x] hi']), '');
      expect(formatMpvLogDiagnostic([]), '');
    });
  });

  group('bufferingFraction 缓冲进度', () {
    test('点播用已缓冲位置/时长', () {
      expect(
          bufferingFraction(
              buffered: const Duration(seconds: 30),
              duration: const Duration(seconds: 120),
              percentage: 0),
          0.25);
    });
    test('时长未知退回填充百分比', () {
      expect(
          bufferingFraction(
              buffered: Duration.zero, duration: Duration.zero, percentage: 40),
          0.4);
    });
    test('无数据不可测返回 null，不编造', () {
      expect(
          bufferingFraction(
              buffered: Duration.zero, duration: Duration.zero, percentage: 0),
          isNull);
    });
    test('超界钳制', () {
      expect(
          bufferingFraction(
              buffered: const Duration(seconds: 200),
              duration: const Duration(seconds: 100),
              percentage: 0),
          1.0);
    });
  });

  group('stageProgress 阶梯引导进度', () {
    test('解析/连接不可测为动画指示', () {
      expect(stageProgress(PlaybackStage.parsing), isNull);
      expect(stageProgress(PlaybackStage.connecting), isNull);
      expect(stageProgress(PlaybackStage.failed), isNull);
    });
    test('解析成功 1/4，缓冲段内推进，播放满格', () {
      expect(stageProgress(PlaybackStage.parsed), 0.25);
      expect(stageProgress(PlaybackStage.buffering, buffering: 0), 0.5);
      expect(stageProgress(PlaybackStage.buffering, buffering: 1), 0.9);
      expect(stageProgress(PlaybackStage.buffering), isNull);
      expect(stageProgress(PlaybackStage.playing), 1.0);
    });
    test('阶梯序号', () {
      expect(stageStepIndex(PlaybackStage.parsing), 0);
      expect(stageStepIndex(PlaybackStage.connecting), 1);
      expect(stageStepIndex(PlaybackStage.buffering), 2);
      expect(stageStepIndex(PlaybackStage.playing), 3);
      expect(stageStepIndex(PlaybackStage.failed), -1);
    });
  });
  group('403 请求形态恢复', () {
    test('split 清洗：逐跳头剔除、重复头去重、CRLF 清洗', () {
      final split = splitPlaybackHeaders({
        'User-Agent': 'ua\r\nInjected: 1',
        'Referer': 'https://x.com/',
        'referrer': 'https://dup.example/',
        'Range': 'bytes=0-1023',
        'Host': 'video.twimg.com',
        'X-Custom': 'a,b,c',
        'x-custom': 'dup',
        'Empty': '  ',
      });
      expect(split.userAgent, 'ua Injected: 1');
      expect(split.referrer, 'https://dup.example/');
      expect(split.rest, {'X-Custom': 'a,b,c'});
    });
    test('normalizeMpvProxy 只认 http/https 且需 host', () {
      expect(normalizeMpvProxy('127.0.0.1:7890'), 'http://127.0.0.1:7890');
      expect(normalizeMpvProxy('https://127.0.0.1:7890'),
          'https://127.0.0.1:7890');
      expect(normalizeMpvProxy('socks5://127.0.0.1:1080'), isNull);
      expect(normalizeMpvProxy('http://'), isNull);
      expect(normalizeMpvProxy(''), isNull);
      expect(normalizeMpvProxy(null), isNull);
    });
    test('next403Variant 顺序：去代理 -> 极简头 -> 无', () {
      expect(
          next403Variant(proxyUsed: true, tried: {}), PlaybackVariant.noProxy);
      expect(next403Variant(proxyUsed: true, tried: {PlaybackVariant.noProxy}),
          PlaybackVariant.minimalHeaders);
      expect(next403Variant(proxyUsed: false, tried: {}),
          PlaybackVariant.minimalHeaders);
      expect(
          next403Variant(proxyUsed: true, tried: {
            PlaybackVariant.noProxy,
            PlaybackVariant.minimalHeaders,
          }),
          isNull);
    });
    test('isHttp403Error 与头诊断不含头值', () {
      expect(isHttp403Error('HTTP error 403 Forbidden'), isTrue);
      expect(isHttp403Error('HTTP error 404'), isFalse);
      final d = formatHeaderDiagnostic(
        headerNames: ['User-Agent', 'Referer'],
        proxyDescription: 'registry:127.0.0.1',
        variant: PlaybackVariant.normal,
      );
      expect(d, contains('headers=User-Agent,Referer'));
      expect(d, contains('proxy=registry:127.0.0.1'));
    });
  });
  group('track-list 原始轨表外挂轨身份', () {
    test('只提取 external 音轨，带 filename 身份', () {
      final tracks = externalAudioTracksFromTrackListJson(
          '[{"id":1,"type":"video","external":false},'
          '{"id":1,"type":"audio","external":false,"title":"内部"},'
          '{"id":2,"type":"audio","external":true,"title":"x",'
          '"external-filename":"http://127.0.0.1:9/abc-token"},'
          '{"id":1,"type":"sub","external":true}]');
      expect(tracks.length, 1);
      expect(tracks.single.id, '2');
      expect(tracks.single.filename, 'http://127.0.0.1:9/abc-token');
    });
    test('畸形 JSON 返回空不抛错', () {
      expect(externalAudioTracksFromTrackListJson('nope'), isEmpty);
      expect(externalAudioTracksFromTrackListJson('{}'), isEmpty);
    });
    test('filename 身份：精确/路径尾段认，空与异址不认', () {
      expect(externalFilenameMatches('http://a/x', 'http://a/x'), isTrue);
      expect(
          externalFilenameMatches(
              'http://127.0.0.1:1/tok12345', 'http://127.0.0.1:2/tok12345'),
          isTrue);
      expect(externalFilenameMatches('', 'http://a/x'), isFalse);
      expect(externalFilenameMatches('http://a/y', 'http://a/x'), isFalse);
    });
  });
  group('externalAudioTrackIds 切源清外挂轨', () {
    test('uri/external-audio 轨摘除，内部轨保留', () {
      expect(
          externalAudioTrackIds([
            (id: '1', title: null, uri: false),
            (id: '2', title: 'external-audio', uri: true),
            (id: 'auto', title: null, uri: false),
            (id: '3', title: 'x', uri: true),
          ]),
          ['2', '3']);
    });
  });
}
