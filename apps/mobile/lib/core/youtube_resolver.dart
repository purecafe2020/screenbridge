import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'hls_recorder.dart';
import 'l10n.dart';
import 'parse_backend.dart';
import 'playback_probe.dart';
import 'stream_resolver.dart';
import 'web_login_ua.dart';
import 'web_page.dart';
import 'youtube_login_state.dart';

/// YouTube 解析器：把用户贴的 YouTube 视频链接解析成可播放的合成流。
///
/// 实现路线与开源生态一致（yt-dlp 同路线）：
/// 公开的 Innertube player 接口，依次尝试多个游客客户端
/// （VISIONOS → ANDROID → IOS → WEB_EMBEDDED_PLAYER →
/// ANDROID_VR）。客户端选择不只是格式集差异：googlevideo 对
/// 不同签发客户端的地址执行不同请求规则——ANDROID_VR 的地址
/// 拒绝 open-ended 请求、只认有界 Range（播放器 open-ended
/// 拉流会一直缓冲黑屏，2026-12-12 真机实测），VISIONOS 的
/// 地址无 n 限速参数、无 cipher、各种请求形状都认，yt-dlp
/// 已把它列为默认首选。游客优先、不用 API key。
/// 游客全部失败且失败原因是机器人检查/要求登录、并且用户
/// 已在设置里用自己的账号登录过 YouTube（本机开关开启）时，
/// 再借 WebView 里的登录会话在 youtube.com 页面上下文里
/// 重试一次 Innertube player（TVHTML5 → MWEB → VISIONOS）：
/// 会话只留在 WebView 里，App 不读取、不导出、不落盘、
/// 不记录任何 Cookie，SAPISIDHASH 也只在页面内计算并
/// 只发往 YouTube 自己。仍失败时，若用户配置了自己的
/// 解析服务，自动转交解析服务（yt-dlp 在用户自己的服务器
/// 上处理），再失败才如实报错。
///
/// 合规底线（与 docs/parsing-compliance.md 对应，代码层面强制）：
/// - 只解析用户主动粘贴的单条视频链接，不批量抓取、不爬频道/搜索；
/// - playabilityStatus 非 OK（会员、年龄验证、私密/已删除等
///   真权限问题）时如实报错，不尝试任何绕过（不伪造身份、
///   不借用他人 Cookie）；登录解析只用用户自己的账号、只在
///   游客被机器人检查/要求登录时重试，付费/私密/年龄内容
///   借登录态也拿不到就如实报错，绝不绕过；
/// - 优先取带声音的合成流（formats 里带直接 url 的 muxed 流）或
///   直播的 hlsManifestUrl；各客户端都只有分离音视频流时，取
///   adaptiveFormats 里带直接 url 的画面流+声音流做真合流播放
///   （播放器外挂音轨同播）；带 signatureCipher 的格式不解密、
///   不取，连合流配对都凑不齐时才转交用户自己的解析服务；
/// - 解析全程在本机直连 YouTube 公开接口，不经任何第三方服务器。
class YoutubeResolver implements StreamResolver {
  const YoutubeResolver();

  @override
  String get label => 'YouTube';

  @override
  String get inputHint => S.tr('贴 YouTube 视频链接');

  @override
  bool canHandle(String url) {
    final u = url.toLowerCase();
    return u.contains('youtube.com') ||
        u.contains('youtu.be') ||
        extractYoutubeVideoId(url) != null;
  }

  @override
  Future<ResolvedStream> resolve(String url) => _resolve(url);

  /// 限高重解析（播放看门狗回退用）：高清合流一直缓冲不出画时，
  /// 以更低清晰度上限重新取流（优先合成流/HLS 以外的低码率
  /// 配对）。不转交解析服务——那是看门狗的下一级回退。
  Future<ResolvedStream> resolveCapped(String url, int maxHeight) =>
      _resolve(url, maxHeight: maxHeight, backendFallback: false);

  /// 换客户端重解析（声音备选链用）：跳过已失败的客户端，
  /// 按既有顺序用其余客户端重新取流，拿到与新客户端 UA
  /// 绑定的地址。不转交解析服务——那是备选链的下一级，
  /// 由播放层决定。
  ///
  /// 上一轮收集时跨客户端备选已连同各自的请求头缓存在本机
  /// 内存（见 YoutubeAlternateCache）：命中就直接用那条备选
  /// 及其自己的 UA，不必再发一轮 Innertube 请求；缓存未命中
  /// （过期/没收集过）才走原来的重新解析。
  Future<ResolvedStream> resolveAlternateClient(
      String url, String excludeClientName) async {
    final id = extractYoutubeVideoId(url);
    if (id != null) {
      final cached = _youtubeAlternateCache.pick(id, excludeClientName);
      if (cached != null) {
        return ResolvedStream(
          channels: [_channelForStream(cached.stream)],
          sourceUrl: url,
        );
      }
    }
    return _resolve(url,
        backendFallback: false, excludeClients: {excludeClientName});
  }

  Future<ResolvedStream> _resolve(String url,
      {int? maxHeight,
      bool backendFallback = true,
      Set<String> excludeClients = const {}}) async {
    var id = extractYoutubeVideoId(url);
    final api = _YoutubeApi();
    // 解析前刷新出口检测（TTL 内秒回）：用户刚开代理不必重启
    await installEgressProxyOverride();
    if (id == null && isYoutubeChannelLiveUrl(url)) {
      // @频道/live 没有视频 ID：先确认频道正在直播再解析。
      // 事件直播频道（如 RTHK/TVB）无直播时 /live 指向
      // 预告（upcoming），拿预告 ID 刷全部客户端只会得到
      // 「live event will begin」逐客户端失败（2026-12-22
      // 东培实测）；未直播就如实提示并给直播列表入口，
      // 不刷客户端、不转交解析服务。
      final check = await fetchYoutubeChannelLiveCheck(url);
      // 只有明确预告才拦（主视频 isUpcoming 且未在播）：
      // 取不到 ID/标记缺失不等于未直播——24h 新闻频道直播页
      // canonical 常为 undefined、页内只有 videoId+isLive，
      // 旧逻辑一律报未直播误拦（2026-12-22 東森实测）。
      // 有 ID 就放行走 player，未开播由 player 的
      // LIVE_STREAM_OFFLINE 分类熔断兜底（见下方 notLive）。
      if (check != null && check.definitelyUpcoming) {
        throw StreamSourceException(
            youtubeNotLiveMessage(url, upcomingTitle: check.title));
      }
      // canonical/重定向 ID 是直播页自己的主视频，可信直用；
      // 页内标记 ID 与 browse 候选可能是推荐位串扰（TVBS
      // 预设取到東森直播、点 TVBS 播東森，2026-12-22 VM
      // 多轮实测），必须逐个用 player 返回的 channelId 与
      // 本频道校验归属+直播状态，全不过如实提示、绝不播错。
      id = await _resolveChannelLiveId(url, check, api);
    }
    if (id == null) {
      throw StreamSourceException(
          S.tr('没有在这条链接里找到 YouTube 视频 ID，请贴完整的 YouTube 视频链接。'));
    }
    // 全部客户端的候选都留着：首选声音轨下载/挂载失败时，
    // 备选链要能换另一客户端的配对、另一声音格式或带声音
    // 的合成流，而不是只剩一条死路静默无声（2026-12-13）。
    final candidates = <YoutubeStream>[];
    final clientFailures =
        <({String client, String message, YoutubeFailureKind? kind})>[];
    var visitorRefreshed = false;
    final clientNotes = <String>[];
    // 总时限：7 客户端串行各 15s 最坏 >100s，用户等到放弃。
    // 30s 封顶，已有候选时超时就用已有候选收工；一个都
    // 没有时至少把失败原因如实报出。单客户端超时随剩余
    // 时间收窄（下限 4s，免得最后一家一发就超时）。
    final startedAt = DateTime.now();
    const totalBudget = Duration(seconds: 30);
    for (var clientIndex = 0;
        clientIndex < youtubeClientProfiles.length;
        clientIndex++) {
      final client = youtubeClientProfiles[clientIndex];
      if (excludeClients.contains(client.clientName)) continue;
      final elapsed = DateTime.now().difference(startedAt);
      if (elapsed > totalBudget) {
        clientNotes.add('${client.clientName}: skipped (deadline)');
        continue;
      }
      final remaining = totalBudget - elapsed;
      final perClient = remaining < const Duration(seconds: 12)
          ? (remaining < const Duration(seconds: 4)
              ? const Duration(seconds: 4)
              : remaining)
          : const Duration(seconds: 12);
      final Map<String, dynamic> json;
      try {
        json = await api.player(id, client, timeout: perClient);
      } on StreamSourceException catch (e) {
        clientFailures.add(
            (client: client.clientName, message: e.message, kind: null));
        clientNotes.add('${client.clientName}: error ${e.message}');
        continue;
      } catch (e) {
        // 单客户端畸形响应不拖垮整轮收集（P1）
        clientFailures.add(
            (client: client.clientName, message: 'malformed: $e', kind: null));
        clientNotes.add('${client.clientName}: malformed $e');
        continue;
      }
      final YoutubeParseOutcome outcome;
      try {
        outcome = tryParseYoutubePlayerResponse(json,
            userAgent: client.userAgent,
            clientName: client.clientName,
            maxHeight: maxHeight);
      } catch (e) {
        // 字段类型畸形（cast 失败）：记为该客户端失败，
        // 继续下一家，不整轮崩掉。
        clientFailures.add(
            (client: client.clientName, message: 'malformed: $e', kind: null));
        clientNotes.add('${client.clientName}: malformed $e');
        continue;
      }
      final stream = outcome.stream;
      if (stream != null) {
        candidates.add(stream);
        clientNotes.add('${client.clientName}: '
            '${stream.isPair ? 'pair' : stream.isHlsManifest ? 'hls' : 'muxed'} '
            '${stream.height}p');
        // 收集完整性（纯函数 youtubeCollectionComplete）：
        // 合成流与合流配对互为备选，缺任何一类都不停——
        // 旧逻辑拿到 ≥720p 合成流就停、或拿到可下载客户端
        // ≥720p 配对就停，另一类根本没机会收集，首选失败时
        // 只剩同类死路。两类齐备（同响应内嵌备选也算）且
        // 质量门槛满足才停，否则继续下一个客户端，直到
        // 客户端耗尽为止。
        if (youtubeCollectionComplete(candidates, maxHeight: maxHeight)) {
          break;
        }
        continue;
      }
      // 机器人检查先怀疑 visitorData 已被标记/过期：清缓存
      // 换一份新的游客 visitorData、同客户端只重试一次。
      // 这是游客身份刷新，不带任何登录态、不绕检查；新
      // visitorData 仍被拦就如实走熔断与转交出路。
      if (outcome.failureKind == YoutubeFailureKind.botCheck &&
          !visitorRefreshed &&
          candidates.isEmpty) {
        visitorRefreshed = true;
        clientNotes.add('${client.clientName}: bot-check, '
            'refreshing visitorData and retrying once');
        await api.refreshVisitorData(client.userAgent);
        clientIndex--; // 同客户端重试一次（visitorRefreshed 限一次）
        continue;
      }
      clientFailures.add((
        client: client.clientName,
        message: outcome.failureMessage,
        kind: outcome.failureKind
      ));
      // 未直播熔断：预告/已结束各客户端结论一致，
      // 继续刷只是浪费并把预告报成解析失败。
      if (outcome.failureKind == YoutubeFailureKind.notLive) {
        clientNotes.add('not-live, stop');
        break;
      }
      clientNotes
          .add('${client.clientName}: ${outcome.failureMessage}');
      // 机器人检查熔断：同一出口连续 3 家被 bot-check，
      // 再试其余客户端只是同 IP 连发 player 请求，
      // 只会加重标记。停收集，如实报错。
      // 按分类熔断，不按文案子串：英文界面文案不含中文
      // 「机器人检查」，旧判定在英文下永不熔断、连发加重标记。
      if (clientFailures
              .where((f) => f.kind == YoutubeFailureKind.botCheck)
              .length >=
          3) {
        clientNotes.add('bot-check circuit breaker');
        break;
      }
      // ERROR/unavailable 也继续换客户端：该状态是客户端相关
      // 的（VM 实测 WEB_EMBEDDED 对可播视频报 unavailable，
      // VISIONOS/ANDROID 正常），首个客户端报 ERROR 就停会
      // 把后面能播的客户端全放弃。全部失败才报错。
    }
    final selection = selectYoutubePlaybackCandidates(candidates);
    if (selection != null) {
      // 跨客户端备选连同各自请求头进内存缓存：频道模型没有
      // 备选头字段，跨 UA 地址塞进 fallbackUrl 必被
      // googlevideo 403；备选链走到换客户端一级时由
      // resolveAlternateClient 从缓存取带正确 UA 的备选。
      // 限高/排除客户端的重解析不覆盖缓存（那是降级结果）。
      if (maxHeight == null && excludeClients.isEmpty) {
        _youtubeAlternateCache.put(id, selection.alternates);
      }
      return ResolvedStream(
        channels: [
          _channelForStream(selection.primary, fallback: selection.fallback)
        ],
        sourceUrl: url,
        diagnostics: 'youtube clients: ${clientNotes.join(' | ')}; '
            'primary=${selection.primary.clientName} '
            '${selection.primary.isPair ? 'pair' : 'muxed'} '
            '${selection.primary.height}p; '
            'visitorData=${api.hasVisitorData ? 'yes' : 'no'}; '
            'proxy=${describeEgressFor('https://www.youtube.com/')}; '
            'elapsed=${DateTime.now().difference(startedAt).inMilliseconds}ms',
      );
    }
    // 游客全部失败：若是机器人检查/要求登录且用户已在设置
    // 里登录自己的 YouTube 账号，借 WebView 登录会话重试
    // 一次（见 _tryYoutubeAuthResolve）。游客优先不变，
    // 登录解析只是这一类失败的回退，不改变成功路径。
    final loginEnabled = await YoutubeLoginState.isEnabled();
    var authNote = '';
    if (shouldTryYoutubeAuth(
            clientFailures.map((f) => f.kind), loginEnabled) &&
        webViewResolverSupported(
            isAndroid: Platform.isAndroid, isWindows: Platform.isWindows)) {
      final auth = await _tryYoutubeAuthResolve(id, maxHeight: maxHeight);
      clientNotes.addAll(auth.notes);
      final stream = auth.stream;
      if (stream != null) {
        if (maxHeight == null && excludeClients.isEmpty) {
          _youtubeAlternateCache.put(id, [YoutubeAlternate(stream)]);
        }
        return ResolvedStream(
          channels: [_channelForStream(stream)],
          sourceUrl: url,
          diagnostics: 'youtube auth=webview client=${stream.clientName}; '
              'guest: ${clientNotes.join(' | ')}; '
              'proxy=${describeEgressFor('https://www.youtube.com/')}; '
              'elapsed=${DateTime.now().difference(startedAt).inMilliseconds}ms',
        );
      }
      if (auth.sessionExpired) {
        await YoutubeLoginState.setEnabled(false);
        authNote = S.tr(
            'YouTube 登录态已失效，已清除登录标记；请在设置里重新登录自己的 YouTube 账号后重试。');
      } else {
        authNote = S.tr('登录解析也未成功。');
      }
    }
    // 未直播不是解析失败：不转交解析服务，直接如实提示。
    final notLive = clientFailures
        .where((f) => f.kind == YoutubeFailureKind.notLive)
        .firstOrNull;
    if (notLive != null && candidates.isEmpty) {
      throw StreamSourceException(isYoutubeChannelLiveUrl(url)
          ? youtubeNotLiveMessage(url)
          : notLive.message);
    }
    // App 内全部客户端都拿不到：转交用户自己的解析服务再试，
    // 没有配置或同样失败才如实报错。限高重解析不走这一级，
    // 由播放看门狗决定何时转交解析服务。报错带逐客户端
    // 诊断（哪个客户端、什么原因），不只报最后一个。
    final botChecked =
        clientFailures.any((f) => f.kind == YoutubeFailureKind.botCheck);
    final failure = StreamSourceException(
        '${formatYoutubeClientFailures(clientFailures)}'
        '（proxy=${describeEgressFor('https://www.youtube.com/')}）'
        '$authNote'
        '${botChecked && !loginEnabled ? S.tr('可在设置里登录自己的 YouTube 账号后重试。') : ''}'
        '${botChecked && !ParseBackend.configured ? S.tr('出路：换一个网络/代理出口或稍后重试；或在设置里配置你自己的解析服务并在服务侧登录你自己的 YouTube 账号（Cookie 只留在你的服务器），之后这类链接会自动转交处理。') : ''}');
    if (!backendFallback) throw failure;
    return resolveViaBackendOrThrow(url, failure);
  }
}

/// 跨客户端备选的进程内缓存（只留最近一个视频、只存内存）。
final _youtubeAlternateCache = YoutubeAlternateCache();

/// 把一条 YouTube 流建成播放频道（纯构造）：地址与签发
/// 客户端绑定，请求头必须带该流自己的 UA；[fallback] 只
/// 接受同 UA 的备选（频道模型无备选头字段，跨 UA 备选
/// 走 YoutubeAlternate + 缓存，见 resolveAlternateClient）。
StreamChannel _channelForStream(YoutubeStream stream,
    {YoutubeStream? fallback}) {
  final name = stream.qualityLabel.isEmpty
      ? stream.title
      : '${stream.title} · ${stream.qualityLabel}';
  return StreamChannel(
    name: name,
    url: stream.url,
    // 客户端名进 group：声音失败诊断要能报出是哪家
    // 客户端签发的地址（不同客户端地址规则不同）。
    group: stream.clientName.isEmpty
        ? 'YouTube'
        : 'YouTube · ${stream.clientName}',
    headers: stream.headers,
    audioUrl: stream.audioUrl,
    audioHeaders: stream.audioHeaders,
    // 备选链下一环（同客户端签发、UA 可复用）：HLS 清单
    // 打不开改播同响应配对；配对声音失败改播另一声音
    // 格式/带声音的合成流。
    fallbackUrl: fallback?.url ?? stream.fallbackUrl,
    fallbackAudioUrl: fallback?.audioUrl ?? stream.fallbackAudioUrl,
    qualityLabel: stream.qualityLabel,
    durationSec: stream.durationSec,
    isLive: stream.isLive,
  );
}

/// 从任意粘贴文本中提取 11 位 YouTube 视频 ID（链接、分享文案里都行）。
String? extractYoutubeVideoId(String text) {
  final t = text.trim();
  if (RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(t)) return t;
  Uri? uri;
  try {
    uri = Uri.parse(t);
  } catch (_) {
    uri = null;
  }
  if (uri != null) {
    final v = uri.queryParameters['v'];
    if (v != null && RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(v)) return v;
    final host = uri.host.toLowerCase();
    if (host == 'youtu.be' || host.endsWith('.youtu.be')) {
      final seg = uri.pathSegments.isNotEmpty ? uri.pathSegments.first : '';
      if (RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(seg)) return seg;
    }
    if (uri.pathSegments.length >= 2) {
      final head = uri.pathSegments[0];
      if (head == 'shorts' ||
          head == 'live' ||
          head == 'embed' ||
          head == 'v') {
        final seg = uri.pathSegments[1];
        if (RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(seg)) return seg;
      }
    }
  }
  // 分享文案里混着链接时兜底：按特征串抠第一个合法 ID
  final m = RegExp(r'(?:v=|youtu\.be/|/(?:shorts|live|embed|v)/)'
          r'([A-Za-z0-9_-]{11})')
      .firstMatch(t);
  return m?.group(1);
}

/// 频道直播页链接（@handle/live、/channel/UC…/live、
/// /c/名/live、/user/名/live）：无视频 ID，需先取当前直播。
bool isYoutubeChannelLiveUrl(String text) {
  final uri = Uri.tryParse(text.trim());
  if (uri == null) return false;
  final host = uri.host.toLowerCase();
  if (host != 'youtube.com' && !host.endsWith('.youtube.com')) return false;
  final seg = uri.pathSegments;
  if (seg.length == 2 && seg[0].startsWith('@') && seg[1] == 'live') {
    return seg[0].length > 1;
  }
  return seg.length == 3 &&
      (seg[0] == 'channel' || seg[0] == 'c' || seg[0] == 'user') &&
      seg[1].isNotEmpty &&
      seg[2] == 'live';
}

/// 从频道直播页 HTML 取当前直播 ID：只认 canonical /
/// og:url（页面里其它 videoId 是推荐位，不能乱取）。
String? extractYoutubeChannelLiveVideoId(String html) {
  for (final m in RegExp(
          r'(?:rel="canonical"[^>]*href|property="og:url"[^>]*content)="([^"]+)"')
      .allMatches(html)) {
    final id = extractYoutubeVideoId(m.group(1)!);
    if (id != null) return id;
  }
  return null;
}

/// 取频道直播页并提取当前直播 ID；失败返回 null。
Future<String?> fetchYoutubeChannelLiveVideoId(String url) async {
  try {
    final res = await http.get(Uri.parse(url.trim()), headers: const {
      'User-Agent':
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
      'Accept-Language': 'en-US,en;q=0.9',
    }).timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) return null;
    return extractYoutubeChannelLiveVideoId(res.body);
  } catch (_) {
    return null;
  }
}

/// 频道直播页预检结果：当前直播 ID + 是否正在直播/
/// 预告（upcoming）。isLiveNow 为 null 表示页面没给出
/// 明确标记，此时不拦、照常解析（player 兜底分类）。
class YoutubeChannelLiveCheck {
  const YoutubeChannelLiveCheck(
      {this.videoId,
      this.canonicalVideoId,
      this.candidateIds = const [],
      this.isLiveNow,
      this.isUpcoming = false,
      this.title});
  final String? videoId;

  /// canonical/og:url/重定向给出的主视频 ID：直播页自己
  /// 认定的当前视频，可信，不必再做归属校验。
  final String? canonicalVideoId;

  /// 全部候选 ID（canonical 在前，其后页内带直播/预告
  /// 标记的 ID 去重）：非 canonical 候选可能是推荐位
  /// 串扰，取用前必须校验 channelId 归属。
  final List<String> candidateIds;
  final bool? isLiveNow;
  final bool isUpcoming;
  final String? title;

  /// 明确预告才拦：主视频标了 upcoming 且不在播。
  /// isLiveNow=false 单独出现（已结束/标记串扰）不拦。
  bool get definitelyUpcoming => isUpcoming && isLiveNow != true;
}

/// 从频道直播页 HTML 预检直播状态（纯函数，可单测）。
///
/// ID 来源按可信度：canonical/og:url → 页内与直播标记
/// 同段的主 videoId（24h 新闻频道 canonical 常为
/// undefined，ID 只在页内 JSON 里，2026-12-22 实测）。
/// isLiveNow/isUpcoming 只认与主 videoId 同段（邻近窗口）
/// 的标记，推荐位/预告列表的标记不串扰主直播；主 ID
/// 在页内无同段标记时状态未知（null/false），放行解析。
YoutubeChannelLiveCheck parseYoutubeChannelLiveCheck(String html) {
  String? title;
  final t = RegExp(r'<title>([^<]+) - YouTube</title>').firstMatch(html);
  if (t != null && t.group(1)!.trim().isNotEmpty) title = t.group(1)!.trim();

  // 页内全部 videoId 出现位置与其邻近窗口的直播标记。
  final occurrences = <({String id, bool? liveNow, bool upcoming})>[];
  for (final m in RegExp(r'"videoId":"([A-Za-z0-9_-]{11})"').allMatches(html)) {
    final from = m.start - 300 < 0 ? 0 : m.start - 300;
    final to = m.end + 1200 > html.length ? html.length : m.end + 1200;
    final window = html.substring(from, to);
    bool? liveNow;
    final ln = RegExp(r'"isLiveNow":(true|false)').firstMatch(window);
    if (ln != null) {
      liveNow = ln.group(1) == 'true';
    } else if (window.contains('"isLive":true') ||
        window.contains('"isLiveContent":true')) {
      liveNow = true;
    }
    occurrences.add((
      id: m.group(1)!,
      liveNow: liveNow,
      upcoming: window.contains('"isUpcoming":true'),
    ));
  }

  // 候选：canonical 在前，其后带直播/预告标记的 ID 按
  // 出现顺序去重。无标记的 videoId 可能是推荐位，不收。
  final marked = <String>[];
  for (final o in occurrences) {
    if ((o.liveNow != null || o.upcoming) && !marked.contains(o.id)) {
      marked.add(o.id);
    }
  }
  final canonicalId = extractYoutubeChannelLiveVideoId(html);
  if (canonicalId != null) {
    // 标记绑主视频：只看 canonical ID 自己同段的标记。
    final own = occurrences.where((o) => o.id == canonicalId).firstOrNull;
    return YoutubeChannelLiveCheck(
      videoId: canonicalId,
      canonicalVideoId: canonicalId,
      candidateIds: [canonicalId, ...marked.where((id) => id != canonicalId)],
      isLiveNow: own?.liveNow,
      isUpcoming: own?.upcoming ?? false,
      title: title,
    );
  }
  // 无 canonical（24h 新闻频道常态）：第一个带标记的 ID
  // 只是候选之首，可能是推荐位串扰，调用方必须校验归属。
  final main = occurrences
      .where((o) => o.liveNow != null || o.upcoming)
      .firstOrNull;
  if (main != null) {
    return YoutubeChannelLiveCheck(
      videoId: main.id,
      candidateIds: marked,
      isLiveNow: main.liveNow,
      isUpcoming: main.upcoming,
      title: title,
    );
  }
  // 页面明示预告文案但没给出 ID：仍可如实提示未直播。
  return YoutubeChannelLiveCheck(
    isUpcoming: html.contains('This live event will begin'),
    title: title,
  );
}

/// 取频道直播页做预检；网络失败返回 null（调用方如实
/// 提示没确认到，不冒充未直播、不刷客户端）。
Future<YoutubeChannelLiveCheck?> fetchYoutubeChannelLiveCheck(
    String url) async {
  try {
    final res = await http.get(Uri.parse(url.trim()), headers: const {
      'User-Agent':
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
      'Accept-Language': 'en-US,en;q=0.9',
    }).timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) return null;
    final check = parseYoutubeChannelLiveCheck(res.body);
    if (check.videoId != null) return check;
    // /live 常重定向到 watch?v=…，最终地址里的 ID 同样可信。
    final finalId = extractYoutubeVideoId('${res.request?.url ?? ''}');
    if (finalId == null) return check;
    return YoutubeChannelLiveCheck(
        videoId: finalId,
        canonicalVideoId: finalId,
        candidateIds: [finalId, ...check.candidateIds],
        isLiveNow: check.isLiveNow,
        isUpcoming: check.isUpcoming,
        title: check.title);
  } catch (_) {
    return null;
  }
}

/// 未直播提示（纯函数）：给频道直播列表与最近视频入口，
/// 用户可点开挑回放/等开播，不把预告当解析失败。
String youtubeNotLiveMessage(String channelLiveUrl,
    {String? upcomingTitle}) {
  final base = channelLiveUrl.trim().replaceFirst(RegExp(r'/live/?$'), '');
  final head = (upcomingTitle != null && upcomingTitle.isNotEmpty)
      ? S.tr('这个频道当前未直播（下一场预告：{t}）。', {'t': upcomingTitle})
      : S.tr('这个频道当前未直播。');
  return '$head${S.tr('开播后再点即可；也可以看频道直播列表 {streams} 或最近视频 {videos}，挑一条贴回来解析。', {
        'streams': '$base/streams',
        'videos': '$base/videos'
      })}';
}

/// 频道直播候选 ID 的归属校验结论（纯函数，可单测）。
enum YoutubeLiveCandidateVerdict {
  /// 本频道且正在直播：可用。
  live,

  /// 本频道但未开播/已结束（预告）：如实提示未直播。
  ownNotLive,

  /// 不是本频道的视频（推荐位串扰）：跳过，绝不播错。
  wrongChannel,

  /// 本频道但不是直播（点播/回放）：跳过继续找。
  ownNotLiveContent,

  /// 校验不了（机器人检查/无 videoDetails）：不猜。
  inconclusive,
}

/// 用 player 响应校验候选 ID 是否为本频道正在直播的视频
/// （纯函数）：channelId 必须等于本频道；直播中信号是
/// status=OK 且 liveStreamability 无 offlineSlate（预告
/// 带 offlineSlate 且 status=LIVE_STREAM_OFFLINE，
/// 2026-12-22 VM 实测五频道形态）。
YoutubeLiveCandidateVerdict youtubeLiveCandidateVerdict(
    Map<String, dynamic> json, String expectedChannelId) {
  final vd = json['videoDetails'] as Map<String, dynamic>?;
  final channelId = vd?['channelId'] as String?;
  if (channelId == null || channelId.isEmpty) {
    return YoutubeLiveCandidateVerdict.inconclusive;
  }
  if (channelId != expectedChannelId) {
    return YoutubeLiveCandidateVerdict.wrongChannel;
  }
  final ps = json['playabilityStatus'] as Map<String, dynamic>?;
  final status = (ps?['status'] as String? ?? '').toUpperCase();
  if (status == 'LIVE_STREAM_OFFLINE' ||
      isYoutubeLiveNotStarted(ps?['reason'] as String?)) {
    return YoutubeLiveCandidateVerdict.ownNotLive;
  }
  if (status != 'OK') return YoutubeLiveCandidateVerdict.inconclusive;
  final renderer = (ps?['liveStreamability'] as Map<String, dynamic>?)?[
      'liveStreamabilityRenderer'] as Map<String, dynamic>?;
  if (renderer != null && !renderer.containsKey('offlineSlate')) {
    return YoutubeLiveCandidateVerdict.live;
  }
  return YoutubeLiveCandidateVerdict.ownNotLiveContent;
}

/// 从 resolve_url 响应取频道 ID / 重定向地址（纯函数）：
/// @handle 命中 browseEndpoint.browseId（UC…）；legacy
/// vanity（如 @newsebc）先回 urlEndpoint 指向 /newsebc，
/// 调用方跟随再 resolve 一次。
({String? channelId, String? redirectUrl}) parseYoutubeResolveUrlResponse(
    Map<String, dynamic> json) {
  final endpoint = json['endpoint'] as Map<String, dynamic>?;
  final browseId =
      (endpoint?['browseEndpoint'] as Map<String, dynamic>?)?['browseId']
          as String?;
  if (browseId != null && browseId.startsWith('UC')) {
    return (channelId: browseId, redirectUrl: null);
  }
  final redirect =
      (endpoint?['urlEndpoint'] as Map<String, dynamic>?)?['url'] as String?;
  return (channelId: null, redirectUrl: redirect);
}

/// 从频道 browse 响应取正在直播的条目 ID（纯函数）：
/// lockupViewModel 里带 watching/LIVE 徽标的 11 位
/// contentId，按出现顺序去重。browse 是频道自己的条目，
/// 但取用前仍走 player 归属校验，不单独信任。
List<String> parseYoutubeBrowseLiveCandidateIds(Object? json) {
  final ids = <String>[];
  void walk(Object? node) {
    if (node is Map) {
      final lockup = node['lockupViewModel'];
      if (lockup is Map) {
        final contentId = lockup['contentId'];
        if (contentId is String &&
            RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(contentId) &&
            !ids.contains(contentId)) {
          final text = jsonEncode(lockup);
          if (text.contains('watching') ||
              text.contains('BADGE_STYLE_TYPE_LIVE_NOW')) {
            ids.add(contentId);
          }
        }
      }
      for (final v in node.values) {
        walk(v);
      }
    } else if (node is List) {
      for (final v in node) {
        walk(v);
      }
    }
  }

  walk(json);
  return ids;
}

/// 频道 /live 的最终 ID 决策：canonical 直用；其余候选
/// （页内标记 + browse 直播条目）逐个 player 校验归属，
/// 首个本频道直播胜出；本频道预告如实报未直播；候选全
/// 是别家/点播或校验不了（出口机器人检查）如实提示，
/// 绝不拿未校验的 ID 去播（播错频道比报错更糟）。
Future<String> _resolveChannelLiveId(
    String url, YoutubeChannelLiveCheck? check, _YoutubeApi api) async {
  final canonical = check?.canonicalVideoId;
  if (canonical != null) return canonical;
  final base = url.trim().replaceFirst(RegExp(r'/live/?$'), '');
  final streams = '$base/streams';
  final candidates = <String>[...?check?.candidateIds];
  final expected = await api.resolveChannelId(base);
  var browseOk = false;
  if (expected != null) {
    final browse = await api.browseLiveCandidateIds(expected);
    browseOk = browse.ok;
    for (final id in browse.ids) {
      if (!candidates.contains(id)) candidates.add(id);
    }
  }
  if (candidates.isEmpty) {
    // browse 成功且无直播条目 = 频道当前确实未直播；
    // 否则只是没确认到，不冒充未直播。
    if (browseOk) throw StreamSourceException(youtubeNotLiveMessage(url));
    throw StreamSourceException(S.tr(
        '没能确认这个频道当前直播的视频（直播页没给出视频 ID）。请稍后重试，或打开频道直播列表 {streams} 挑一条正在直播的链接贴回来解析。',
        {'streams': streams}));
  }
  if (expected == null) {
    throw StreamSourceException(S.tr(
        '没能确认这个频道当前直播的视频（无法确认频道身份，为避免播错频道已停止）。请稍后重试，或打开频道直播列表 {streams} 挑一条正在直播的链接贴回来解析。',
        {'streams': streams}));
  }
  var sawInconclusive = false;
  for (final candidate in candidates.take(8)) {
    final Map<String, dynamic> json;
    try {
      json = await api.player(candidate, youtubeClientProfiles.first,
          timeout: const Duration(seconds: 8));
    } catch (_) {
      sawInconclusive = true;
      continue;
    }
    switch (youtubeLiveCandidateVerdict(json, expected)) {
      case YoutubeLiveCandidateVerdict.live:
        return candidate;
      case YoutubeLiveCandidateVerdict.ownNotLive:
        throw StreamSourceException(
            youtubeNotLiveMessage(url, upcomingTitle: check?.title));
      case YoutubeLiveCandidateVerdict.wrongChannel:
      case YoutubeLiveCandidateVerdict.ownNotLiveContent:
        continue;
      case YoutubeLiveCandidateVerdict.inconclusive:
        sawInconclusive = true;
        continue;
    }
  }
  if (sawInconclusive) {
    throw StreamSourceException(S.tr(
        '没能确认这个频道当前直播的视频（当前网络出口被 YouTube 机器人检查，无法校验直播归属，为避免播错频道已停止）。换网络/代理出口或稍后重试，或打开频道直播列表 {streams} 挑一条正在直播的链接贴回来解析。',
        {'streams': streams}));
  }
  throw StreamSourceException(S.tr(
      '没能确认这个频道当前直播的视频（候选经校验都不是这个频道的直播，为避免播错频道已停止）。请稍后重试，或打开频道直播列表 {streams} 挑一条正在直播的链接贴回来解析。',
      {'streams': streams}));
}

/// 解析出的可播放流（纯函数，可单测）。
/// [audioUrl] 非空表示合流配对：[url] 是纯画面流、[audioUrl] 是
/// 纯声音流，播放时外挂音轨同播；为空表示音画合一的合成流/直播。
class YoutubeStream {
  const YoutubeStream({
    required this.title,
    required this.url,
    required this.qualityLabel,
    this.height = 0,
    this.audioUrl = '',
    this.userAgent = '',
    this.fallbackUrl = '',
    this.fallbackAudioUrl = '',
    this.clientName = '',
    this.audioFormat = '',
    this.fallbackAudioFormat = '',
    this.fallbackHeight = 0,
    this.durationSec = 0,
    this.isLive = false,
  });
  final String title;
  final String url;
  final String qualityLabel;
  final int height;
  final String audioUrl;

  /// 签发这条流的 Innertube 客户端 UA；播放时必须原样带上，
  /// googlevideo 会校验（UA 不符返回 403）。
  final String userAgent;

  /// 备选流（同客户端签发）：HLS 首选时的同响应合流配对，
  /// 合成流首选时的同响应配对，或配对首选时的另一声音格式
  /// （[fallbackUrl] 与 [url] 相同、只有声音地址不同）。
  final String fallbackUrl;
  final String fallbackAudioUrl;

  /// 签发客户端名（VISIONOS/ANDROID/…，诊断与换客户端用）。
  final String clientName;

  /// 声音格式标签（如 mp4a.40.2 / opus，带 itag 时形如
  /// 'mp4a.40.2#140'）：声音失败诊断要报出是哪种格式。
  final String audioFormat;

  /// 备选声音格式标签（同上）。
  final String fallbackAudioFormat;

  /// 内嵌备选流的清晰度高度（收集完整性判定用）；0 表示
  /// 未知，按本流 [height] 近似。
  final int fallbackHeight;

  /// 目标时长（秒，videoDetails.lengthSeconds；0=未知/直播）。
  final int durationSec;
  final bool isLive;

  /// 播放本流必须附带的请求头：googlevideo 地址与签发
  /// 客户端绑定，UA 不符返回 403。跨客户端备选各自带
  /// 自己的这份头，绝不能借用首选的。
  Map<String, String> get headers =>
      userAgent.isEmpty ? const {} : {'User-Agent': userAgent};

  /// 声音轨请求头（与 [headers] 同源：同一客户端签发）。
  Map<String, String> get audioHeaders => headers;

  bool get isPair => audioUrl.isNotEmpty;

  /// 是否真合成流（音画合一的单文件；HLS 清单不算——
  /// 清单在播放器里打不开是实测，合成流才是稳定备选）。
  bool get isMuxed => !isPair && !isHlsManifest;

  /// HLS 清单流（manifest.googlevideo.com 或 .m3u8）：名义
  /// height 不是真实清晰度，不能压过可合流配对/合成流——
  /// 清单在 mpv 里 avformat_open 失败是真机实测（2026-12-14），
  /// 合流配对下载合并才是可靠主路，清单只作备选。
  bool get isHlsManifest {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    return host == 'manifest.googlevideo.com' ||
        host.endsWith('.manifest.googlevideo.com') ||
        uri.path.toLowerCase().endsWith('.m3u8') ||
        uri.path.contains('/api/manifest/hls');
  }
}

/// 客户端「地址可下载性」排名（纯函数，越小越优先）：
/// VISIONOS/IOS/WEB_EMBEDDED 签发地址认分块下载；
/// ANDROID 地址整下常 403（无 PO Token 时尤甚），
/// ANDROID_VR 只认有界 Range。候选选择先比这个排名、
/// 再比清晰度——能下下来合流的 720p 胜过下不下来的
/// 1080p（2026-12-14 真机：ANDROID 1080p60 配对画面轨
/// 下载 HTTP 403，合流从未执行）。
int youtubeClientDownloadRank(String clientName) => switch (clientName) {
      'VISIONOS' => 0,
      'IOS' => 1,
      'WEB_EMBEDDED_PLAYER' => 2,
      'TVHTML5' => 2,
      'MWEB' => 3,
      'ANDROID' => 4,
      'ANDROID_VR' => 5,
      _ => 6,
    };

/// 候选优劣比较（纯函数）：≥360p 档位内先比客户端
/// 可下载排名，再比清晰度；低清档只比清晰度（先有得播）。
bool youtubeCandidateBetter(YoutubeStream a, YoutubeStream b) {
  final aTier = a.height >= 360 ? 1 : 0;
  final bTier = b.height >= 360 ? 1 : 0;
  if (aTier != bTier) return aTier > bTier;
  if (aTier == 1) {
    final ra = youtubeClientDownloadRank(a.clientName);
    final rb = youtubeClientDownloadRank(b.clientName);
    if (ra != rb) return ra < rb;
  }
  return a.height > b.height;
}

/// 一条流的内嵌备选属于哪一类（纯函数）：备选带独立
/// 声音轨 = 合流配对；备选是 HLS 清单 = 两类都不算；
/// 其余单文件 = 合成流。无内嵌备选返回 null。
({bool isMuxed, bool isPair, int height})? _embeddedFallbackKind(
    YoutubeStream s) {
  if (s.fallbackUrl.isEmpty) return null;
  final height = s.fallbackHeight > 0 ? s.fallbackHeight : s.height;
  if (s.fallbackAudioUrl.isNotEmpty) {
    return (isMuxed: false, isPair: true, height: height);
  }
  final probe =
      YoutubeStream(title: s.title, url: s.fallbackUrl, qualityLabel: '');
  if (probe.isHlsManifest) return (isMuxed: false, isPair: false, height: 0);
  // 备选与本流同址且无声音轨差异 = 没有真备选
  if (s.fallbackUrl == s.url) return null;
  return (isMuxed: true, isPair: false, height: height);
}

/// 候选池里是否已有合成流（含某条流的内嵌备选，纯函数）。
bool youtubeHasMuxedCandidate(List<YoutubeStream> candidates) => candidates
    .any((s) => s.isMuxed || (_embeddedFallbackKind(s)?.isMuxed ?? false));

/// 候选池里是否已有合流配对（含内嵌备选，纯函数）。
bool youtubeHasPairCandidate(List<YoutubeStream> candidates) => candidates
    .any((s) => s.isPair || (_embeddedFallbackKind(s)?.isPair ?? false));

/// 多客户端收集是否完整、可以停止（纯函数，可单测）。
///
/// 规则：合成流与合流配对互为备选，缺任何一类都不停，
/// 继续试下一个客户端（客户端耗尽由调用方自然结束）。
/// 两类齐备后还要过质量门槛才停，避免 360p 合成流 +
/// 低清配对就提前收工、错过后面客户端的高清：
/// - 最佳合成流达到门槛（默认 720p，限高重解析时为
///   上限本身），或
/// - 有可下载客户端（VISIONOS/IOS/WEB_EMBEDDED）签发的
///   达到门槛的配对（含内嵌备选配对）。
/// 直播只有 HLS 清单（height 0）、不存在配对，拿到即停，
/// 不为凑配对把全部客户端试一遍。
bool youtubeCollectionComplete(List<YoutubeStream> candidates,
    {int? maxHeight}) {
  if (candidates.isEmpty) return false;
  if (candidates.any((s) => s.isHlsManifest && s.height == 0)) {
    return true; // 直播清单
  }
  if (!youtubeHasMuxedCandidate(candidates) ||
      !youtubeHasPairCandidate(candidates)) {
    return false;
  }
  final gate = maxHeight == null || maxHeight > 720 ? 720 : maxHeight;
  for (final s in candidates) {
    if (s.isMuxed && s.height >= gate) return true;
    final fb = _embeddedFallbackKind(s);
    if (fb != null && fb.isMuxed && fb.height >= gate) return true;
    final downloadable = youtubeClientDownloadRank(s.clientName) <= 2;
    if (!downloadable) continue;
    if (s.isPair && s.height >= gate) return true;
    if (fb != null && fb.isPair && fb.height >= gate) return true;
  }
  return false;
}

/// 一条备选流 + 它自己的请求头（纯数据模型）。
///
/// 共享频道模型（StreamChannel）只有首选的 headers、
/// 没有备选头字段，跨客户端备选若只带地址必然因 UA
/// 不符被 googlevideo 403。因此备选在本文件内以此
/// 模型传递：流、画面头、声音头三者绑定，取用时整份
/// 建频道（见 _channelForStream）。
class YoutubeAlternate {
  const YoutubeAlternate(this.stream);

  final YoutubeStream stream;

  String get clientName => stream.clientName;

  /// 本备选自己的请求头（签发客户端 UA 等）。
  Map<String, String> get headers => stream.headers;

  /// 本备选声音轨自己的请求头。
  Map<String, String> get audioHeaders => stream.audioHeaders;
}

/// 跨客户端备选的内存缓存（纯逻辑，时钟可注入单测）。
/// 只保留最近一个视频的备选、带 TTL：googlevideo 地址
/// 会过期，过期备选宁可重新解析也不拿死地址去播。
class YoutubeAlternateCache {
  YoutubeAlternateCache({this.ttl = const Duration(minutes: 30)});

  final Duration ttl;
  String? _videoId;
  List<YoutubeAlternate> _alternates = const [];
  DateTime? _storedAt;

  void put(String videoId, List<YoutubeAlternate> alternates, {DateTime? now}) {
    _videoId = videoId;
    _alternates = List.unmodifiable(alternates);
    _storedAt = now ?? DateTime.now();
  }

  /// 取一条非 [excludeClientName] 签发的备选（按收集时
  /// 的偏好顺序）；无缓存/视频不符/已过期返回 null。
  YoutubeAlternate? pick(String videoId, String excludeClientName,
      {DateTime? now}) {
    if (_videoId != videoId || _storedAt == null) return null;
    if ((now ?? DateTime.now()).difference(_storedAt!) > ttl) return null;
    for (final alt in _alternates) {
      if (alt.clientName.isNotEmpty && alt.clientName != excludeClientName) {
        return alt;
      }
    }
    return null;
  }

  void clear() {
    _videoId = null;
    _alternates = const [];
    _storedAt = null;
  }
}

/// 双轨流式是否值得首选（纯函数）：高清配对且声音轨
/// 存在。低清配对双轨收益不及合成流稳定性，不首选。
bool dualTrackViable(YoutubeStream s) =>
    s.isPair && s.height >= 720 && s.audioUrl.isNotEmpty;

/// 首选 + 备选的播放候选（纯决策结果）。
class YoutubeCandidateSelection {
  const YoutubeCandidateSelection(this.primary, this.fallback,
      [this.alternates = const []]);
  final YoutubeStream primary;

  /// 同客户端签发的备选（UA 可复用，可进频道 fallbackUrl）；
  /// 无同 UA 备选为 null。跨客户端备选见 [alternates]，
  /// 各自带请求头，不进 fallbackUrl。
  final YoutubeStream? fallback;

  /// 全部备选（同客户端内嵌备选 + 跨客户端候选），按
  /// 偏好排序，每条带自己的请求头。
  final List<YoutubeAlternate> alternates;
}

/// 从多客户端候选里选首选与备选（纯函数，可单测）。
/// 首选规则与既有行为一致：≥360p 合成流优先，其次最高
/// 合流配对，再其次低清合成流/HLS。进频道 fallbackUrl
/// 的备选只取与首选同一 UA 的流（频道模型无备选头字段，
/// 跨 UA 地址必 403）；全部备选（含跨客户端）另以
/// YoutubeAlternate 列表返回，每条带自己的请求头，
/// 供换客户端一级整份取用。
YoutubeCandidateSelection? selectYoutubePlaybackCandidates(
    List<YoutubeStream> candidates) {
  if (candidates.isEmpty) return null;
  YoutubeStream? bestMuxed;
  YoutubeStream? bestPair;
  YoutubeStream? bestHls;
  for (final s in candidates) {
    // HLS 清单独立成池：与合成流混池时名义高度会遮住真合成流，
    // 首选变回 mpv 打不开的清单（审计 H2）。
    if (s.isHlsManifest && !s.isPair) {
      if (bestHls == null || youtubeCandidateBetter(s, bestHls)) bestHls = s;
    } else if (s.isPair) {
      if (bestPair == null || youtubeCandidateBetter(s, bestPair)) {
        bestPair = s;
      }
    } else if (bestMuxed == null || youtubeCandidateBetter(s, bestMuxed)) {
      bestMuxed = s;
    }
  }
  // 双轨流式高清（2026-12-15）：≥720p 配对首选，mpv
  // audio-files 预置双轨同播、不整文件下载合并——v0.23
  // 不稳定是把播放绑在下载合并上（403 即黑屏），不是配对
  // 本身。双轨挂载失败由播放层备选链降到合成流并如实
  // 提示；下载/录像仍走合并。低清配对不压过合成流。
  final primary = (bestPair != null && dualTrackViable(bestPair))
      ? bestPair
      : (bestMuxed != null && bestMuxed.height >= 360)
          ? bestMuxed
          : (bestPair != null && bestPair.height >= 360)
              ? bestPair
              : (bestMuxed ?? bestPair ?? bestHls)!;
  YoutubeStream? fallback;
  if (primary.fallbackUrl.isNotEmpty &&
      (primary.fallbackUrl != primary.url ||
          primary.fallbackAudioUrl != primary.audioUrl)) {
    fallback = YoutubeStream(
      title: primary.title,
      url: primary.fallbackUrl,
      audioUrl: primary.fallbackAudioUrl,
      qualityLabel: primary.qualityLabel,
      height: primary.height,
      userAgent: primary.userAgent,
      clientName: primary.clientName,
      audioFormat: primary.fallbackAudioFormat,
    );
  } else {
    // 同 UA 的另一条候选：首选是配对时优先带声音的合成流
    // （哪怕低清，有声胜无声），首选是合成流时取最高配对。
    final sameUa = candidates
        .where((s) =>
            !identical(s, primary) &&
            s.userAgent == primary.userAgent &&
            (s.url != primary.url || s.audioUrl != primary.audioUrl))
        .toList();
    if (sameUa.isNotEmpty) {
      sameUa.sort((a, b) {
        int rank(YoutubeStream s) => primary.isPair
            ? (s.isPair ? 1 : 0) // 合成流优先
            : (s.isPair ? 0 : 1); // 配对优先
        final r = rank(a).compareTo(rank(b));
        return r != 0 ? r : b.height.compareTo(a.height);
      });
      fallback = sameUa.first;
    }
  }
  // 全部备选：首选的内嵌备选（同客户端）+ 其余候选
  // （含跨客户端），按「与首选异类优先（合成流↔配对
  // 互备）、再按候选优劣」排序；每条以 YoutubeAlternate
  // 携带自己的请求头。按地址+声音地址去重。
  final alternateStreams = <YoutubeStream>[];
  final seen = <String>{'${primary.url}\n${primary.audioUrl}'};
  void addAlternate(YoutubeStream s) {
    if (seen.add('${s.url}\n${s.audioUrl}')) alternateStreams.add(s);
  }

  if (fallback != null) addAlternate(fallback);
  final rest = candidates.where((s) => !identical(s, primary)).toList();
  final restIndex = {for (var i = 0; i < rest.length; i++) rest[i]: i};
  rest.sort((a, b) {
    int rank(YoutubeStream s) => primary.isPair
        ? (s.isMuxed
            ? 0
            : s.isPair
                ? 1
                : 2)
        : (s.isPair
            ? 0
            : s.isMuxed
                ? 1
                : 2);
    final r = rank(a).compareTo(rank(b));
    if (r != 0) return r;
    if (youtubeCandidateBetter(a, b)) return -1;
    if (youtubeCandidateBetter(b, a)) return 1;
    return restIndex[a]!.compareTo(restIndex[b]!);
  });
  for (final s in rest) {
    addAlternate(s);
    // 该候选的内嵌备选同属其客户端，一并保留（带其 UA）
    if (s.fallbackUrl.isNotEmpty &&
        (s.fallbackUrl != s.url || s.fallbackAudioUrl != s.audioUrl)) {
      addAlternate(YoutubeStream(
        title: s.title,
        url: s.fallbackUrl,
        audioUrl: s.fallbackAudioUrl,
        qualityLabel: s.qualityLabel,
        height: s.fallbackHeight > 0 ? s.fallbackHeight : s.height,
        userAgent: s.userAgent,
        clientName: s.clientName,
        audioFormat: s.fallbackAudioFormat,
      ));
    }
  }
  return YoutubeCandidateSelection(
    primary,
    fallback,
    [for (final s in alternateStreams) YoutubeAlternate(s)],
  );
}

/// 逐客户端失败诊断（纯函数）：全部客户端都拿不到流时，
/// 报错要逐个报客户端与原因，而不是只报最后一个让用户
/// 以为只有一种失败。相同原因合并计数，防状态区刷屏。
String formatYoutubeClientFailures(
    List<({String client, String message, YoutubeFailureKind? kind})>
        failures) {
  if (failures.isEmpty) {
    return S.tr('YouTube 接口没有返回播放信息，解析停止。');
  }
  if (failures.length == 1) {
    return S.tr('YouTube 解析失败（{client}）：{m}',
        {'client': failures.first.client, 'm': failures.first.message});
  }
  final byMessage = <String, List<String>>{};
  for (final f in failures) {
    byMessage.putIfAbsent(f.message, () => []).add(f.client);
  }
  final parts = [
    for (final e in byMessage.entries) '${e.value.join('/')}: ${e.key}',
  ];
  return S.tr('YouTube 全部客户端解析失败。{detail}', {'detail': parts.join('；')});
}

enum YoutubeFailureKind {
  /// 出口被机器人检查（Sign in to confirm you're not a bot）：
  /// 与真需登录区分——换出口/刷新游客身份/自建带自己
  /// Cookie 的解析服务可能恢复，真权限问题不会。
  botCheck,

  /// 需要登录/会员/年龄验证。
  loginRequired,

  /// 已删除/私密/不可见，换客户端也不会变。
  unavailable,

  /// 直播未开始（预告/upcoming）或已结束：换客户端、
  /// 转交解析服务都不会变，立即停并如实提示未直播。
  notLive,

  /// 可播但只有分离音视频流，没有合成流。
  noMuxed,

  /// 接口没给播放信息等其他情况。
  other,
}

class YoutubeParseOutcome {
  const YoutubeParseOutcome._(
      this.stream, this.failureKind, this.failureMessage);
  factory YoutubeParseOutcome.ok(YoutubeStream stream) =>
      YoutubeParseOutcome._(stream, null, '');
  factory YoutubeParseOutcome.fail(YoutubeFailureKind kind, String message) =>
      YoutubeParseOutcome._(null, kind, message);

  final YoutubeStream? stream;
  final YoutubeFailureKind? failureKind;
  final String failureMessage;
}

/// 解析 Innertube player 接口 JSON，取可播放流地址（纯函数，可单测）。
/// 优先带声音的合成流；只有分离音视频流时取合流配对；
/// 无权播放/凑不齐配对时如实抛错，绝不解密签名、绝不绕过。
YoutubeStream parseYoutubePlayerResponse(Map<String, dynamic> json,
    {String userAgent = '', String clientName = '', int? maxHeight}) {
  final outcome = tryParseYoutubePlayerResponse(json,
      userAgent: userAgent, clientName: clientName, maxHeight: maxHeight);
  final stream = outcome.stream;
  if (stream != null) return stream;
  throw StreamSourceException(outcome.failureMessage);
}

/// outcome 版：失败不抛错，带分类返回，供多客户端重试决策。
/// [maxHeight] 为清晰度上限（看门狗限高重解析用）：合成流与
/// 合流配对都按上限选，HLS 清单在限高时不取（ABR 起始码率
/// 不可控，限高重试要的是确定低码率）。
YoutubeParseOutcome tryParseYoutubePlayerResponse(Map<String, dynamic> json,
    {String userAgent = '', String clientName = '', int? maxHeight}) {
  final ps = json['playabilityStatus'] as Map<String, dynamic>?;
  final status = (ps?['status'] as String? ?? '').toUpperCase();
  if (status != 'OK') {
    if (status == 'LOGIN_REQUIRED') {
      if (isYoutubeBotCheck(ps?['reason'] as String?)) {
        return YoutubeParseOutcome.fail(
          YoutubeFailureKind.botCheck,
          S.tr('YouTube 对当前网络出口做了机器人检查（Sign in to confirm），游客解析被拦；换网络/代理出口或稍后重试可能恢复。'),
        );
      }
      return YoutubeParseOutcome.fail(
        YoutubeFailureKind.loginRequired,
        S.tr('这个视频需要登录、会员或年龄验证，本工具不绕过权限，请用你有权限的官方方式观看。'),
      );
    }
    final reason = (ps?['reason'] as String?)?.trim();
    if (status == 'LIVE_STREAM_OFFLINE' ||
        isYoutubeLiveNotStarted(reason)) {
      return YoutubeParseOutcome.fail(
        YoutubeFailureKind.notLive,
        S.tr('这个频道当前未直播（直播还没开始或已结束）。开播后再解析，或贴频道最近视频链接。'),
      );
    }
    if (reason != null && reason.isNotEmpty) {
      return YoutubeParseOutcome.fail(
        YoutubeFailureKind.unavailable,
        S.tr('这个视频不可播：{r}', {'r': reason}),
      );
    }
    return YoutubeParseOutcome.fail(
      YoutubeFailureKind.other,
      S.tr('YouTube 接口没有返回播放信息，解析停止。'),
    );
  }
  final vd = json['videoDetails'] as Map<String, dynamic>?;
  final title = (vd?['title'] as String? ?? '').trim();
  final durationSec =
      int.tryParse('${vd?['lengthSeconds'] ?? ''}') ?? 0;
  final sd = json['streamingData'] as Map<String, dynamic>?;
  final isLive = vd?['isLiveContent'] == true;
  final hls = sd?['hlsManifestUrl'] as String?;
  if (hls != null && hls.isNotEmpty && (isLive || maxHeight == null)) {
    // HLS 清单（直播必走；点播时 VISIONOS/IOS 等客户端也给）：
    // 音画合一、自适应码率，分段请求天然避开 googlevideo 对
    // 单条 open-ended 请求的限速/拒绝，比合流配对稳得多。
    // height 取名义 720 参与多客户端排序（实际由 ABR 决定）。
    // 同响应里顺手选好合流配对作备选：HLS 清单在播放器里
    // 打不开时直接改播配对，不必重新解析。
    final pair = isLive
        ? null
        : selectAdaptivePair(sd ?? const {}, title,
            userAgent: userAgent,
            clientName: clientName,
            maxHeight: maxHeight);
    // 点播且有合流配对：配对作首选（下载合并声音必然在），
    // HLS 清单降为备选——清单在 mpv 里 avformat_open 失败
    // 是 2026-12-14 真机实测，旧顺序用户先看到黑屏失败、
    // 备选链要等看门狗走完。直播/无配对仍走清单。
    if (pair != null && pair.height >= 360) {
      // 同响应若还有带声音的合成流，它是最稳的备选（单文件
      // 有声），不能被 HLS 清单挤掉丢弃（2026-12-15 审计：
      // 旧逻辑 HLS 分支直接 return，合成流从未被收集）。
      final muxed = _bestMuxedFormat(sd ?? const {}, maxHeight);
      return YoutubeParseOutcome.ok(YoutubeStream(
        title: pair.title,
        url: pair.url,
        audioUrl: pair.audioUrl,
        qualityLabel: pair.qualityLabel,
        height: pair.height,
        userAgent: userAgent,
        fallbackUrl: muxed?.url ?? hls,
        fallbackHeight: muxed?.height ?? 720,
        clientName: clientName,
        audioFormat: pair.audioFormat,
        durationSec: durationSec,
      ));
    }
    return YoutubeParseOutcome.ok(YoutubeStream(
      title: title.isEmpty ? 'YouTube' : title,
      url: hls,
      qualityLabel: isLive ? S.tr('直播') : S.tr('自动清晰度'),
      height: isLive ? 0 : 720,
      userAgent: userAgent,
      fallbackUrl: pair?.url ?? '',
      fallbackAudioUrl: pair?.audioUrl ?? '',
      fallbackHeight: pair?.height ?? 0,
      clientName: clientName,
      fallbackAudioFormat: pair?.audioFormat ?? '',
      durationSec: isLive ? 0 : durationSec,
      isLive: isLive,
    ));
  }
  if (isLive) {
    return YoutubeParseOutcome.fail(
      YoutubeFailureKind.other,
      S.tr('这个视频是直播，接口没有给出可播放的直播流。'),
    );
  }
  if (sd == null) {
    return YoutubeParseOutcome.fail(
      YoutubeFailureKind.other,
      S.tr('YouTube 接口没有返回播放信息，解析停止。'),
    );
  }
  final muxed = _bestMuxedFormat(sd, maxHeight);
  final best = muxed?.format;
  final bestHeight = muxed?.height ?? -1;
  if (best == null) {
    // 没有合成流：试真合流配对（adaptiveFormats 里带直接 url 的
    // 画面流 + 声音流）。配对成功照样能播；凑不齐（格式全带
    // signatureCipher 等）才如实失败，转交解析服务。
    final pair = selectAdaptivePair(sd, title,
        userAgent: userAgent, clientName: clientName, maxHeight: maxHeight);
    if (pair != null) {
      return YoutubeParseOutcome.ok(YoutubeStream(
        title: pair.title,
        url: pair.url,
        qualityLabel: pair.qualityLabel,
        height: pair.height,
        audioUrl: pair.audioUrl,
        userAgent: pair.userAgent,
        fallbackUrl: pair.fallbackUrl,
        fallbackAudioUrl: pair.fallbackAudioUrl,
        clientName: pair.clientName,
        audioFormat: pair.audioFormat,
        fallbackAudioFormat: pair.fallbackAudioFormat,
        fallbackHeight: pair.fallbackHeight,
        durationSec: durationSec,
      ));
    }
    return YoutubeParseOutcome.fail(
      YoutubeFailureKind.noMuxed,
      S.tr(
          'YouTube 没有给出可直接播放的流：合成流和可配对的分离音视频流都没有（带签名加密的格式本工具不解密）。配置自建解析服务后可自动转交处理。'),
    );
  }
  final url = best['url'] as String;
  // 合成流首选时也把同响应合流配对留作备选：合成流地址被
  // 播放器拒绝时改播配对，不必重新解析才有第二条路。
  final pair = selectAdaptivePair(sd, title,
      userAgent: userAgent, clientName: clientName, maxHeight: maxHeight);
  return YoutubeParseOutcome.ok(YoutubeStream(
    title: title.isEmpty ? 'YouTube' : title,
    url: url,
    qualityLabel: (best['qualityLabel'] as String?) ?? '',
    height: bestHeight,
    userAgent: userAgent,
    fallbackUrl: pair?.url ?? '',
    fallbackAudioUrl: pair?.audioUrl ?? '',
    fallbackHeight: pair?.height ?? 0,
    clientName: clientName,
    audioFormat: youtubeAudioFormatLabel(best),
    fallbackAudioFormat: pair?.audioFormat ?? '',
    durationSec: durationSec,
  ));
}

/// 从 formats 里选最佳合成流（纯函数）：只取带直接 url 的
/// 音画合一流（signatureCipher 不解密；只有视频 codec 的
/// 分离流不取，播出来没声音）。偏好上限内最高的（默认
/// ≤720p）；只有更高时取其中最低的；同清晰度优先 mp4。
({Map<String, dynamic> format, String url, int height})? _bestMuxedFormat(
    Map<String, dynamic> sd, int? maxHeight) {
  final formats = (sd['formats'] as List?) ?? const [];
  final cap = maxHeight ?? 720;
  Map<String, dynamic>? best;
  var bestHeight = -1;
  int rank(int height) => height <= cap ? height : cap - (height - cap);
  for (final f in formats) {
    if (f is! Map) continue;
    final m = f.cast<String, dynamic>();
    final url = m['url'] as String?;
    if (url == null || url.isEmpty) continue;
    final mime = (m['mimeType'] as String? ?? '').toLowerCase();
    if (!mime.contains('video/')) continue;
    if (mime.contains('codecs=') &&
        !mime.contains('mp4a') &&
        !mime.contains('opus')) {
      continue;
    }
    final height = (m['height'] as num?)?.toInt() ?? 0;
    final isMp4 = mime.contains('video/mp4');
    if (best == null) {
      best = m;
      bestHeight = height;
      continue;
    }
    final bestIsMp4 =
        (best['mimeType'] as String? ?? '').toLowerCase().contains('video/mp4');
    if (rank(height) > rank(bestHeight) ||
        (height == bestHeight && isMp4 && !bestIsMp4)) {
      best = m;
      bestHeight = height;
    }
  }
  if (best == null) return null;
  return (format: best, url: best['url'] as String, height: bestHeight);
}

/// 从 adaptiveFormats 里选合流配对（纯函数，可单测）。
///
/// 画面流：只取带直接 url 的纯视频格式（signatureCipher 不解密），
/// 偏好上限内最高的（默认 ≤1080p，设备解码与带宽平衡）。
/// codec 强偏好 avc1：有 ≥360p 的 avc1 时只在 avc1 里选
/// （vp9/av01 在不少设备上只能软解，1080p 软解会卡成
/// 一直缓冲黑屏）；没有可用 avc1 时 vp9/av01 封顶 720p。
/// 只有超过上限的格式时取其中最低的。
/// 声音流：只取带直接 url 的纯音频格式，优先原声轨
/// （无 audioTrack 或 isDefault，避开 AI 配音轨），
/// 同档优先 mp4a/aac，其次 opus，码率取高。
/// 任一侧凑不齐返回 null，调用方如实失败/转交解析服务。
YoutubeStream? selectAdaptivePair(Map<String, dynamic> sd, String title,
    {String userAgent = '', String clientName = '', int? maxHeight}) {
  final adaptive = (sd['adaptiveFormats'] as List?) ?? const [];
  final cap = maxHeight == null || maxHeight > 1080 ? 1080 : maxHeight;
  // 画面候选先全收集，再按 codec 规则收窄池子（见函数头注释）
  final videoCandidates =
      <({Map<String, dynamic> format, int height, int codec})>[];
  // 声音候选全收集排序：首选之外还要备选格式（m4a 失败换
  // opus 等），只留一条是声音死路的来源。
  final audioCandidates = <({
    Map<String, dynamic> format,
    int score,
    bool isOriginal,
    String codec
  })>[];
  for (final f in adaptive) {
    if (f is! Map) continue;
    final m = f.cast<String, dynamic>();
    final url = m['url'] as String?;
    if (url == null || url.isEmpty) continue; // 签名加密格式不取
    final mime = (m['mimeType'] as String? ?? '').toLowerCase();
    if (mime.contains('video/')) {
      // 纯画面流的 codecs 只有视频 codec；带音频 codec 的不是分离流
      if (mime.contains('mp4a') || mime.contains('opus')) continue;
      final height = (m['height'] as num?)?.toInt() ?? 0;
      if (height <= 0) continue;
      final codec = mime.contains('avc1')
          ? 3
          : mime.contains('vp9') || mime.contains('vp09')
              ? 2
              : 1; // av01 等
      videoCandidates.add((format: m, height: height, codec: codec));
    } else if (mime.contains('audio/')) {
      final track = m['audioTrack'];
      final isOriginal = track is! Map || track['isDefault'] == true;
      final codec = mime.contains('mp4a')
          ? 'mp4a'
          : mime.contains('opus')
              ? 'opus'
              : 'other';
      final codecScore = codec == 'mp4a' ? 2 : 1; // opus 等垫底
      final bitrate = (m['bitrate'] as num?)?.toInt() ?? 0;
      // 原声轨压倒一切，其次 codec，最后码率（码率封顶防溢出权重）
      final score =
          (isOriginal ? 1 << 30 : 0) + codecScore * 1000000 + bitrate ~/ 1000;
      audioCandidates
          .add((format: m, score: score, isOriginal: isOriginal, codec: codec));
    }
  }
  // codec 收窄：有 ≥360p avc1 只选 avc1；否则 vp9/av01 封顶 720p
  final hasUsableAvc =
      videoCandidates.any((c) => c.codec == 3 && c.height >= 360);
  final pool = hasUsableAvc
      ? videoCandidates.where((c) => c.codec == 3).toList()
      : videoCandidates;
  final poolCap = hasUsableAvc ? cap : (cap < 720 ? cap : 720);
  Map<String, dynamic>? bestVideo;
  var bestVideoScore = -1;
  for (final c in pool) {
    // 清晰度分：上限内越高越好；超上限越低越好（封顶惩罚）
    final heightScore =
        c.height <= poolCap ? c.height : poolCap - (c.height - poolCap);
    final score = heightScore * 10 + c.codec;
    if (score > bestVideoScore) {
      bestVideoScore = score;
      bestVideo = c.format;
    }
  }
  if (bestVideo == null || audioCandidates.isEmpty) return null;
  audioCandidates.sort((a, b) => b.score.compareTo(a.score));
  final bestAudio = audioCandidates.first;
  // 备选声音：与首选同为原声轨（绝不静默换成 AI 配音轨）、
  // 地址不同，优先不同 codec（m4a↔opus），其次次高分。
  ({
    Map<String, dynamic> format,
    int score,
    bool isOriginal,
    String codec
  })? alternateAudio;
  for (final c in audioCandidates.skip(1)) {
    if (c.isOriginal != bestAudio.isOriginal) continue;
    if (c.format['url'] == bestAudio.format['url']) continue;
    if (c.codec != bestAudio.codec) {
      alternateAudio = c;
      break;
    }
    alternateAudio ??= c;
  }
  final height = (bestVideo['height'] as num?)?.toInt() ?? 0;
  final label = (bestVideo['qualityLabel'] as String?) ??
      (height > 0 ? '${height}p' : '');
  final audioLabel = youtubeAudioFormatLabel(bestAudio.format);
  return YoutubeStream(
    title: title.isEmpty ? 'YouTube' : title,
    url: bestVideo['url'] as String,
    audioUrl: bestAudio.format['url'] as String,
    qualityLabel: label.isEmpty
        ? S.tr('合流')
        : '$label · ${S.tr('合流')}${audioLabel.isEmpty ? '' : ' · $audioLabel'}',
    height: height,
    userAgent: userAgent,
    // 备选 = 同画面 + 另一声音格式，合并/挂载失败时直接换。
    fallbackUrl: alternateAudio == null ? '' : bestVideo['url'] as String,
    fallbackAudioUrl: alternateAudio?.format['url'] as String? ?? '',
    fallbackHeight: alternateAudio == null ? 0 : height,
    clientName: clientName,
    audioFormat: audioLabel,
    fallbackAudioFormat: alternateAudio == null
        ? ''
        : youtubeAudioFormatLabel(alternateAudio.format),
  );
}

/// 声音格式标签（纯函数）：从 mimeType 的 codecs 里取音频
/// codec（mp4a.40.2/opus），带 itag 时附 '#itag'。
/// 只作诊断展示，不参与选择。
String youtubeAudioFormatLabel(Map<String, dynamic> format) {
  final mime = (format['mimeType'] as String? ?? '').toLowerCase();
  String codec = '';
  final m = RegExp(r'codecs="([^"]*)"').firstMatch(mime);
  if (m != null) {
    for (final part in m.group(1)!.split(',')) {
      final c = part.trim();
      if (c.startsWith('mp4a') ||
          c == 'opus' ||
          c.startsWith('ac-3') ||
          c.startsWith('ec-3')) {
        codec = c;
        break;
      }
    }
  }
  if (codec.isEmpty) {
    codec = mime.contains('mp4a')
        ? 'mp4a'
        : mime.contains('opus')
            ? 'opus'
            : '';
  }
  final itag = format['itag'];
  if (codec.isEmpty) return itag == null ? '' : 'itag$itag';
  return itag == null ? codec : '$codec#$itag';
}

/// Innertube 游客客户端配置。顺序按「地址可播性」排（与 yt-dlp
/// 当前默认一致）：VISIONOS（无 n 限速、无 cipher、无 PO
/// Token，地址认各种请求形状）→ ANDROID → IOS（常给 HLS
/// 清单）→ WEB_EMBEDDED_PLAYER（仅可嵌入视频）→ ANDROID_VR
/// 垫底（地址拒绝 open-ended 请求、只认有界 Range，播放器
/// 拉流易一直缓冲，仅作最后手段）。任一客户端的格式集都
/// 可能只有分离流，所以逐个试；全部失败再转交解析服务。
class YoutubeClientProfile {
  const YoutubeClientProfile({
    required this.clientName,
    required this.clientId,
    required this.clientVersion,
    required this.userAgent,
    this.clientFields = const {},
    this.embedUrl,
  });

  final String clientName;

  /// X-Youtube-Client-Name 头的数字 id（yt-dlp 同款映射）。
  final String clientId;
  final String clientVersion;
  final String userAgent;
  final Map<String, dynamic> clientFields;
  final String? embedUrl;
}

const youtubeClientProfiles = <YoutubeClientProfile>[
  YoutubeClientProfile(
    clientName: 'VISIONOS',
    clientId: '101',
    clientVersion: '1.02',
    userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) '
        'AppleWebKit/605.1.15 (KHTML, like Gecko) '
        'Version/26.0 Safari/605.1.15',
    clientFields: {
      'deviceMake': 'Apple',
      'deviceModel': 'RealityDevice17,1',
      'osName': 'visionOS',
      'osVersion': '26.5.23O471',
    },
  ),
  YoutubeClientProfile(
    clientName: 'ANDROID',
    clientId: '3',
    clientVersion: '21.26.364',
    userAgent:
        'com.google.android.youtube/21.26.364 (Linux; U; Android 11) gzip',
    clientFields: {'osName': 'Android', 'osVersion': '11'},
  ),
  YoutubeClientProfile(
    clientName: 'IOS',
    clientId: '5',
    clientVersion: '21.26.4',
    userAgent: 'com.google.ios.youtube/21.26.4 (iPhone16,2; U; CPU iOS 18_2 '
        'like Mac OS X;)',
    clientFields: {
      'deviceMake': 'Apple',
      'deviceModel': 'iPhone16,2',
      'osName': 'iPhone',
      'osVersion': '18.2.22C152',
    },
  ),
  YoutubeClientProfile(
    clientName: 'TVHTML5',
    clientId: '7',
    clientVersion: '7.20250219.14.00',
    userAgent: 'Mozilla/5.0 (SMART-TV; Linux; Tizen 6.5) AppleWebKit/537.36 '
        '(KHTML, like Gecko) 85.0.4183.93/6.5 TV Safari/537.36',
    clientFields: {'deviceMake': 'Samsung', 'osName': 'Tizen', 'osVersion': '6.5'},
  ),
  YoutubeClientProfile(
    clientName: 'MWEB',
    clientId: '2',
    clientVersion: '2.20250219.01.00',
    userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_2 like Mac OS X) '
        'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.2 '
        'Mobile/15E148 Safari/604.1',
    clientFields: {'deviceMake': 'Apple', 'osName': 'iPhone', 'osVersion': '18.2'},
  ),
  YoutubeClientProfile(
    clientName: 'WEB_EMBEDDED_PLAYER',
    clientId: '56',
    clientVersion: '1.20250219.01.00',
    userAgent: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0.6099.230 Safari/537.36',
    embedUrl: 'https://www.youtube.com/',
  ),
  YoutubeClientProfile(
    clientName: 'ANDROID_VR',
    clientId: '28',
    clientVersion: '1.65.10',
    userAgent: 'com.google.android.apps.youtube.vr.oculus/1.65.10 '
        '(Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
    clientFields: {
      'deviceMake': 'Oculus',
      'deviceModel': 'Quest 3',
      'androidSdkVersion': 32,
      'osName': 'Android',
      'osVersion': '12L',
    },
  ),
];

/// 从 youtube.com 首页 HTML 提取 visitorData（纯函数）。
/// 无 visitorData 时 VISIONOS 等客户端常被 LOGIN_REQUIRED
/// （Sign in to confirm you're not a bot）整类拦下，真机
/// 2026-12-15 只剩 ANDROID 一家。带上游客 visitorData
/// 是 yt-dlp 同款做法，不涉及登录态。
String? extractVisitorData(String html) {
  final m = RegExp(r'"visitorData"\s*:\s*"([^"]+)"').firstMatch(html);
  final raw = m?.group(1);
  if (raw == null || raw.isEmpty) return null;
  // 首页 HTML 里 visitorData 常带 JSON 转义（\\u003d 等），
  // 原样发给 Innertube 会被判无效游客身份。按 JSON 字符串
  // 解一层；解不开就用原值。
  try {
    final decoded = jsonDecode('"$raw"');
    if (decoded is String && decoded.isNotEmpty) return decoded;
  } catch (_) {}
  return raw;
}

/// LOGIN_REQUIRED 是否机器人检查（纯函数）：与真需登录/
/// 会员/年龄验证区分——机器人检查换客户端/带 visitorData
/// 可能过，真权限问题换什么都过不了，报错文案不能混。
bool isYoutubeBotCheck(String? reason) {
  final r = (reason ?? '').toLowerCase();
  // 注意 'Sign in to confirm your age' 是年龄验证不是机器人
  // 检查，不能只匹配 'confirm you'。
  return r.contains('not a bot') || r.contains('unusual traffic');
}

/// 直播未开始判定（纯函数）：预告页 player 返回
/// LIVE_STREAM_OFFLINE / 「live event will begin」类
/// reason，各客户端一致，不是解析故障。
bool isYoutubeLiveNotStarted(String? reason) {
  if (reason == null) return false;
  final r = reason.toLowerCase();
  return r.contains('live event will begin') ||
      r.contains('will begin in a few moments') ||
      r.contains('premiere will begin') ||
      r.contains('this live stream recording is not available');
}



/// Innertube player 请求构造（纯函数，可单测）。
/// 形状对齐 yt-dlp/NewPipe 已知正常形态：context.client
/// 带 hl/gl/visitorData，playbackContext 带
/// html5Preference，头带 X-Youtube-Client-Name/Version、
/// Origin、Referer(watch 页)、Accept-Language。
/// 不带 API key（yt-dlp/NewPipe 均不带，key 可选）、
/// 不带 Sec-Fetch-Mode: navigate（那是页面导航形态，
/// API POST 发这个与真实客户端不符）。
({Map<String, dynamic> body, Map<String, String> headers})
    buildYoutubePlayerRequest(
        YoutubeClientProfile client, String videoId, String? visitorData) {
  final body = <String, dynamic>{
    'context': {
      'client': {
        'clientName': client.clientName,
        'clientVersion': client.clientVersion,
        'userAgent': client.userAgent,
        'hl': 'en',
        'gl': 'US',
        'timeZone': 'UTC',
        'utcOffsetMinutes': 0,
        if (visitorData != null) 'visitorData': visitorData,
        ...client.clientFields,
      },
      if (client.embedUrl != null)
        'thirdParty': {'embedUrl': client.embedUrl},
    },
    'videoId': videoId,
    'playbackContext': {
      'contentPlaybackContext': {'html5Preference': 'HTML5_PREF_WANTS'},
    },
    'contentCheckOk': true,
    'racyCheckOk': true,
  };
  final headers = <String, String>{
    'Content-Type': 'application/json',
    'User-Agent': client.userAgent,
    'X-Youtube-Client-Name': client.clientId,
    'X-Youtube-Client-Version': client.clientVersion,
    'Origin': 'https://www.youtube.com',
    'Referer': 'https://www.youtube.com/watch?v=$videoId',
    'Accept-Language': 'en-US,en;q=0.9',
    if (visitorData != null) 'X-Goog-Visitor-Id': visitorData,
  };
  return (body: body, headers: headers);
}

/// YouTube 官方首页：登录页与登录解析的页面上下文都用它。
const youtubeHomeUrl = 'https://www.youtube.com/';

/// 登录/登录解析用的桌面 Chrome UA：WebView 默认 UA 会被
/// Google 登录判定为嵌入式浏览器而拒绝登录，必须用桌面
/// Chrome UA 打开官方页面（与元宝登录同一做法）。
const youtubeDesktopUa = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
    'AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/131.0.0.0 Safari/537.36';

/// Android 登录页 Firefox UA（桌面 Chrome UA 实测被 Google
/// 拦）：与所有带第三方 OAuth 的平台共用同一常量，见
/// web_login_ua.dart。只用于 Android 可见登录页；隐藏解析
/// 与 Windows 仍用桌面 Chrome UA。
const youtubeAndroidLoginUa = androidWebLoginUa;

/// 登录解析依次尝试的客户端：TVHTML5/MWEB 对登录会话的
/// 接受度最好，VISIONOS 垫底（地址规则最宽容）。复用
/// 游客客户端配置（clientName/id/version/UA/字段）。
const youtubeAuthClientNames = ['TVHTML5', 'MWEB', 'VISIONOS'];

/// 是否值得借登录态重试（纯函数）：开关开启，且游客失败
/// 里有机器人检查或要求登录。真权限问题（会员/私密/已
/// 删除等 unavailable）与无合成流（noMuxed）借登录态也
/// 变不了，不重试、不打扰用户会话。
bool shouldTryYoutubeAuth(
        Iterable<YoutubeFailureKind?> kinds, bool loginEnabled) =>
    loginEnabled &&
    kinds.any((k) =>
        k == YoutubeFailureKind.botCheck ||
        k == YoutubeFailureKind.loginRequired);

/// 登录解析的客户端配置（按 youtubeAuthClientNames 顺序，
/// 纯函数）：从游客配置表里按名取，配置缺失时跳过该家。
List<YoutubeClientProfile> youtubeAuthProfiles() => [
      for (final name in youtubeAuthClientNames)
        for (final p in youtubeClientProfiles)
          if (p.clientName == name) p,
    ];

/// 登录解析的页面内 JS（纯函数，可单测）：在 youtube.com
/// 页面上下文里以用户自己的登录会话依次 POST Innertube
/// player（credentials:'include'，Cookie 由 WebView 会话
/// 自动携带）。请求体与游客路线同一形状
/// （buildYoutubePlayerRequest，不带 visitorData——登录
/// 会话不需要游客身份）；头带 X-Youtube-Client-Name/
/// Version 与 X-Goog-AuthUser: 0。SAPISID/__Secure-3PAPISID
/// 在页面内可读时，页面内算 SAPISIDHASH 作 Authorization
/// （YouTube 网页端自己的做法），Cookie 值本身绝不回传
/// Dart、绝不落盘、绝不进日志/诊断。响应只回传 Dart 需要
/// 的 playabilityStatus/videoDetails/streamingData 三段
/// 文本，逐客户端一条，Dart 侧 jsonDecode 后走同一套
/// tryParseYoutubePlayerResponse 判定成败。回传同时带
/// 页面 ytcfg 的 LOGGED_IN 布尔（取不到为 null）：明确
/// 未登录时直接回传、不再发 player 请求，Dart 侧据此
/// 清除失效的登录标记（会话过期/当初误点登录完成），
/// 与地区平台登录标记撞墙自清同一原则；取不到（null）
/// 不清标记，避免页面形态变化误清有效登录。
String buildYoutubeAuthJs(String videoId) {
  final attempts = [
    for (final profile in youtubeAuthProfiles())
      {
        'client': profile.clientName,
        'clientId': profile.clientId,
        'clientVersion': profile.clientVersion,
        'body': buildYoutubePlayerRequest(profile, videoId, null).body,
      },
  ];
  return '''
(async function(){
var attempts=${jsonEncode(attempts)};
function cookieVal(name){var parts=document.cookie.split(';');
for(var i=0;i<parts.length;i++){var kv=parts[i].trim();
var eq=kv.indexOf('=');if(eq>0&&kv.slice(0,eq)===name)return kv.slice(eq+1);}
return '';}
async function authHeader(){
var sapisid=cookieVal('SAPISID')||cookieVal('__Secure-3PAPISID');
if(!sapisid||!window.crypto||!crypto.subtle)return '';
var ts=Math.floor(Date.now()/1000);
var data=new TextEncoder().encode(ts+' '+sapisid+' https://www.youtube.com');
var buf=await crypto.subtle.digest('SHA-1',data);
var hex=Array.from(new Uint8Array(buf)).map(function(b){
return b.toString(16).padStart(2,'0');}).join('');
return 'SAPISIDHASH '+ts+'_'+hex;}
var loggedIn=null;
try{if(window.ytcfg&&ytcfg.get){var lv=ytcfg.get('LOGGED_IN');
if(typeof lv==='boolean')loggedIn=lv;}}catch(e){}
if(loggedIn===false)return JSON.stringify({loggedIn:false,out:[]});
var authorization='';
try{authorization=await authHeader();}catch(e){}
var out=[];
for(var i=0;i<attempts.length;i++){
var a=attempts[i];
try{
var headers={'Content-Type':'application/json',
'X-Youtube-Client-Name':a.clientId,
'X-Youtube-Client-Version':a.clientVersion,
'X-Goog-AuthUser':'0'};
if(authorization)headers['Authorization']=authorization;
var res=await fetch('/youtubei/v1/player?prettyPrint=false',
{method:'POST',credentials:'include',headers:headers,
body:JSON.stringify(a.body)});
var text=await res.text();
var body=text;
try{var j=JSON.parse(text);
body=JSON.stringify({playabilityStatus:j.playabilityStatus,
videoDetails:j.videoDetails,streamingData:j.streamingData});}catch(e){}
out.push({client:a.client,http:res.status,body:body});
}catch(e){out.push({client:a.client,http:0,body:'',
error:String(e&&e.message?e.message:e)});}
}
return JSON.stringify({loggedIn:loggedIn,out:out});
})()
''';
}

/// 解析登录解析 JS 的回传文本（纯函数）：逐客户端的响应
/// 文本列表；格式不对返回空列表，调用方按失败处理。
/// 兼容旧形态（裸数组）与新形态（{loggedIn, out}）。
List<({String client, String body})> parseYoutubeAuthResults(String text) {
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } catch (_) {
    return const [];
  }
  final list = decoded is List
      ? decoded
      : (decoded is Map && decoded['out'] is List
          ? decoded['out'] as List
          : const []);
  return [
    for (final e in list)
      if (e is Map && e['client'] is String && e['body'] is String)
        (client: e['client'] as String, body: e['body'] as String),
  ];
}

/// 登录解析回传里的页面登录态（纯函数）：true=页面明确
/// 已登录，false=明确未登录（会话已失效），null=取不到/
/// 格式不对（不清标记）。只有 false 才触发标记自清。
bool? parseYoutubeAuthLoggedIn(String text) {
  try {
    final decoded = jsonDecode(text);
    if (decoded is Map && decoded['loggedIn'] is bool) {
      return decoded['loggedIn'] as bool;
    }
  } catch (_) {}
  return null;
}

/// 借 WebView 登录会话重试解析（游客被机器人检查/要求
/// 登录时调用）：隐藏 WebView 打开 youtube.com 首页，
/// 页面内 JS 以用户自己的会话依次试 TVHTML5/MWEB/
/// VISIONOS，Dart 侧逐条 tryParse，首个成功即返回。
/// 总时限约 25 秒封顶。任何失败都只记诊断 note（客户端
/// 名 + 失败分类，绝不含 Cookie），返回 stream=null
/// 由调用方抛回游客原始错误并注明登录解析也未成功。
Future<({YoutubeStream? stream, List<String> notes, bool sessionExpired})>
    _tryYoutubeAuthResolve(
    String videoId,
    {int? maxHeight}) async {
  final notes = <String>[];
  final String text;
  try {
    text = await evalWebPage(
      youtubeHomeUrl,
      youtubeDesktopUa,
      buildYoutubeAuthJs(videoId),
      const Duration(seconds: 25),
    );
  } catch (_) {
    // 页面打不开/超时/WebView2 缺失：不把桥的原始错误
    // （可能含页面细节）带进诊断，只记类别。
    notes.add('auth=webview error');
    return (stream: null, notes: notes, sessionExpired: false);
  }
  for (final r in parseYoutubeAuthResults(text)) {
    final profile =
        youtubeClientProfiles.where((p) => p.clientName == r.client).firstOrNull;
    if (profile == null) continue;
    final YoutubeParseOutcome outcome;
    try {
      final decoded = jsonDecode(r.body);
      if (decoded is! Map<String, dynamic>) {
        notes.add('auth ${r.client}: malformed');
        continue;
      }
      outcome = tryParseYoutubePlayerResponse(decoded,
          userAgent: profile.userAgent,
          clientName: r.client,
          maxHeight: maxHeight);
    } catch (_) {
      notes.add('auth ${r.client}: malformed');
      continue;
    }
    final stream = outcome.stream;
    if (stream != null) {
      notes.add('auth=webview client=${r.client} '
          '${stream.isPair ? 'pair' : stream.isHlsManifest ? 'hls' : 'muxed'} '
          '${stream.height}p');
      return (stream: stream, notes: notes, sessionExpired: false);
    }
    notes.add('auth ${r.client}: ${outcome.failureKind?.name}');
  }
  // 页面明确未登录：会话已失效（过期/被退出/当初误点
  // 登录完成），调用方清除登录标记并引导重新登录，不让
  // 假标记让每次解析都白等一轮登录重试、设置页还误报
  // 已登录。取不到登录态（null）不清，宁可多试一次。
  final sessionExpired = parseYoutubeAuthLoggedIn(text) == false;
  if (sessionExpired) notes.add('auth=webview logged-out');
  if (notes.isEmpty) notes.add('auth=webview no-result');
  return (stream: null, notes: notes, sessionExpired: sessionExpired);
}

/// Innertube player 接口的薄封装：游客身份，不带 API key、
/// 不带任何登录态。
class _YoutubeApi {
  String? _visitorData;
  bool get hasVisitorData => _visitorData != null;

  // visitorData 进程内缓存 30 分钟：每次解析都先拉一遍
  // 首页既慢又增加被机器人检查盯上的概率。失败也缓存
  // （短 TTL 内不再重试拉首页），到期自动重取。
  static String? _cachedVisitorData;
  static DateTime? _visitorCachedAt;
  static const _visitorTtl = Duration(minutes: 30);

  Future<String?> _fetchVisitorData(String userAgent) async {
    final cachedAt = _visitorCachedAt;
    if (cachedAt != null &&
        DateTime.now().difference(cachedAt) < _visitorTtl) {
      _visitorData = _cachedVisitorData;
      return _visitorData;
    }
    try {
      final res = await http.get(Uri.parse('https://www.youtube.com/'),
          headers: {'User-Agent': userAgent}).timeout(
          const Duration(seconds: 6));
      if (res.statusCode == 200) {
        _visitorData = extractVisitorData(res.body);
      }
    } catch (_) {
      // 拿不到就无 visitorData 继续，不拖垮解析
    }
    _cachedVisitorData = _visitorData;
    _visitorCachedAt = DateTime.now();
    return _visitorData;
  }
  /// 清掉缓存的 visitorData 并重新拉一份（机器人检查时
  /// 调用一次）：旧 visitorData 可能已被标记，换新游客
  /// 身份同客户端重试；仍失败由调用方熔断/转交。
  Future<void> refreshVisitorData(String userAgent) async {
    _cachedVisitorData = null;
    _visitorCachedAt = null;
    _visitorData = null;
    await _fetchVisitorData(userAgent);
  }

  static const String _playerUrl =
      'https://www.youtube.com/youtubei/v1/player?prettyPrint=false';

  static const _webContext = {
    'client': {
      'clientName': 'WEB',
      'clientVersion': '2.20250219.01.00',
      'hl': 'en',
      'gl': 'US',
    }
  };

  /// 频道主页地址 → channelId（UC…）：/channel/UC… 直取，
  /// 其余走 Innertube resolve_url（legacy vanity 跟随
  /// urlEndpoint 再 resolve，最多 3 跳）。失败返回 null，
  /// 调用方如实提示不猜身份。
  Future<String?> resolveChannelId(String channelBaseUrl) async {
    final direct = RegExp(r'/channel/(UC[A-Za-z0-9_-]{22})')
        .firstMatch(channelBaseUrl)
        ?.group(1);
    if (direct != null) return direct;
    var target = channelBaseUrl;
    for (var hop = 0; hop < 3; hop++) {
      try {
        final res = await http
            .post(
              Uri.parse(
                  'https://www.youtube.com/youtubei/v1/navigation/resolve_url?prettyPrint=false'),
              headers: const {
                'Content-Type': 'application/json',
                'User-Agent':
                    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
              },
              body: jsonEncode({'context': _webContext, 'url': target}),
            )
            .timeout(const Duration(seconds: 8));
        if (res.statusCode != 200) return null;
        final decoded = jsonDecode(res.body);
        if (decoded is! Map<String, dynamic>) return null;
        final parsed = parseYoutubeResolveUrlResponse(decoded);
        if (parsed.channelId != null) return parsed.channelId;
        final redirect = parsed.redirectUrl;
        if (redirect == null || redirect.isEmpty) return null;
        target = redirect.replaceFirst(RegExp(r'/live/?$'), '');
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  /// 频道 browse（streams 页签参数）取正在直播条目候选；
  /// ok=false 表示请求失败（与「成功但无直播」区分，
  /// 后者才能如实报未直播）。
  Future<({List<String> ids, bool ok})> browseLiveCandidateIds(
      String channelId) async {
    try {
      final visitorData =
          await _fetchVisitorData(youtubeClientProfiles.first.userAgent);
      final res = await http
          .post(
            Uri.parse(
                'https://www.youtube.com/youtubei/v1/browse?prettyPrint=false'),
            headers: {
              'Content-Type': 'application/json',
              'User-Agent':
                  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
              if (visitorData != null) 'X-Goog-Visitor-Id': visitorData,
            },
            body: jsonEncode({
              'context': {
                'client': {
                  'clientName': 'WEB',
                  'clientVersion': '2.20250219.01.00',
                  'hl': 'en',
                  'gl': 'US',
                  if (visitorData != null) 'visitorData': visitorData,
                }
              },
              'browseId': channelId,
              // streams 页签参数（yt-dlp 同款）；服务端忽略时
              // 回频道首页，直播条目仍在前列，校验兜底。
              'params': 'EgZzdHJlYW1z8gYECgJ6AA==',
            }),
          )
          .timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) return (ids: const <String>[], ok: false);
      final decoded = jsonDecode(res.body);
      return (ids: parseYoutubeBrowseLiveCandidateIds(decoded), ok: true);
    } catch (_) {
      return (ids: const <String>[], ok: false);
    }
  }

  Future<Map<String, dynamic>> player(
      String videoId, YoutubeClientProfile client,
      {Duration timeout = const Duration(seconds: 12)}) async {
    final visitorData = await _fetchVisitorData(client.userAgent);
    final req = buildYoutubePlayerRequest(client, videoId, visitorData);
    final http.Response res;
    try {
      res = await http
          .post(
            Uri.parse(_playerUrl),
            headers: req.headers,
            body: jsonEncode(req.body),
          )
          .timeout(timeout);
    } catch (e) {
      throw StreamSourceException(
        S.tr('连不上 YouTube 接口（{client}）：{e}。请检查网络（海外站点常需代理）。',
            {'client': client.clientName, 'e': '$e'}),
      );
    }
    if (res.statusCode != 200) {
      throw StreamSourceException(
        S.tr('YouTube 接口请求失败（{client}）：HTTP {c}。',
            {'client': client.clientName, 'c': '${res.statusCode}'}),
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(res.body);
    } catch (_) {
      throw StreamSourceException(
          S.tr('YouTube 接口返回了无法识别的数据（{client}），解析停止。',
              {'client': client.clientName}));
    }
    if (decoded is! Map<String, dynamic>) {
      throw StreamSourceException(S.tr('YouTube 接口没有返回播放信息，解析停止。'));
    }
    return decoded;
  }
}
