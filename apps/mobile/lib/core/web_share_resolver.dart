import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'hls_recorder.dart';
import 'parse_backend.dart';
import 'platform_login.dart';
import 'l10n.dart';
import 'playback_probe.dart' show cappedRangeGetStatus;
import 'stream_resolver.dart';
import 'web_page.dart';

/// 通用分享页解析器：X / Instagram / Facebook / Reddit / TikTok /
/// Threads / Twitch / Dailymotion 与快手 / 微博 / 小红书 / 西瓜 /
/// 头条 / 皮皮虾 / 学习强国 / 央视频，以及日韩/国际流媒体
/// （TVer / ABEMA / NHK / Niconico / Naver TV / KakaoTV /
/// Bstation / iQIYI 国际版 / WeTV / Viu / meWATCH / TrueID / LiTV）等平台的分享链接，
/// 统一走 App 内 WebView 打开
/// 分享页、提取页面已暴露的播放地址（与抖音同一机制，见
/// web_page.dart）。提取不到时自动转交用户配置的解析服务，
/// 仍失败才如实报错并附诊断摘要。
///
/// 合规底线（与 docs/parsing-compliance.md 对应）：
/// - 只打开用户主动粘贴的单个分享链接，不批量、不爬取；
/// - 只提取页面自己暴露给访客/用户会话的播放地址：不伪造签名、
///   不注入脚本、不读 Cookie、不绕登录墙/付费墙/地区限制；
/// - 需要登录才能看的内容提取不到就如实说明，引导用户用自己的
///   账号在官方 App 打开或配置自建解析服务（Cookie 在用户服务器）；
/// - 优酷/爱奇艺/芒果TV/腾讯视频等 DRM/付费墙平台不在此认领，
///   交解析服务/引导，不假装能解（见 docs/parsing-coverage.md）；
/// - Coupang Play / TVING / Wavve / CatchPlay 同为 DRM/付费墙，
///   不认领、不绕地区限制，只给诚实引导（见 guideOnlyPlatformFor）。
class WebShareResolver implements StreamResolver {
  const WebShareResolver();

  static const mobileUa =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.6099.230 Mobile Safari/537.36';
  static const desktopUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.6099.230 Safari/537.36';

  @override
  String get label => S.tr('平台分享链接');

  @override
  String get inputHint => S.tr('贴各平台视频分享链接');

  @override
  bool canHandle(String url) {
    if (!webViewResolverSupported(
        isAndroid: Platform.isAndroid, isWindows: Platform.isWindows)) {
      return false;
    }
    return webSharePlatformFor(url) != null;
  }

  @override
  Future<ResolvedStream> resolve(String url) async {
    await refreshEgressBeforeResolve();
    final target = url.trim();
    final platform = webSharePlatformFor(target);
    if (platform == null) {
      throw StreamSourceException(S.tr('这个链接不属于已支持的平台分享页。'));
    }
    // yt-dlp 提取器强的日韩平台（TVer 等）：配了自建解析服务就
    // 先走后端（页面本身不向访客暴露播放地址，WebView 干等
    // 20 秒×2 只是浪费）；后端失败再回 App 内提取兜底。
    // 已登录自己账号时登录态只在 App 内 WebView 会话里，
    // 后端拿不到——跳过后端优先，先 App 内借会话重试，
    // 失败仍由 resolveViaBackendOrThrow 转交后端兜底。
    final loggedIn = platformLoginSpecFor(platform.id) != null &&
        await PlatformLoginState.isLoggedIn(platform.id);
    var backendAttempted = false;
    String? backendFailure;
    if (platform.preferBackend &&
        ParseBackend.configured &&
        !loggedIn &&
        !backendCircuitIsOpen()) {
      backendAttempted = true;
      try {
        final resolved = await const RemoteParserResolver().resolve(target);
        noteBackendAttemptResult(null);
        return resolved;
      } catch (e) {
        // 落到下面 App 内提取；记住已转交结果，最终不再
        // 重复转交第二次（审核 2026-12-22）。
        backendFailure = e is StreamSourceException ? e.message : '$e';
        noteBackendAttemptResult(backendFailure);
      }
    }
    final uas = platform.preferDesktopUa
        ? const [desktopUa, mobileUa]
        : const [mobileUa, desktopUa];
    // Facebook share/v/<code> 先解重定向到 canonical
    // watch/reel 地址，再依次试桌面/m 移动版页面：分享页
    // 本身常是登录墙中间页，html 很大却无任何播放键
    // （真机 2026-12-15，37 秒全失败）。
    var attempts = <({String url, String ua})>[
      for (final ua in uas) (url: target, ua: ua),
    ];
    if (platform.id == 'facebook') {
      final canonical = await resolveFacebookShareUrl(target);
      attempts = facebookAttemptUrls(target, canonical);
    }
    WebPageData? lastPage;
    Object? lastLoadError;
    // 首个 UA 只拿到带水印候选时先留兜底，换 UA 再找
    // 无水印档（TikTok downloadAddr / 快手带水印 mp4Url
    // 等）；都找不到才用带水印的，不中断播放。
    (WebShareVideo, String)? pendingWatermarked;
    for (var attemptIndex = 0; attemptIndex < attempts.length; attemptIndex++) {
      final attempt = attempts[attemptIndex];
      final ua = attempt.ua;
      final WebPageData page;
      try {
        page = await fetchWebPage(attempt.url, ua, const Duration(seconds: 15));
      } on PlatformException catch (e) {
        if (e.code == 'WEBVIEW2_MISSING') {
          throw StreamSourceException(S.tr(
            '这台 Windows 电脑没有安装 WebView2 运行时，无法在 App 内解析分享链接。请安装微软 WebView2 Runtime 后重试；也可以在平台里复制直链后粘贴播放。',
          ));
        }
        lastLoadError = e;
        continue;
      } catch (e) {
        lastLoadError = e;
        continue;
      }
      lastPage = page;
      final video = extractWebShareVideo(page, platform);
      if (video != null &&
          video.watermarkedUrls.contains(video.candidates.first) &&
          attemptIndex + 1 < attempts.length) {
        pendingWatermarked ??= (video, ua);
        continue;
      }
      if (video != null) {
        // candidates 已由 extractWebShareVideo 按统一评分
        // （webShareCandidateScore）排好序，这里直接取序，
        // 不再二次重排——旧逻辑提取按来源序、播放再按
        // 文件/HLS 重排，两套规则互相打架（高清键候选会被
        // 带高度数字的低清候选挤掉等）。
        final ordered = video.candidates;
        var chosen = ordered.first;
        // 备选保留次选候选：优先 HLS（完整档常以清单暴露），
        // 没有 HLS 时保留下一个单文件——首选若是预览流
        // （Facebook 只抓到 10 秒预览教训），播放层可自动
        // 换备选，而不是其余候选全部丢弃无路可退。
        var fallback = ordered.firstWhere(
          (u) =>
              u != chosen && isHlsUrl(u) && !video.watermarkedUrls.contains(u),
          orElse: () => '',
        );
        if (fallback.isEmpty) {
          fallback = ordered.firstWhere(
              (u) => u != chosen && !video.watermarkedUrls.contains(u),
              orElse: () => '');
        }
        if (fallback.isEmpty) {
          fallback = ordered.firstWhere((u) => u != chosen, orElse: () => '');
        }
        // Reddit 的 og:video 是无声的 DASH 分离画面流；同 id 的
        // HLSPlaylist 是音画合一清单，验证可达才用，否则回退原地址。
        final hls = deriveRedditHlsUrl(chosen);
        if (hls != null && await _isReachable(hls, platform)) {
          chosen = hls;
        }
        final name = video.title.isNotEmpty
            ? video.title
            : S.tr('{p}视频', {'p': S.tr(platform.displayName)});
        final headers = {
          'Referer': platform.referer,
          'User-Agent': ua,
        };
        // 多档清晰度：同组多频道（qualityLabel），默认最高档
        // 在前，播放器清晰度菜单可切并保留进度。档位只收
        // 明确绑定同一内容的候选（见 webShareQualityTiers），
        // 推荐位候选不冒充档位；只有一档时单频道如实呈现，
        // 不假装可选。Reddit 派生 HLS 时档位是无声 DASH，
        // 不出档位频道。
        final tiers = chosen == ordered.first ? video.tiers : const [];
        if (tiers.length >= 2) {
          return ResolvedStream(
            channels: [
              for (var i = 0; i < tiers.length; i++)
                StreamChannel(
                  name: name,
                  url: tiers[i].url,
                  group: S.tr(platform.displayName),
                  headers: headers,
                  fallbackUrl:
                      i == 0 && fallback != tiers[i].url ? fallback : '',
                  durationSec: video.durationSec,
                  qualityLabel: tiers[i].label,
                  isLive: isLiveSourceUrl(target),
                ),
            ],
            sourceUrl: target,
          );
        }
        return ResolvedStream(
          channels: [
            StreamChannel(
              name: name,
              url: chosen,
              group: S.tr(platform.displayName),
              headers: headers,
              fallbackUrl: chosen == ordered.first ? fallback : '',
              durationSec: video.durationSec,
              qualityLabel: tiers.length == 1 && tiers.first.url == chosen
                  ? tiers.first.label
                  : '',
              isLive: isLiveSourceUrl(target),
            ),
          ],
          sourceUrl: target,
        );
      }
      // 明确不可恢复（已删除/验证码）不再换 UA 重试激怒风控。
      final kind = classifyWebSharePage(page);
      if (kind == WebSharePageKind.unavailable ||
          kind == WebSharePageKind.captcha) {
        break;
      }
    }
    if (pendingWatermarked != null) {
      final (video, ua) = pendingWatermarked;
      final ordered = video.candidates;
      final chosen = ordered.first;
      final fallback = ordered.firstWhere((u) => u != chosen, orElse: () => '');
      return ResolvedStream(
        channels: [
          StreamChannel(
            name: video.title.isNotEmpty
                ? video.title
                : S.tr('{p}视频', {'p': S.tr(platform.displayName)}),
            url: chosen,
            group: S.tr(platform.displayName),
            headers: {'Referer': platform.referer, 'User-Agent': ua},
            fallbackUrl: fallback,
            durationSec: video.durationSec,
            isLive: isLiveSourceUrl(target),
          ),
        ],
        sourceUrl: target,
      );
    }
    final failure = lastPage != null
        ? StreamSourceException(
            await _failureMessage(platform, lastPage, loggedIn: loggedIn))
        : StreamSourceException(S.tr(
            '{p}页面加载失败（{e}）。请检查网络后重试；也可以在平台里复制直链后粘贴播放。',
            {
              'p': S.tr(platform.displayName),
              'e': lastLoadError is PlatformException
                  ? (lastLoadError.message ?? lastLoadError.code)
                  : '$lastLoadError',
            },
          ));
    // App 内提取不到 → 转交用户自己的解析服务；preferBackend
    // 已转交过的不重复转交，只并入上次结果。
    return resolveViaBackendOrThrow(target, failure,
        alreadyAttempted: backendAttempted,
        priorBackendFailure: backendFailure);
  }

  Future<String> _failureMessage(WebSharePlatform platform, WebPageData page,
      {bool loggedIn = false}) async {
    final kind = classifyWebSharePage(page);
    final name = S.tr(platform.displayName);
    // 已标记登录仍撞登录墙：标记多半已失效（会话过期/
    // 当初误点登录完成）。自动清标记并引导重新登录，
    // 不让假标记持续跳过后端优先、误导提示（审核
    // 2026-12-22）。
    var effectiveLoggedIn = loggedIn;
    var clearedNote = '';
    if (loggedIn && kind == WebSharePageKind.loginWall) {
      await PlatformLoginState.setLoggedIn(platform.id, false);
      effectiveLoggedIn = false;
      clearedNote = S.tr('（已清除失效的登录标记，请重新登录一次。）');
    }
    final base = switch (kind) {
      WebSharePageKind.loginWall => platformLoginSpecFor(platform.id) != null
          ? S.tr('这个{p}内容需要登录才能看。{h}',
              {'p': name, 'h': platformLoginHint(name, loggedIn: effectiveLoggedIn)})
          : S.tr(
              '这个{p}内容需要登录才能看，App 内解析拿不到播放地址。可以先在{p}里用自己的账号打开确认能播，再复制直链粘贴到这里；或配置自建解析服务并在服务侧放自己的 Cookie。',
              {'p': name},
            ),
      WebSharePageKind.unavailable => S.tr(
          '这个{p}内容可能已被删除或设为私密，页面里没有可播放地址。',
          {'p': name},
        ),
      WebSharePageKind.captcha => S.tr(
          '{p}对这次访问弹出了验证码，App 内解析被风控拦下。稍等一会儿再试，或先在{p}里打开这个内容再回来贴链接。',
          {'p': name},
        ),
      WebSharePageKind.geoRestricted => S.tr(
          '这个{p}内容有地区限制：当前网络所在地区看不到（本工具不绕地区限制）。在该平台允许的地区网络下，或用自己的账号在官方 App 打开确认后再贴链接。',
          {'p': name},
        ),
      WebSharePageKind.drm => S.tr(
          '这个{p}内容受 DRM/付费墙保护，App 内无法提取播放地址（不绕 DRM）。请在官方 App 观看；自有文件可贴直链播放。',
          {'p': name},
        ),
      WebSharePageKind.unknown => S.tr(
          '没能从{p}页面里提取到播放地址（页面结构可能已变化，或该内容不向访客暴露播放地址）。可以稍后重试，或在{p}里复制直链后粘贴播放。{h}',
          {
            'p': name,
            'h': platformLoginSpecFor(platform.id) != null &&
                    !effectiveLoggedIn
                ? platformLoginHint(name, loggedIn: false)
                : '',
          },
        ),
    };
    final diag = WebPageDiagnostics.fromPage(page).format();
    return '$base$clearedNote\n${S.tr('诊断：{d}', {'d': diag})}';
  }

  Future<bool> _isReachable(String url, WebSharePlatform platform) async {
    try {
      final head = await http.head(Uri.parse(url), headers: {
        'Referer': platform.referer,
        'User-Agent': desktopUa,
      }).timeout(const Duration(seconds: 6));
      if (head.statusCode == 200 || head.statusCode == 206) return true;
      if (head.statusCode != 405 && head.statusCode != 403) return false;
      final status = await cappedRangeGetStatus(url, headers: {
        'Referer': platform.referer,
        'User-Agent': desktopUa,
      });
      return status == 200 || status == 206;
    } catch (_) {
      return false;
    }
  }
}

/// 一个受支持的分享页平台（纯数据，可单测）。
class WebSharePlatform {
  const WebSharePlatform({
    required this.id,
    required this.displayName,
    required this.hostHints,
    required this.referer,
    this.preferDesktopUa = false,
    this.preferBackend = false,
  });

  final String id;

  /// 中文名（同时是 l10n key 与频道分组名）。
  final String displayName;
  final List<String> hostHints;
  final String referer;
  final bool preferDesktopUa;

  /// yt-dlp 有专用提取器且页面不暴露播放地址的平台：配了自建
  /// 解析服务时先走后端，App 内 WebView 只作兜底。
  final bool preferBackend;
}

const webSharePlatforms = <WebSharePlatform>[
  // —— 国外 ——
  WebSharePlatform(
    id: 'x',
    displayName: 'X',
    hostHints: ['x.com', 'twitter.com'],
    referer: 'https://x.com/',
    preferDesktopUa: true,
  ),
  WebSharePlatform(
    id: 'instagram',
    displayName: 'Instagram',
    hostHints: ['instagram.com'],
    referer: 'https://www.instagram.com/',
  ),
  WebSharePlatform(
    id: 'facebook',
    displayName: 'Facebook',
    hostHints: ['facebook.com', 'fb.watch', 'fb.com'],
    referer: 'https://www.facebook.com/',
    preferDesktopUa: true,
  ),
  WebSharePlatform(
    id: 'reddit',
    displayName: 'Reddit',
    hostHints: ['reddit.com', 'redd.it'],
    referer: 'https://www.reddit.com/',
    preferDesktopUa: true,
  ),
  WebSharePlatform(
    id: 'tiktok',
    displayName: 'TikTok',
    hostHints: ['tiktok.com'],
    referer: 'https://www.tiktok.com/',
  ),
  WebSharePlatform(
    id: 'threads',
    displayName: 'Threads',
    hostHints: ['threads.net', 'threads.com'],
    referer: 'https://www.threads.net/',
  ),
  WebSharePlatform(
    id: 'twitch',
    displayName: 'Twitch',
    hostHints: ['twitch.tv'],
    referer: 'https://www.twitch.tv/',
    preferDesktopUa: true,
  ),
  WebSharePlatform(
    id: 'dailymotion',
    displayName: 'Dailymotion',
    hostHints: ['dailymotion.com', 'dai.ly'],
    referer: 'https://www.dailymotion.com/',
    preferDesktopUa: true,
  ),
  // —— 日韩 / 国际流媒体 ——
  // 免费广告支持或公开内容：TVer/ABEMA/NHK/Niconico 页面多不向
  // 访客暴露播放地址，yt-dlp 提取器是主路（preferBackend），
  // App 内只作页面恰好暴露地址时的兜底；地区限制如实报错。
  WebSharePlatform(
    id: 'tver',
    displayName: 'TVer',
    hostHints: ['tver.jp'],
    referer: 'https://tver.jp/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  WebSharePlatform(
    id: 'abema',
    displayName: 'ABEMA',
    hostHints: ['abema.tv'],
    referer: 'https://abema.tv/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  WebSharePlatform(
    id: 'nhk',
    displayName: 'NHK',
    hostHints: ['nhk.or.jp', 'nhk.jp'],
    referer: 'https://www.nhk.or.jp/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  WebSharePlatform(
    id: 'niconico',
    displayName: 'Niconico',
    hostHints: ['nicovideo.jp', 'nicochannel.jp'],
    referer: 'https://www.nicovideo.jp/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  WebSharePlatform(
    id: 'naver',
    displayName: 'Naver TV',
    hostHints: ['tv.naver.com', 'naver.me'],
    referer: 'https://tv.naver.com/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  WebSharePlatform(
    id: 'kakao',
    displayName: 'KakaoTV',
    hostHints: ['tv.kakao.com'],
    referer: 'https://tv.kakao.com/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  // 韩国直播双入口（热门国家清单第一批）：CHZZK/SOOP
  // 页面不向访客暴露播放地址，yt-dlp 提取器经自建解析
  // 服务为主路，App 内提取兜底；成人/付费内容不绕。
  WebSharePlatform(
    id: 'chzzk',
    displayName: 'CHZZK',
    hostHints: ['chzzk.naver.com'],
    referer: 'https://chzzk.naver.com/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  WebSharePlatform(
    id: 'soop',
    displayName: 'SOOP',
    hostHints: ['sooplive.co.kr', 'sooplive.com', 'afreecatv.com'],
    referer: 'https://www.sooplive.co.kr/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  WebSharePlatform(
    id: 'bstation',
    displayName: 'Bstation',
    hostHints: ['bilibili.tv'],
    referer: 'https://www.bilibili.tv/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  WebSharePlatform(
    id: 'iqiyi-intl',
    displayName: 'iQIYI 国际版',
    hostHints: ['iq.com'],
    referer: 'https://www.iq.com/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  WebSharePlatform(
    id: 'wetv',
    displayName: 'WeTV',
    hostHints: ['wetv.vip'],
    referer: 'https://wetv.vip/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  // 热门国家清单第2批（新马泰/港台现成解析）：只解析
  // 免费公开内容，VIP/Prime/付费频道用自己账号官方观看，
  // DRM 不碰；页面不暴露地址时经自建解析服务为主路。
  WebSharePlatform(
    id: 'mewatch',
    displayName: 'meWATCH',
    hostHints: ['mewatch.sg'],
    referer: 'https://www.mewatch.sg/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  WebSharePlatform(
    id: 'trueid',
    displayName: 'TrueID',
    hostHints: ['trueid.net'],
    referer: 'https://trueid.net/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  WebSharePlatform(
    id: 'litv',
    displayName: 'LiTV',
    hostHints: ['litv.tv'],
    referer: 'https://www.litv.tv/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  WebSharePlatform(
    id: 'viu',
    displayName: 'Viu',
    hostHints: ['viu.com'],
    referer: 'https://www.viu.com/',
    preferDesktopUa: true,
    preferBackend: true,
  ),
  // —— 国内 ——
  WebSharePlatform(
    id: 'kuaishou',
    displayName: '快手',
    hostHints: ['kuaishou.com', 'gifshow.com'],
    referer: 'https://www.kuaishou.com/',
  ),
  WebSharePlatform(
    id: 'weibo',
    displayName: '微博',
    hostHints: ['weibo.com', 'weibo.cn'],
    referer: 'https://weibo.com/',
  ),
  WebSharePlatform(
    id: 'xiaohongshu',
    displayName: '小红书',
    hostHints: ['xiaohongshu.com', 'xhslink.com'],
    referer: 'https://www.xiaohongshu.com/',
  ),
  WebSharePlatform(
    id: 'ixigua',
    displayName: '西瓜视频',
    hostHints: ['ixigua.com'],
    referer: 'https://www.ixigua.com/',
    preferDesktopUa: true,
  ),
  WebSharePlatform(
    id: 'toutiao',
    displayName: '今日头条',
    hostHints: ['toutiao.com'],
    referer: 'https://www.toutiao.com/',
  ),
  WebSharePlatform(
    id: 'pipix',
    displayName: '皮皮虾',
    hostHints: ['pipix.com'],
    referer: 'https://h5.pipix.com/',
  ),
  WebSharePlatform(
    id: 'xuexi',
    displayName: '学习强国',
    hostHints: ['xuexi.cn'],
    referer: 'https://www.xuexi.cn/',
    preferDesktopUa: true,
  ),
  WebSharePlatform(
    id: 'yangshipin',
    displayName: '央视频',
    hostHints: ['yangshipin.cn'],
    referer: 'https://www.yangshipin.cn/',
    preferDesktopUa: true,
  ),
];

/// 按域名判定分享页平台（纯函数）。抖音/B站/YouTube 有专用解析器，
/// 不在这里认领；Vimeo 走官方直链引导。
WebSharePlatform? webSharePlatformFor(String url) {
  // 按 host 精确匹配（子串匹配会误伤：pipix.com 含 x.com/）。
  final host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
  if (host.isEmpty) return null;
  for (final p in webSharePlatforms) {
    for (final domain in p.hostHints) {
      if (host == domain || host.endsWith('.$domain')) return p;
    }
  }
  return null;
}

/// DRM/付费墙平台（纯数据）：不认领解析，只给诚实引导。
/// Coupang Play / TVING / Wavve / CatchPlay 与 Netflix 同类：
/// Widevine DRM + 付费订阅 + 地区限制，yt-dlp 无提取器，
/// 本工具不绕 DRM、不绕地区、不假装支持。
class GuideOnlyPlatform {
  const GuideOnlyPlatform(this.displayName, this.hostHints);
  final String displayName;
  final List<String> hostHints;
}

const guideOnlyPlatforms = <GuideOnlyPlatform>[
  GuideOnlyPlatform('Coupang Play', ['coupangplay.com']),
  GuideOnlyPlatform('TVING', ['tving.com']),
  GuideOnlyPlatform('Wavve', ['wavve.com']),
  GuideOnlyPlatform('CatchPlay', ['catchplay.com']),
  GuideOnlyPlatform('Netflix', ['netflix.com']),
];

/// 链接是否属于 DRM 引导平台（纯函数），命中返回平台名。
String? guideOnlyPlatformFor(String url) {
  final host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
  if (host.isEmpty) return null;
  for (final p in guideOnlyPlatforms) {
    for (final domain in p.hostHints) {
      if (host == domain || host.endsWith('.$domain')) {
        return p.displayName;
      }
    }
  }
  return null;
}

/// 一档清晰度（纯数据）：同一内容的某个档位地址。
class WebShareQualityTier {
  const WebShareQualityTier(
      {required this.url, required this.label, required this.score});
  final String url;

  /// 档位标签：1080p / 720p / HD / SD / 超清 等。
  final String label;

  /// 排序分（越大越清晰）：高度优先，HD/SD 按等效高度。
  final int score;
}

class WebShareVideo {
  const WebShareVideo(
      {required this.candidates,
      this.title = '',
      this.durationSec = 0,
      this.tiers = const [],
      this.watermarkedUrls = const {}});

  /// 按偏好排序的候选播放地址（高清键在前）。
  final List<String> candidates;
  final String title;

  /// 清晰度档位（高→低，绑定同一内容才收，见
  /// webShareQualityTiers）；不足两档时可能只有一档或为空，
  /// 调用方只有一档就单频道如实呈现，不假装可选。
  final List<WebShareQualityTier> tiers;

  /// 页面声明的目标时长（秒，0=未知）：预览流识别用——
  /// 实际可播时长远小于目标即疑似只抓到预览片段。
  final int durationSec;

  /// 已知带水印的候选（downloadAddr/playwm/logo_name 等
  /// 标记）：排序垫底、档位不收、备选尽量不用。
  final Set<String> watermarkedUrls;
}

/// 页面声明时长提取（纯函数）：og:video:duration 优先，
/// 其次 JSON duration/playable_duration/video_duration
/// 字段（取最大值，推荐位短视频时长不会压过目标长视频；
/// 封顶 12 小时防脏数据）。
int extractWebShareDurationSec(WebPageData page) {
  final texts = [page.html, ...page.globals.values];
  for (final text in texts) {
    final og = _metaContent(text, 'og:video:duration');
    final v = int.tryParse(og ?? '');
    if (v != null && v > 0 && v <= 43200) return v;
  }
  var best = 0;
  final re = RegExp(
      r'"(?:playable_duration|video_duration|duration)"\s*:\s*(\d{1,6})');
  for (final text in texts) {
    for (final m in re.allMatches(text)) {
      final v = int.tryParse(m.group(1) ?? '') ?? 0;
      if (v > best && v <= 43200) best = v;
    }
  }
  return best;
}

/// 是否疑似预览流（纯函数）：目标时长已知且较长，实际
/// 可播时长不足目标 40% —— 只抓到预览片段的典型形态。
bool isPreviewSuspect({
  required int expectedSec,
  required Duration actual,
}) =>
    expectedSec >= 30 &&
    actual > Duration.zero &&
    actual.inSeconds < expectedSec * 0.4;

enum WebSharePageKind {
  loginWall,
  unavailable,
  captcha,
  geoRestricted,
  drm,
  unknown
}

/// 页面分类（纯函数）：提取失败时给诚实原因。
/// Facebook 分享链尝试序列（纯函数）：canonical 桌面 →
/// m.facebook 移动 → 原链桌面，去重封顶 3 次防耗时失控。
List<({String url, String ua})> facebookAttemptUrls(
    String target, String? canonical) {
  final out = <({String url, String ua})>[];
  void add(String? url, String ua) {
    if (url == null || url.isEmpty) return;
    if (out.any((a) => a.url == url && a.ua == ua)) return;
    out.add((url: url, ua: ua));
  }

  add(canonical, WebShareResolver.desktopUa);
  final mobileBase = canonical ?? target;
  add(mobileBase.replaceFirst('www.facebook.com', 'm.facebook.com'),
      WebShareResolver.mobileUa);
  add(target, WebShareResolver.desktopUa);
  return out.take(3).toList();
}

/// 从重定向 Location 提取 canonical 视频地址（纯函数）：
/// 只认 watch/reel/videos 形态，其余返回 null。
String? facebookCanonicalFromLocation(String? location) {
  if (location == null || location.isEmpty) return null;
  final uri = Uri.tryParse(location);
  if (uri == null || !uri.host.contains('facebook.com')) return null;
  final path = uri.path;
  if (path.contains('/watch') ||
      path.contains('/reel/') ||
      path.contains('/videos/')) {
    final v = uri.queryParameters['v'];
    return v == null
        ? uri.replace(query: '').toString().replaceAll(RegExp(r'\?$'), '')
        : uri.replace(queryParameters: {'v': v}).toString();
  }
  return null;
}

/// 解 Facebook 分享链重定向（不跟随，只读 Location）。
/// 失败返回 null，调用方按原链继续，不拖垮解析。
Future<String?> resolveFacebookShareUrl(String url) async {
  if (!url.contains('/share/') && !url.contains('fb.watch')) return null;
  final client = HttpClient();
  try {
    final req =
        await client.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 8));
    req.followRedirects = false;
    req.headers.set('User-Agent', WebShareResolver.desktopUa);
    final res = await req.close().timeout(const Duration(seconds: 8));
    await res.drain<void>().catchError((_) {});
    return facebookCanonicalFromLocation(res.headers.value('location'));
  } catch (_) {
    return null;
  } finally {
    client.close(force: true);
  }
}

/// 页面失败分类（纯函数）：强信号才认全页子串，弱信号
/// （页眉常驻 Sign in、页脚地区文案、推荐位 unavailable、
/// 脚本里的 captcha/widevine）只认标题/最终 URL，避免
/// 普通失败被误判登录墙/地区限制（审核 2026-12-22）。
WebSharePageKind classifyWebSharePage(WebPageData page) {
  final html = page.html;
  final lower = html.toLowerCase();
  final title = page.title.toLowerCase();
  final finalUrl = page.finalUrl.toLowerCase();
  bool inTitleOrUrl(String phrase) =>
      title.contains(phrase) || finalUrl.contains(phrase);
  if (html.contains('内容不存在') ||
      html.contains('视频不存在') ||
      html.contains('已被删除') ||
      lower.contains('page not found') ||
      lower.contains('this post is unavailable') ||
      inTitleOrUrl('content unavailable') ||
      inTitleOrUrl('video unavailable')) {
    return WebSharePageKind.unavailable;
  }
  if (html.contains('验证码') ||
      html.contains('滑块验证') ||
      finalUrl.contains('/checkpoint') ||
      finalUrl.contains('captcha') ||
      title.contains('captcha')) {
    return WebSharePageKind.captcha;
  }
  if (lower.contains('not available in your country') ||
      lower.contains('not available in your region') ||
      lower.contains('geo-restricted') ||
      lower.contains('geo restricted') ||
      html.contains('お住まいの地域') ||
      html.contains('海外からは') ||
      html.contains('국내에서만') ||
      html.contains('지역 제한') ||
      html.contains('地区限制')) {
    return WebSharePageKind.geoRestricted;
  }
  if (lower.contains('drm protected') ||
      lower.contains('protected content') ||
      (lower.contains('widevine') &&
          (lower.contains('drm') || lower.contains('license')))) {
    return WebSharePageKind.drm;
  }
  if (finalUrl.contains('/login') ||
      finalUrl.contains('accounts/login') ||
      html.contains('登录后观看') ||
      html.contains('请先登录') ||
      lower.contains('you must log in') ||
      lower.contains('login_form') ||
      title.contains('log in to') ||
      title.contains('sign in to')) {
    return WebSharePageKind.loginWall;
  }
  return WebSharePageKind.unknown;
}

/// 平台 JSON 里常见的播放地址键（高清在前）。只认页面自己暴露的
/// 键值，不构造、不猜测地址（Reddit HLS 派生是唯一例外且需验证）。
const webShareVideoKeys = <String>[
  // 平台明示无水印档最优先（TikTok/抖音系 download_no_
  // watermark_addr、网关 nwm_*、快手 srcNoMark/mainMvUrl）
  'download_no_watermark_addr',
  'downloadNoWatermarkAddr',
  'nwm_video_url_HQ',
  'nwm_video_url',
  'no_watermark_url',
  'srcNoMark',
  'srcNoWark',
  'mainMvUrl',
  'playable_url_quality_hd',
  'hd_src_no_ratelimit',
  'hd_src',
  'browser_native_hd_url',
  'playable_url',
  'browser_native_sd_url',
  'sd_src_no_ratelimit',
  'sd_src',
  'playAddr',
  'video_url',
  'masterUrl',
  'mp4Url',
  'mp4_hd_url',
  'stream_url_hd',
  'stream_url',
  'play_url',
  'video_play_url',
  'playback_url',
  'streamUrl',
  'hls_url',
  'm3u8_url',
  'mp4_sd_url',
  'downloadAddr',
  'dash_manifest_url',
  'dashManifestUrl',
];

/// 候选来源档位（越大越可信）：平台 JSON 高清键最高，
/// 文本扫描最低。档位只作 webShareCandidateScore 的
/// 输入，不再有第二套排序规则。
abstract final class WebShareSourceRank {
  /// 平台 JSON 键：键序越靠前（越高清）档位越高。
  static int jsonKey(int keyIndex) => 100 - keyIndex;
  static const int meta = 70;
  static const int jsonLd = 60;
  static const int videoTag = 50;
  static const int resource = 40;
  static const int scanned = 30;
}

/// 从分享页数据提取播放地址（纯函数，可单测）：
/// 平台 JSON 键 → og:video/twitter meta → JSON-LD contentUrl →
/// <video> src → 页面已加载媒体资源 → 文本媒体地址扫描。
/// 全部来源的候选只用一个评分函数 webShareCandidateScore
/// 排序（来源档位 + 单文件优先 + 画质），返回的
/// candidates 即最终播放顺序，调用方不再二次重排。
WebShareVideo? extractWebShareVideo(
    WebPageData page, WebSharePlatform platform) {
  final texts = [
    page.html,
    ...page.globals.values,
    // 快手移动分享页把 JSON 塞在转义字符串里
    // (\"mainMvUrls\":[{\"url\":...}])，不解转义
    // 键正则全部落空；补一份解转义副本参与提取。
    for (final t in [page.html, ...page.globals.values])
      if (t.contains(r'\"')) t.replaceAll(r'\"', '"').replaceAll(r'\/', '/'),
  ];
  // url -> 候选元数据（最高来源档位、首次出现序号、清晰度标签）
  final found = <String, _WebShareCandidate>{};
  var sequence = 0;
  void add(String? raw, int rank,
      {String labelHint = '',
      bool explicitQuality = false,
      int watermarkClass = 1}) {
    if (raw == null) return;
    final url = unescapeWebUrl(raw);
    if (!isPlayableMediaUrl(url)) return;
    if (watermarkClass == 1 && isWatermarkedMediaUrl(url)) {
      watermarkClass = 0;
    }
    final tier = qualityTierForCandidate(url, labelHint: labelHint);
    final existing = found[url];
    if (existing == null) {
      found[url] = _WebShareCandidate(
        url: url,
        rank: rank,
        index: sequence++,
        label: tier?.label ?? '',
        qualityScore: tier?.score ?? 0,
        explicitQuality: explicitQuality,
        watermarkClass: watermarkClass,
      );
    } else {
      if (rank > existing.rank) existing.rank = rank;
      if (existing.label.isEmpty && tier != null) {
        existing.label = tier.label;
        existing.qualityScore = tier.score;
      }
      if (explicitQuality) existing.explicitQuality = true;
      // 同地址多来源：明示无水印(2)最强；带水印证明(0)
      // 压过未知(1)；未知来源（文本扫描等）永不覆盖
      // 已知档位——否则 downloadAddr 先标带水印、扫描
      // 再以未知身份把同一地址洗白。
      if (watermarkClass == 2) {
        existing.watermarkClass = 2;
      } else if (watermarkClass == 0 && existing.watermarkClass == 1) {
        existing.watermarkClass = 0;
      }
    }
  }

  // 1) 平台 JSON 键（键序即高清优先，档位随键序递减）。
  // 键名本身带档位语义（hd/sd/stream_url_hd 等）时作为
  // 明确档位收录；同一档位只取首次出现（目标内容通常在
  // 页面数据靠前，推荐位同档不覆盖，防冒充）。
  for (var i = 0; i < webShareVideoKeys.length; i++) {
    final key = webShareVideoKeys[i];
    final re = RegExp('"$key"\\s*:\\s*"([^"]+)"');
    final explicit = isExplicitQualityKey(key);
    for (final text in texts) {
      for (final m in re.allMatches(text)) {
        add(m.group(1), WebShareSourceRank.jsonKey(i),
            labelHint: key,
            explicitQuality: explicit,
            watermarkClass: watermarkClassFor(key, m.group(1) ?? ''));
      }
    }
  }
  // 1b) 带高度的档位键（微博 mp4_720p_mp4 / mp4_1080p_mp4
  // 等形态）：键名即档位，明确收录。
  final heightKeyRe = RegExp(
      r'"(mp4_(\d{3,4})p_mp4|(\d{3,4})p_url|url_(\d{3,4})p)"\s*:\s*"([^"]+)"');
  for (final text in texts) {
    for (final m in heightKeyRe.allMatches(text)) {
      add(m.group(5), WebShareSourceRank.jsonKey(2),
          labelHint: m.group(1) ?? '', explicitQuality: true);
    }
  }
  // 1b2) 快手 mainMvUrls 数组（移动分享页无水印直链）
  // 与小红书 originVideoKey（页面暴露的原片 key，拼
  // 公开 CDN 域名；masterUrl 仍作备选保留在候选里）。
  for (final text in texts) {
    for (final m
        in RegExp(r'"mainMvUrls"\s*:\s*\[([^\]]*)\]').allMatches(text)) {
      for (final u
          in RegExp(r'"url"\s*:\s*"([^"]+)"').allMatches(m.group(1)!)) {
        add(u.group(1), WebShareSourceRank.jsonKey(1),
            labelHint: 'mainMvUrls', watermarkClass: 2);
      }
    }
    if (platform.id == 'xiaohongshu') {
      for (final m
          in RegExp(r'"(?:originVideoKey|origin_video_key)"\s*:\s*"([^"]+)"')
              .allMatches(text)) {
        final key = m.group(1)!.trim();
        if (key.isNotEmpty && !key.contains(' ')) {
          add('https://sns-video-bd.xhscdn.com/$key',
              WebShareSourceRank.jsonKey(1),
              labelHint: 'originVideoKey', watermarkClass: 2);
        }
      }
    }
  }
  // 1c) rendition 对象：label/quality/height 与 url 同对象
  // （西瓜/头条/小红书等档位数组形态）。只在同一 JSON
  // 对象窗口内配对，不跨对象乱配。
  final renditionRe = RegExp(
      r'"(?:label|quality|quality_label|definition|gear_name)"\s*:\s*"?([^",}]{1,12})"?[^{}]{0,240}?"url"\s*:\s*"([^"]+)"');
  final heightObjRe =
      RegExp(r'"height"\s*:\s*(\d{3,4})[^{}]{0,240}?"url"\s*:\s*"([^"]+)"');
  for (final text in texts) {
    for (final m in renditionRe.allMatches(text)) {
      add(m.group(2), WebShareSourceRank.jsonKey(4),
          labelHint: m.group(1) ?? '', explicitQuality: true);
    }
    for (final m in heightObjRe.allMatches(text)) {
      add(m.group(2), WebShareSourceRank.jsonKey(4),
          labelHint: '${m.group(1)}p', explicitQuality: true);
    }
  }
  // 2) og:video / twitter:player:stream meta
  const metaKeys = [
    'og:video:secure_url',
    'og:video:url',
    'og:video',
    'twitter:player:stream',
  ];
  for (var i = 0; i < metaKeys.length; i++) {
    for (final text in texts) {
      add(_metaContent(text, metaKeys[i]), WebShareSourceRank.meta - i);
    }
  }
  // 3) JSON-LD VideoObject contentUrl
  for (final text in texts) {
    for (final m in RegExp(r'"contentUrl"\s*:\s*"([^"]+)"').allMatches(text)) {
      add(m.group(1), WebShareSourceRank.jsonLd);
    }
  }
  // 4) <video> 元素
  add(page.videoSrc, WebShareSourceRank.videoTag);
  for (final text in texts) {
    final m = RegExp(r'<video[^>]+src="([^"]+)"').firstMatch(text);
    add(m?.group(1), WebShareSourceRank.videoTag);
  }
  // 5) 页面已加载的媒体资源
  for (final r in page.resources) {
    add(r, WebShareSourceRank.resource);
  }
  // 6) 文本扫描媒体地址（X 的 video.twimg.com 变体等）
  for (final text in texts) {
    for (final m in RegExp(r'https?:\\?/\\?/[^"\\\s<>]+').allMatches(text)) {
      add(m.group(0), WebShareSourceRank.scanned);
    }
  }

  if (found.isEmpty) return null;
  final entries = found.values.toList()
    ..sort((a, b) {
      // 无水印 > 单文件 > 来源档位 > 明确清晰度 > 画质。
      if (a.watermarkClass != b.watermarkClass) {
        return b.watermarkClass.compareTo(a.watermarkClass);
      }
      // 单文件 > 来源档位 > 明确清晰度 > URL 画质猜测 > 先出现。
      // 清晰度必须参与排序：微博 mp4_1080p_mp4 的地址本身
      // 不带高度数字，只靠 URL 分会排在 720p 后面（实测低清）。
      final fileA = isHlsUrl(a.url) ? 0 : 1;
      final fileB = isHlsUrl(b.url) ? 0 : 1;
      if (fileA != fileB) return fileB.compareTo(fileA);
      if (a.rank != b.rank) return b.rank.compareTo(a.rank);
      if (a.qualityScore != b.qualityScore) {
        return b.qualityScore.compareTo(a.qualityScore);
      }
      final byMedia = mediaUrlScore(b.url).compareTo(mediaUrlScore(a.url));
      return byMedia != 0 ? byMedia : a.index.compareTo(b.index);
    });
  return WebShareVideo(
    candidates: [for (final e in entries) e.url],
    title: extractWebShareTitle(page),
    durationSec: extractWebShareDurationSec(page),
    tiers: _webShareQualityTiers(entries),
    watermarkedUrls: {
      for (final e in entries)
        if (e.watermarkClass == 0) e.url,
    },
  );
}

class _WebShareCandidate {
  _WebShareCandidate({
    required this.url,
    required this.rank,
    required this.index,
    this.label = '',
    this.qualityScore = 0,
    this.explicitQuality = false,
    this.watermarkClass = 1,
  });
  final String url;
  int rank;
  final int index;
  String label;
  int qualityScore;

  /// 来源键/对象明确声明了档位（hd 键、mp4_720p_mp4、
  /// rendition label 等），可信度高于从 URL 猜高度。
  bool explicitQuality;

  /// 2=明示无水印字段，1=未知，0=已知带水印。
  int watermarkClass;
}

/// 地址本身的水印标记（纯函数）：playwm/logo_name/
/// wm_video 等。downloadAddr 的地址本身常无标记，
/// 靠来源键判定（watermarkClassFor）。
bool isWatermarkedMediaUrl(String url) {
  final u = url.toLowerCase();
  return u.contains('/playwm/') ||
      u.contains('playwm?') ||
      u.contains('logo_name=') ||
      u.contains('wm_video') ||
      u.contains('/watermark/');
}

/// 来源键+地址的水印档位（纯函数）：明示无水印键=2，
/// 带水印键/标记=0，其余=1。
int watermarkClassFor(String key, String url) {
  final k = key.toLowerCase();
  if (k.contains('no_watermark') ||
      k.contains('nowatermark') ||
      k.startsWith('nwm_') ||
      k.contains('srcnomark') ||
      k.contains('srcnowark') ||
      k == 'playaddr' ||
      k == 'mainmvurl' ||
      k == 'mainmvurls' ||
      k.contains('originvideokey') ||
      k.contains('origin_video_key')) {
    return 2;
  }
  if (k == 'downloadaddr' ||
      k == 'download_addr' ||
      k.startsWith('wm_') ||
      (k.contains('watermark') && !k.contains('no')) ||
      isWatermarkedMediaUrl(url)) {
    return 0;
  }
  return 1;
}

/// 键名是否明确声明档位（纯函数）。
bool isExplicitQualityKey(String key) {
  final k = key.toLowerCase();
  return k.contains('_hd') ||
      k.contains('hd_') ||
      k.contains('_sd') ||
      k.contains('sd_') ||
      k.contains('quality_hd') ||
      RegExp(r'\d{3,4}p').hasMatch(k);
}

/// 从候选地址/来源键推断清晰度档位（纯函数）：高度数字
/// 优先（720p 等），其次超清/高清/标清/流畅与 HD/SD。
/// 推不出返回 null——只有一档或未知时如实不假装。
WebShareQualityTier? qualityTierForCandidate(String url,
    {String labelHint = ''}) {
  final hint = labelHint.trim();
  final heightRe = RegExp(r'(2160|1440|1080|720|540|480|360|270|240)');
  // 键名/标签里的高度最可信；URL 里只认带边界的高度
  // （/720/、_720p、DASH_720、-720. 等），防随机数字误判。
  final hintHeight = heightRe.firstMatch(hint)?.group(1);
  if (hintHeight != null) {
    final h = int.parse(hintHeight);
    return WebShareQualityTier(url: url, label: '${h}p', score: h);
  }
  const named = <String, (String, int)>{
    '超清': ('超清', 1080),
    '高清': ('高清', 720),
    '标清': ('标清', 480),
    '流畅': ('流畅', 360),
    '1080': ('1080p', 1080),
  };
  for (final e in named.entries) {
    if (hint.contains(e.key)) {
      return WebShareQualityTier(
          url: url, label: e.value.$1, score: e.value.$2);
    }
  }
  final hintLower = hint.toLowerCase();
  if (hintLower.contains('hd')) {
    return WebShareQualityTier(url: url, label: 'HD', score: 1080);
  }
  if (hintLower.contains('sd')) {
    return WebShareQualityTier(url: url, label: 'SD', score: 480);
  }
  final path = Uri.tryParse(url)?.path ?? url;
  final urlHeight = RegExp(
          r'(?:^|[/_\-.])(2160|1440|1080|720|540|480|360|270|240)(?:p)?(?:[/_\-.]|$)')
      .firstMatch(path)
      ?.group(1);
  if (urlHeight != null) {
    final h = int.parse(urlHeight);
    return WebShareQualityTier(url: url, label: '${h}p', score: h);
  }
  return null;
}

/// 内容身份归一（纯函数）：抹掉路径里的高度/码率/hd/sd
/// 档位标记，同一视频的不同档位应归一到同一身份；
/// 不同视频（推荐位）身份不同，不会互相冒充档位。
String webShareContentIdentity(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return url;
  var path = uri.path.toLowerCase();
  path = path
      .replaceAll(RegExp(r'/(?:avc1|h264)/\d+/'), '/vid/')
      .replaceAll(RegExp(r'(2160|1440|1080|720|540|480|360|270|240)p?'), '#')
      .replaceAll(RegExp(r'(?<![a-z])(hd|sd)(?![a-z])'), '#');
  return '${uri.host.toLowerCase()}$path';
}

/// 清晰度档位收录（纯函数）：只收绑定同一内容的档位——
/// 明确声明档位的候选（hd 键/rendition，同一档位只取
/// 首次出现，推荐位同档不覆盖）或与首选候选内容身份
/// 相同、仅档位标记不同的候选（X 变体等）。无声分离
/// 画面流（DASH_720 等）不收，免得档位播出无声文件。
/// 结果高→低排序，封顶 6 档。
List<WebShareQualityTier> _webShareQualityTiers(
    List<_WebShareCandidate> entries) {
  if (entries.isEmpty) return const [];
  // 锚点身份：最高来源档位中最早出现的候选（目标内容通常
  // 在页面数据靠前）。不能用排序后的首选作锚——推荐位
  // 高清候选会靠画质分抢到首选，再把自己认成目标档位。
  final anchor = entries.reduce((a, b) =>
      b.rank > a.rank || (b.rank == a.rank && b.index < a.index) ? b : a);
  final topIdentity = webShareContentIdentity(anchor.url);
  final byLabel = <String, _WebShareCandidate>{};
  for (final e in entries) {
    if (e.label.isEmpty || e.qualityScore <= 0) continue;
    if (e.watermarkClass == 0) continue; // 带水印不作清晰度档
    if (isHlsUrl(e.url)) continue; // 清单自带自适应，不作固定档
    final lower = e.url.toLowerCase();
    if (lower.contains('dash_') || lower.contains('/dash/')) continue;
    final bound =
        e.explicitQuality || webShareContentIdentity(e.url) == topIdentity;
    if (!bound) continue;
    final existing = byLabel[e.label];
    // 同档只取首次出现：目标内容在页面数据里靠前，
    // 后面的同档多半是推荐位，不覆盖。
    if (existing == null || e.index < existing.index) {
      byLabel[e.label] = e;
    }
  }
  final tiers = byLabel.values
      .map((e) => WebShareQualityTier(
          url: e.url, label: e.label, score: e.qualityScore))
      .toList()
    ..sort((a, b) => b.score.compareTo(a.score));
  return tiers.take(6).toList();
}

String? _metaContent(String html, String key) {
  final m1 = RegExp(
    '<meta[^>]+(?:property|name)="$key"[^>]+content="([^"]+)"',
  ).firstMatch(html);
  if (m1 != null) return m1.group(1);
  final m2 = RegExp(
    '<meta[^>]+content="([^"]+)"[^>]+(?:property|name)="$key"',
  ).firstMatch(html);
  return m2?.group(1);
}

/// 标题：og:title 优先，其次页面 title；截断防超长。
String extractWebShareTitle(WebPageData page) {
  var title = _metaContent(page.html, 'og:title')?.trim() ?? '';
  if (title.isEmpty) title = page.title.trim();
  title = title.replaceAll('&amp;', '&').replaceAll('&quot;', '"');
  if (title.length > 80) title = '${title.substring(0, 80)}…';
  return title;
}

/// 是否可直接播放的媒体地址（纯函数）：mp4/m3u8 或已知媒体 CDN
/// 路径；排除图片/预览图/精灵图。
bool isPlayableMediaUrl(String url) {
  final u = url.toLowerCase();
  if (!u.startsWith('http')) return false;
  if (u.contains('.jpg') ||
      u.contains('.jpeg') ||
      u.contains('.png') ||
      u.contains('.webp') ||
      u.contains('.gif') ||
      u.contains('.mp3') ||
      u.contains('preview') ||
      u.contains('thumbnail') ||
      u.contains('/sprite')) {
    return false;
  }
  final path = u.split('?').first;
  if (path.endsWith('.mp4') ||
      path.endsWith('.m3u8') ||
      path.endsWith('.mpd')) {
    return true;
  }
  if (u.contains('.mp4?') || u.contains('.m3u8?') || u.contains('.mpd?')) {
    return true;
  }
  // 无扩展名的已知媒体地址形态
  return u.contains('video.twimg.com/') ||
      u.contains('sns-video') && u.contains('xhscdn.com/') ||
      u.contains('v.redd.it/') ||
      u.contains('/aweme/v1/play') ||
      (u.contains('fbcdn.net') && u.contains('/v/'));
}

/// 媒体地址画质分（纯函数）：URL 里带的码率/高度数字
/// 越大越优先（X 变体路径含码率，Reddit 含 DASH_720
/// 等）。只是统一评分 webShareCandidateScore 的画质
/// 分量，不再单独决定顺序；封顶保证它压不过来源档位。
int mediaUrlScore(String url) {
  var score = 0;
  final bitrate =
      RegExp(r'/vid/(?:avc1|h264)/(\d+)/').firstMatch(url)?.group(1);
  if (bitrate != null) {
    final kbps = int.parse(bitrate) ~/ 1000;
    score += kbps > 20000 ? 20000 : kbps;
  }
  for (final h in [2160, 1440, 1080, 720, 540, 480, 360, 270, 240]) {
    if (url.contains('$h')) {
      score += h;
      break;
    }
  }
  return score;
}

/// WebShare 候选的唯一评分函数（纯函数，可单测）：
/// 提取、排序、播放选择全部只用这一把尺子。
///
/// 权重从高到低：
/// 1. 单文件（MP4 等）优先于 HLS 清单——MP4 音画合一
///    且可整文件下载，HLS 只能走录像管线（X 的 HLS
///    声音还是独立轨道，选它会下载无声）；
/// 2. 来源档位 [sourceRank]（见 WebShareSourceRank：
///    平台高清键 > 普通键 > meta > … > 文本扫描），
///    保证 playable_url_quality_hd 不被带高度数字的
///    低清地址挤掉、playAddr 不被 downloadAddr 挤掉；
/// 3. 画质分 mediaUrlScore（码率/高度）。
int webShareCandidateScore(String url, {int sourceRank = 0}) {
  final fileBonus = isHlsUrl(url) ? 0 : 1 << 24;
  return fileBonus + sourceRank * 100000 + mediaUrlScore(url);
}

/// Reddit 无声 DASH 画面流 → 音画合一 HLS 清单（纯函数）。
/// 派生地址必须经可达性验证才用，失败回退原地址。
String? deriveRedditHlsUrl(String url) {
  final m = RegExp(r'^(https://v\.redd\.it/[A-Za-z0-9]+)/').firstMatch(url);
  if (m == null) return null;
  if (url.contains('HLSPlaylist')) return null;
  return '${m.group(1)}/HLSPlaylist.m3u8';
}

/// 还原 JSON/HTML 转义（只还原编码，不改写地址本身）。
String unescapeWebUrl(String u) => u
    .replaceAll(r'\u002F', '/')
    .replaceAll(r'\u002f', '/')
    .replaceAll(r'\u0026', '&')
    .replaceAll(r'\/', '/')
    .replaceAll('&amp;', '&')
    .trim();

/// 是否 HLS 清单地址（纯函数）。
bool isHlsUrl(String url) =>
    Uri.tryParse(url)?.path.toLowerCase().endsWith('.m3u8') ?? false;

/// 候选地址排序（纯函数）：与提取共用同一评分函数
/// webShareCandidateScore（无来源信息时档位为 0，
/// 按单文件优先 + 画质排），同分保持原序。
/// extractWebShareVideo 的结果已按此排好，调用方
/// 不要对它再排一遍丢掉来源档位。
List<String> orderWebShareCandidates(List<String> candidates) {
  final indexed = [
    for (var i = 0; i < candidates.length; i++) (i, candidates[i])
  ]..sort((a, b) {
      final byScore =
          webShareCandidateScore(b.$2).compareTo(webShareCandidateScore(a.$2));
      return byScore != 0 ? byScore : a.$1.compareTo(b.$1);
    });
  return [for (final e in indexed) e.$2];
}
