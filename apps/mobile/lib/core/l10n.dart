import 'dart:io';

import 'package:flutter/foundation.dart';
import 'app_data.dart';

/// 轻量多语言：中文原文作 key，英文环境查表翻译。
///
/// 为什么不用 gen-l10n：全 App 200+ 条文案，中文原文即是天然唯一的 key，
/// 零命名成本、core 层无 BuildContext 也能用（S.tr 是静态调用）。
/// 新增语言只需加一张 Map。
class S {
  S._();

  /// 当前语言：'zh' 或 'en'。关于页可切换，启动时按系统语言初始化。
  static String lang = 'zh';

  /// 语言变化通知：MaterialApp 监听它触发整树重建。
  static final ValueNotifier<String> langNotifier = ValueNotifier<String>('zh');

  /// 已支持的语言：中文（原文）+ 下表中的每种语言。
  /// 新增语言只需在 [_tables] 注册一张词表，UI 选择器随后跟上。
  static List<String> get supportedLangs => ['zh', ..._tables.keys];

  /// 切换语言并通知重建，同时把选择存到本地（重启后保留）。
  static void setLang(String value) {
    if (value != 'zh' && !_tables.containsKey(value)) return;
    lang = value;
    langNotifier.value = value;
    _persistLang(value);
  }

  static Future<void> _persistLang(String value) async {
    try {
      final dir = await AppData.documents();
      await File('${dir.path}${Platform.pathSeparator}.sb_lang')
          .writeAsString(value);
    } catch (_) {}
  }

  /// 启动时恢复用户上次手动选的语言（没有记录则保持系统语言推断）。
  static Future<void> loadPersistedLang() async {
    try {
      final dir = await AppData.documents();
      final f = File('${dir.path}${Platform.pathSeparator}.sb_lang');
      if (!f.existsSync()) return;
      final v = f.readAsStringSync().trim();
      if (v == 'zh' || _tables.containsKey(v)) {
        lang = v;
        langNotifier.value = v;
      }
    } catch (_) {}
  }

  /// 英文词条表：key 是中文原文，value 是英文。
  /// 未收录的 key 会原样返回中文（graceful fallback）。
  static const Map<String, String> _en = {
    // —— 通用 ——
    '取消': 'Cancel',
    '确定': 'OK',
    '明白了': 'Got it',
    '关闭': 'Close',
    '返回': 'Back',
    '分享': 'Share',
    '全屏': 'Fullscreen',
    '红果短剧是广告模式闭源平台，剧集只在官方 App 内播放，本软件不解析。请在红果 App 内观看；自己录制/导出的文件可贴直链播放。': 'Hongguo is a closed ad-funded platform; episodes only play in its official app and are not parsed here. Watch in the Hongguo app; your own recorded/exported files can be pasted as direct links.',
    '截图': 'Screenshot',
    '录像': 'Record',
    '录屏': 'Record',
    '停止': 'Stop',
    '播放': 'Play',
    '暂停': 'Pause',
    '保存': 'Save',
    '错误': 'Error',
    '成功': 'Success',
    '关于': 'About',
    '检测到 portable.txt，但程序目录不可写，数据已回退到系统目录。请把程序移到可写文件夹（如桌面/文档）再运行。':
        'portable.txt found, but the app folder is not writable, so data fell back to the system folder. Move the app to a writable folder (e.g. Desktop/Documents) and run it again.',
    '设置': 'Settings',
    // —— v0.22 界面改版 ——
    '外观': 'Appearance',
    '浅色': 'Light',
    '深色': 'Dark',
    '切换外观': 'Toggle appearance',
    '更多': 'More',
    '收起': 'Less',
    '展开全部': 'Show all',
    '文案': 'Caption',
    '可选': 'Optional',
    '已保存到相册': 'Saved to album',
    '解析': 'Parse',
    '粘贴': 'Paste',
    '下载': 'Download',
    '电视画面，一键到手机': 'Your TV screen, one tap to your phone',
    '零安装抓大屏 · 源流解析 · OBS 交付': 'Zero-install capture · Stream parsing · OBS handoff',
    'OBS 交付优先': 'OBS handoff first',
    '交付 OBS（推荐）': 'Send to OBS (recommended)',
    '选一个频道播放，点捕获条「OBS」→「交付 OBS」复制固定地址 {u}，OBS 媒体源填一次即可':
        'Play a channel, tap OBS in the capture bar, then Send to OBS, to copy the fixed address {u}; enter it once as an OBS media source',
    '播单推流（官方 RTMP）': 'Playlist push (official RTMP)',
    '无人直播，推到自己直播间的推流地址':
        'Unattended live to your own stream key',
    '交付中': 'Live to OBS',
    '这个频道还没有可交付的源，先播放再点 OBS':
        'This channel has no source to hand off yet — play it first, then tap OBS',
    'OBS 交付已切换到「{name}」，地址不变，已复制':
        'OBS handoff switched to "{name}"; address unchanged, copied',
    'OBS 地址已复制：{u}': 'OBS address copied: {u}',
    '固定端口被旧的交付占用，已改用 {u}（已复制），OBS 里填这个地址':
        'Fixed port is held by an earlier handoff; using {u} instead (copied) — enter this in OBS',
    '固定端口 {p} 被占用，已改用 {u}（已复制），OBS 里填这个地址':
        'Fixed port {p} is taken; using {u} instead (copied) — enter this in OBS',
    'OBS 地址已复制：{u}，在 OBS 添加媒体源粘贴即可，之后换频道不用改':
        'OBS address copied: {u}. Paste it into an OBS media source once; switching channels needs no change',
    '本地中继启动失败：{e}': 'Local relay failed to start: {e}',
    '已停止 OBS 交付': 'OBS handoff stopped',
    '当前源': 'current source',
    'OBS 交付中：{name} · {u}': 'Sending to OBS: {name} · {u}',
    '（固定端口被占用）': ' (fixed port taken)',
    '复制地址': 'Copy address',
    '停止交付': 'Stop',
    '交付 OBS（交付中）': 'Send to OBS (live)',
    '点按换源到当前频道并复制地址，OBS 地址不变':
        'Tap to switch the source to this channel and copy the address; the OBS address stays the same',
    '本地中继固定地址 {u}，点按复制，OBS 媒体源填一次即可':
        'Local relay at the fixed address {u}; tap to copy and enter it once as an OBS media source',
    '停止本地中继，OBS 画面随即中断':
        'Stops the local relay; the OBS picture ends right away',
    '官方平台推流（自己的直播间）': 'Push to an official platform (your own live room)',
    '抓大屏': 'Capture TV',
    '截图 · 录像': 'Screenshot · Record',
    '源流解析': 'Parse streams',
    '贴链接即播': 'Paste a link, play it',
    '播单推流': 'Playlist push',
    '无人直播': 'Unattended live',
    '磁力': 'Magnet',
    '边下边播': 'Stream while downloading',
    '磁力任务': 'Magnet tasks',
    '界面改版与磁力入口': 'New interface & magnet entry',
    '全 App 换中性双主题（浅色默认、深色可选、跟随系统），首页四宫格（抓大屏/源流解析/播单推流/磁力），源流页地址栏单行化、动作格永不换行、频道列表同屏；分享面板预览为主角，平台按语言排序（微信/朋友圈分开），品牌只剩一行小字；磁力任务中心入口上线（功能即将推出，需自建服务器）。':
        'Neutral light/dark themes (light by default, follow system optional), four-tile home (Capture / Parse / Playlist push / Magnet), compact stream page with single-line address bar, never-wrapping action tiles and same-screen channel list; share sheet puts the preview first with language-ordered platforms (WeChat and Moments separate) and only a small brand line; magnet task center entry added (coming soon, needs your own server).',
    '完成': 'Done',
    '稍后': 'Later',
    '重试': 'Retry',
    '未知错误': 'Unknown error',
    '应用目录': 'App folder',
    '相册 ScreenBridge': 'ScreenBridge album',
    '查看图片': 'View image',
    '分辨率': 'Resolution',
    '型号': 'Model',
    '安卓': 'Android',

    // —— 免责声明 ——
    '免责声明': 'Disclaimer',
    '使用声明': 'Terms of use',
    '仅供学习研究': 'For learning and research only',
    '我已了解并同意': 'I understand and agree',
    '使用边界': 'Limitations',
    '仅供学习研究与自有版权、已获授权的内容使用。不破解、不绕过加密或版权保护，不用于侵犯他人隐私。':
        'For study and for content you own or are authorized to save. No cracking, no bypassing encryption or copyright protection, no invading privacy.',
    '本工具仅供个人学习研究使用。\n\n· 仅用于你拥有版权或已获得授权的内容；\n· 请遵守当地法律法规与平台服务条款；\n· 不得用于侵犯他人隐私、盗录或传播受保护内容；\n· 受 DRM / HDCP 保护的内容系统层面无法截取，本工具不会也不能绕过；\n· 使用 ADB 调试会赋予本机较高权限，用完请关闭电视的无线调试。\n\n点击「我已了解并同意」表示你已阅读并接受以上约定。':
        'This tool is for personal study only.\n\n· Only for content you own or are authorized to save;\n· Follow local laws and platform terms;\n· No invading privacy, pirating, or distributing protected content;\n· DRM/HDCP-protected content cannot be captured at the system level; this tool will not and cannot bypass it;\n· ADB debugging grants high privileges—turn off TV wireless debugging when done.\n\nTapping "I understand and agree" means you accept the above.',

    // —— 首页 ——
    'ScreenBridge': 'ScreenBridge',
    '截图 / 录屏': 'Capture / Record',
    '连电视，抓当前画面': 'Connect TV, capture current screen',
    '源流录制': 'Stream capture',
    '贴 M3U 地址，录原画': 'Paste M3U link, record original stream',
    '源流解析·播放': 'Parse & play streams',
    '贴链接或 M3U，解析播放': 'Paste a link or M3U to parse and play',
    '自建配置': 'Self-host setup',
    '未配置，点此看自建引导': 'Not configured — tap for the self-host guide',
    '正在检查连接…': 'Checking connection…',
    '已连接 · {u}': 'Connected · {u}',
    '连不上 · {u}': 'Unreachable · {u}',
    '重新检查': 'Re-check',
    '设备连接指南': 'Device connection guide',
    '重新扫描': 'Rescan',
    '配对新设备': 'Pair new device',
    '手动连接': 'Manual connect',
    '快速连接': 'Quick connect',
    '正在搜索电视': 'Searching for TV',
    '没有找到设备': 'No devices found',
    '搜索不到？': 'Cannot find it?',
    '想把大屏画面存下来？': 'Want to save what\'s on your big screen?',
    '在电视上打开「无线调试」，然后点下方按钮扫描': 'Enable "Wireless debugging" on the TV, then tap Scan below',
    '开始搜索': 'Start scanning',
    '正在搜索电视，连上后即可截图/录屏': 'Searching for TV; connect to start capturing',
    '正在搜索无线调试设备…': 'Searching for wireless debugging devices…',
    '搜索中…': 'Scanning…',
    '搜索中…（{s}）': 'Scanning… ({s})',
    '没有发现设备。\n\n请确认：\n1. 电视已开启「无线调试」\n2. 手机与电视连在同一个 Wi-Fi\n3. 路由器未开启 AP 隔离\n\n仍搜不到可点右下角手动连接。':
        'No devices found.\n\nCheck:\n1. TV "Wireless debugging" is on\n2. Phone and TV on the same Wi-Fi\n3. Router AP isolation is off\n\nIf still not found, tap Manual connect at bottom right.',
    '点下方设备列表进入电视截图/录屏': 'Tap a device below to capture from TV',
    '点下方「快速连接」进入电视截图/录屏': 'Tap "Quick connect" below to capture from TV',
    '输入电视上的配对码': 'Enter the pairing code shown on TV',
    '6 位配对码': '6-digit pairing code',
    '电视屏幕「无线调试」页面显示的 6 位数字。\n地址：{ep}':
        'The 6-digit code shown on the TV\'s "Wireless debugging" page.\nAddress: {ep}',
    '请填写 IP、配对端口和 6 位配对码': 'Enter the IP, pairing port and 6-digit code',
    '配对': 'Pair',
    'IP 地址': 'IP address',
    '配对端口': 'Pairing port',
    'IP[:端口]': 'IP[:port]',
    '正在配对…': 'Pairing…',
    '配对失败：{e}': 'Pairing failed: {e}',
    '已配对过的设备': 'Previously paired devices',
    '待配对': 'Not paired',
    '可直接连接': 'Ready to connect',
    '忘记此设备': 'Forget this device',
    '快速连接 · {name}': 'Quick connect · {name}',

    // —— 设备页 ——
    '录屏环境诊断': 'Recording diagnostics',
    '录屏诊断': 'Record diagnostic',
    '正在读取电视端录屏环境…': 'Reading TV recording environment…',
    '无诊断信息': 'No diagnostic info',
    '已连接 {model}': 'Connected to {model}',
    '连接失败：{e}': 'Connection failed: {e}',
    '已保存 · {kb} KB（已加默认水印）': 'Saved · {kb} KB (watermark added)',
    '截图中…': 'Capturing…',
    '截图失败：{e}': 'Capture failed: {e}',
    '录制中 · 最长 {n} 秒': 'Recording · max {n} s',
    '停止 {t}': 'Stop {t}',
    '已保存到{saved} · {sec} 秒 · {mb} MB{thumbs}': 'Saved to {saved} · {sec}s · {mb} MB{thumbs}',
    '（无缩略图，点全屏可播放）': '(No thumbnail; tap Fullscreen to play)',
    '录像已保存到相册 ScreenBridge': 'Recording saved to ScreenBridge album',
    '录像已保存，点右下「全屏」用系统播放器观看': 'Recording saved; tap Fullscreen (bottom right) to play',
    '相册不支持 .ts，已保存到应用目录': 'Album rejected .ts; saved to app folder',
    '保存录像失败：{e}': 'Failed to save recording: {e}',
    '录制中请先停止': 'Stop recording first',
    '看设备连接指南': 'View connection guide',
    '画面接近纯色，可能是受 DRM 保护的内容（软件无法截取）':
        'Nearly solid color—may be DRM-protected content (cannot be captured)',

    // —— 源流页 ——
    '源流播放 · 截图 / 录像': 'Stream playback · Capture / Record',
    '你的 M3U 地址': 'Your M3U URL',
    '解析频道': 'Parse channels',
    '读取中…': 'Loading…',
    '正在读取播放列表…': 'Reading playlist…',
    '怎么拿地址': 'How to get the URL',
    '流媒体平台': 'Streaming platform',
    '流媒体': 'Streaming',
    '网盘': 'Cloud drive',
    '平台直链': 'Platform link',
    '网盘直链': 'Cloud link',
    '粘贴平台提供的 m3u8 / mp4 直链': 'Paste an m3u8 / mp4 direct link from the platform',
    '粘贴网盘里拿到的 m3u8 / mp4 直链': 'Paste an m3u8 / mp4 direct link from your cloud drive',
    '{src} 地址': '{src} URL',
    '返回播放': 'Back to playback',
    '分享截图': 'Share screenshot',
    '分享录像': 'Share recording',
    '已暂停': 'Paused',
    '点下方频道，画面会在这里播放': 'Tap a channel below, video plays here',
    '截图已保存 · 点分享发送': 'Screenshot saved · tap Share to send',
    '录像已保存 · 点分享发送': 'Recording saved · tap Share to send',
    '填入地址并点「解析频道」，\n频道会显示在这里。':
        'Enter a URL and tap "Parse channels",\nchannels appear here.',
    '点一下播放，再用画面里的按钮控制': 'Tap to play, then use controls on the video',
    '上一页': 'Previous',
    '下一页': 'Next',
    '正在截取当前画面…': 'Capturing current frame…',
    '这一帧还没准备好，稍等一秒再试': 'Frame not ready, try again in a second',
    '截图（含浅水印）已存到相册 ScreenBridge':
        'Screenshot (with watermark) saved to ScreenBridge album',
    '先点一个频道，等画面播出来再截图': 'Tap a channel and wait for video before capturing',
    '先点一个频道': 'Tap a channel first',
    '正在播放': 'Now playing',
    '正在连接': 'Connecting to',
    '正在连接「{name}」…': 'Connecting to "{name}"…',
    '正在播放「{name}」— 用画面下方按钮暂停 / 截图 / 录像':
        'Now playing "{name}" — use the controls on the video',
    '播放失败：{e}（地址失效或格式不支持时会出现）':
        'Playback failed: {e} (expired URL or unsupported format)',
    '播放控制失败：{e}': 'Playback control failed: {e}',
    '清空地址': 'Clear address',
    '首选地址播放失败，正在自动改播备选地址…':
        'Primary URL failed, switching to the backup URL…',
    'HLS 清单播放失败，正在改用合流配对重试…':
        'HLS manifest failed to play, retrying with the merged A/V pair…',
    '这是直播流，没有完整文件可下载；点「录像」可保存正在播的内容':
        'This is a live stream with no complete file to download; use Record to save what is playing',
    '下载已取消': 'Download cancelled',
    '声音轨加载失败，正在改走直连重试…':
        'Audio track failed to load, retrying with a direct connection…',
    '直播清单可能已过期，正在重新解析…':
        'Live manifest may have expired; resolving again…',
    '播放地址可能已过期，正在重新解析…':
        'Playback URL may have expired, resolving again…',
    '播放失败：{kind}{stage}（{type}，{host}）。诊断：{raw}':
        'Playback failed: {kind}{stage} ({type}, {host}). Diagnostics: {raw}',
    '证书校验失败，正在仅对本次播放跳过证书校验重试…':
        'Certificate check failed; retrying this playback only without certificate verification…',
    '播放失败，正在自动修复重试（第 {n}/3 次：{a}）…':
        'Playback failed, auto-repair retry ({n}/3: {a})…',
    '放行清单跨主机地址': 'allow cross-host playlist URLs',
    '按 HLS 清单打开': 'open as HLS playlist',
    '清除清单格式强制': 'clear forced playlist format',
    '关闭磁盘缓存': 'disable disk cache',
    '关闭硬件解码改软解': 'disable hardware decoding (software decode)',
    '修正播放选项': 'fix playback options',
    '探针发现播放地址返回的是错误页（{s}），地址可能已过期，失败将自动重新解析。':
        'Probe found the playback URL returns an error page ({s}); it may have expired and will be re-resolved on failure.',
    '（含跳过证书校验重试仍失败）':
        ' (still failed after retrying without certificate verification)',
    '（已带内置 CA 证书包仍失败）':
        ' (still failed with the bundled CA certificates)',
    '服务器拒绝了播放请求（403，地址可能已过期或防盗链拦截）':
        'Server refused playback (403, URL may have expired or hotlink protection)',
    '播放地址不存在（404，内容可能已删除或地址已失效）':
        'Playback URL not found (404, content may be deleted or URL expired)',
    '连不上播放服务器（网络问题或地址已失效）':
        'Cannot reach playback server (network issue or expired URL)',
    '播放服务器证书校验失败': 'Playback server certificate check failed',
    '播放器打不开这个地址（格式不支持或地址已失效）':
        'Player cannot open this URL (unsupported format or expired URL)',
    '播放器报错': 'Player error',
    '合流频道': 'merged A/V channel',
    '普通频道': 'channel',
    '共 {n} 个频道，点一个开始播放': '{n} channels, tap one to play',
    '共': 'Total',
    '个频道，点一个开始播放': 'channels, tap one to play',
    '没解析出频道，检查地址是否正确': 'No channels found, check the URL',
    '读取失败：{e}': 'Read failed: {e}',
    '正在录制「{name}」…': 'Recording "{name}"…',
    '录制完成，共 {kb} KB': 'Recording done, {kb} KB',
    '录制失败：{e}': 'Recording failed: {e}',
    '正在收尾…': 'Finalizing…',
    '{seg} 段 · {kb} KB': '{seg} segments · {kb} KB',
    '主视频': 'Main video',
    '只播你自己的流。已加密（AES-128）的流不支持。截图、录像仅用于你有权保存的内容。':
        'Only play your own streams. AES-128 encrypted streams unsupported. Capture/record only content you may save.',
    '请输入 http:// 或 https:// 开头的 M3U 地址': 'Enter an M3U URL starting with http:// or https://',
    '这不是可播放直链。请在平台自己的下载/导出功能里拿到 m3u8 或 mp4 地址再粘贴；分享页链接无法直接播放。':
        'Not a playable direct link. Get an m3u8 or mp4 URL from the platform\'s own download/export feature; share-page links cannot be played directly.',
    '这不是可播放直链。可在网盘里对文件获取 m3u8 / mp4 直链再粘贴；或在「设置 → 解析服务」里配置解析服务后，直接贴分享链接自动换直链。':
        'Not a playable direct link. Get an m3u8 / mp4 direct link from your cloud drive, or set up a Parser service in Settings and paste the share link directly.',

    // —— 关于页 ——
    '应用介绍': 'About this app',
    '发展历程': 'Changelog',
    '解析播放深度修复': 'Deep playback fixes',
    '多平台深度测试后统一修复：点播中途断流同位置自动恢复、连播不再误跳集；探针通而播放器打不开时本地中转拉取；B站长合集全集可选、Facebook 预览流识别；播放器进度条常驻、清晰度/硬软解/音轨字幕可切；多档平台默认最高清晰度；合流双轨下载合并为带声音文件（注册版）；最近播放恢复频道列表与断点、直链过期自动重解析；YouTube 机器人检查时刷新游客身份重试并给出可执行出路。':
        'Unified fixes after deep multi-platform testing: mid-stream interruptions recover in place, auto-next no longer skips episodes on premature EOF; local relay when the probe connects but the player cannot; full Bilibili collections, Facebook preview detection; always-visible seek bar, quality / hardware-decode / audio & subtitle track switching; highest quality tier by default; merged dual-track download to a file with sound (Pro); recent playback restores the channel list and position, expired links re-resolve automatically; YouTube bot checks refresh the guest identity once and report executable options.',
    '语言': 'Language',
    '语言 / Language': 'Language / 语言',
    '请输入 http:// 或 https:// 开头的地址': 'Enter an address starting with http:// or https://',
    '视频地址（自动识别）': 'Video URL (auto-detect)',
    '粘贴 M3U、m3u8、mp4 或网盘/平台直链': 'Paste M3U, m3u8, mp4, or a cloud/platform direct link',
    '会自动识别来源并给出取直链引导，点右上 ? 查看':
        'Source is detected automatically; tap ? for a guide to get the direct link',
    '中文': 'Chinese',
    '跟随系统': 'Follow system',
    '版本': 'Version',
    '版本 {v}': 'Version {v}',
    '开源地址：github.com/purecafe2020/screenbridge': 'Open source: github.com/purecafe2020/screenbridge',
    '把电视或大屏上的画面存下来。连上电视即可截图、录屏；有自己的直播源，也能直接录原画。电视端不用装任何应用。':
        'Save what\'s on your TV or big screen. Connect to capture screenshots or recordings; with your own stream you can record the original picture. Nothing to install on the TV.',
    '首个公开版': 'First public release',
    'ADB 无线连接电视、截图、录屏、自动更新；同批加入源流录制与 Windows 桌面端。':
        'ADB wireless TV connection, capture, recording, auto-update; stream capture and Windows desktop added.',
    '双端一起发': 'Both platforms',
    '免责声明、连接指南、默认水印与分享全屏；Windows 端支持独立配对。':
        'Disclaimer, connection guide, default watermark, share/fullscreen; Windows standalone pairing.',
    '修好自动更新': 'Auto-update fixed',
    '固定 Android 签名密钥，解决更新覆盖安装时的签名冲突。':
        'Pinned Android signing key to fix signature conflicts on update.',
    '安全第一': 'Security first',
    '密钥意外泄露后轮换签名；录像加缩略图预览与如实的保存提示。':
        'Rotated signing key after accidental leak; video thumbnails and honest save messages.',
    '更好用、更轻': 'Better and lighter',
    '源流录制提升为主入口；APK 改为 arm64 单架构，体积从约 51MB 降到 19MB。':
        'Stream capture promoted to main entry; arm64-only APK cut from ~51MB to 19MB.',
    '源流看得见': 'Stream made visible',
    '源流录制加常驻预览区，点频道即出画面，可截图、可录视频；新增关于页与发展历程。':
        'Stream capture got a live preview, tap channel to see video, capture/record; About page and changelog added.',
    '截图更稳': 'More reliable capture',
    '源流取帧改从最新分段抓取，避免直播旧分段过期取不到画面；截图设为主操作。':
        'Frame capture now uses newest segments to avoid expired live chunks; screenshot is the primary action.',
    '源流真正能播': 'Real playback',
    '源流内置开源播放器（libmpv），画面真正播放出来再决定截图或录像；播放/暂停/截图/录像集中到画面内，整页可滚动。':
        'Built-in open-source player (libmpv): watch real playback, then capture or record; all controls on the video, page scrolls.',

    // —— 连接指南 ——
    '先拿到你自己的 M3U 地址': 'First, get your own M3U URL',
    '1. 如果你用 TiviMate / Televizo': '1. If you use TiviMate / Televizo',
    '电视上：设置 → 播放列表 → 你的播放列表，里面那个 http:// 开头的链接就是。\n':
        'On TV: Settings → Playlist → your playlist, the http:// link inside is it.\n',
    '2. 如果是自己推的流': '2. If it\'s your own pushed stream',
    'OBS / 推流软件里配置的 rtmp 或 hls 地址。\n': 'The rtmp or hls URL configured in OBS / streaming software.\n',
    '安卓电视 / 电视盒子（通用）': 'Android TV / TV box (general)',
    '用遥控器打开「设置」→「关于本机 / 关于电视」连续点击「版本号」7 次，直到提示"开发者选项已开启"返回设置，找到「开发者选项」打开「USB 调试」和「无线调试」进入「无线调试」，记下屏幕上的 IP 和端口首次连接点「使用配对码配对设备」，把 6 位码填进本 App':
        'With remote: Settings → About → tap "Build number" 7× to enable Developer options. Then Developer options → enable USB debugging and Wireless debugging → open Wireless debugging, note the IP and port. First time, tap "Pair using pairing code" and enter the 6-digit code here.',
    '小米 / 红米电视': 'Xiaomi / Redmi TV',
    '设置 → 关于本机 → 连点「版本号」7 次部分机型还需要连点「 build 号」或「MIUI 版本」设置 → 更多设置 → 开发者选项打开「USB 调试」和「无线调试」若找不到无线调试，可先用 USB 线连电脑执行一次 adb tcpip 5555':
        'Settings → About → tap "Version" 7× (some models: "Build number" or "MIUI version"). Settings → More settings → Developer options → enable USB debugging and Wireless debugging. If Wireless debugging is missing, connect USB to a PC once and run adb tcpip 5555.',
    '华为智慧屏 / HarmonyOS 3、4': 'Huawei Vision / HarmonyOS 3, 4',
    '设置 → 关于 → 连点「版本号」7 次开启开发者模式开发者选项里打开「USB 调试」这类设备能直接运行本 App 的安卓安装包纯血鸿蒙 NEXT（5.0+）不支持 APK，本工具暂不可用':
        'Settings → About → tap "Version" 7× to enable Developer mode; enable USB debugging. These devices can run this app\'s APK. Pure HarmonyOS NEXT (5.0+) does not support APK—this tool is unavailable there.',
    '智能投影（极米 / 当贝 / 坚果等）': 'Smart projectors (XGIMI / Dangbei / JMGO, etc.)',
    '设置 → 关于 → 连点「版本号」7 次打开开发者选项里的「USB 调试」与「无线调试」记下无线调试页面的 IP 和端口投影端 App 操作较慢，配对码输入后稍等几秒':
        'Settings → About → tap "Version" 7×; enable USB debugging and Wireless debugging; note the IP and port. Projector UI is slow—wait a few seconds after entering the code.',
    'Windows 电脑作为控制端': 'Windows PC as controller',
    '大前提：控制端和被控端必须在同一个 Wi-Fi，路由器不能开「AP 隔离」。找不到设备时，用首页的「手动连接」直接填 IP 和端口。':
        'Prerequisite: controller and target must be on the same Wi-Fi, with router AP isolation off. If no device is found, use "Manual connect" on the home page with the IP and port.',
    '被控的电视/盒子仍按上面「安卓电视通用」的步骤开启无线调试电脑先安装 JDK 21（Kadb 需要），再解压 Windows 安装包运行 screenbridge_mobile.exe；首次会弹 SmartScreen，点「更多信息 → 仍要运行」首页点「配对连接」（链子图标），填电视显示的 IP、配对端口和 6 位码配对成功后点「手动连接」，填电视无线调试主页显示的连接端口电视重置或重新开启无线调试后，通常需要重新配对':
        'Enable wireless debugging on the TV/box as above. On PC install JDK 21 (needed by Kadb), extract the Windows package, run screenbridge_mobile.exe; first run shows SmartScreen—click "More info → Run anyway". Tap "Pair" (link icon), enter the TV\'s IP, pairing port and 6-digit code. After pairing, tap "Manual connect" with the connection port shown on the TV. After a TV reset or toggling wireless debugging, re-pairing is usually needed.',
    '电视上：开发者选项 → 无线调试 →「使用配对码配对设备」，会显示一对 IP、端口和 6 位码。\n\n填到下面完成配对后，再用「手动连接」填电视无线调试主页显示的连接端口。':
        'On TV: Developer options → Wireless debugging → "Pair using pairing code" shows an IP, port and 6-digit code.\n\nEnter them below to pair, then use "Manual connect" with the connection port shown on the TV.',

    // —— core 错误消息（技术诊断，en 也给出）——
    '桌面版暂不支持录屏': 'Screen recording is not supported on desktop',
    '桌面版暂不支持录屏，请用手机端': 'Screen recording is not supported on desktop; use the phone app',
    '桌面版暂不支持源流截图，请用手机端': 'Stream capture is not supported on desktop; use the phone app',
    '桌面版暂不支持自动发现，请点右下角「手动连接」输入电视 IP': 'Auto-discovery is unavailable on desktop; tap "Manual connect" to enter the TV IP',
    '桌面版更新请手动下载安装包': 'On desktop, download updates manually',
    '原生侧没有返回结果': 'No result returned from native side',
    'ADB 桥未加载（请确认在 Android 设备上运行）': 'ADB bridge not loaded (run on an Android device)',
    'Java 桥启动超时': 'Java bridge startup timed out',
    '桥未启动': 'Bridge not started',
    'ADB 操作超时（设备不在线或未授权？）': 'ADB operation timed out (device offline or unauthorized?)',
    '找不到 Java 21 或桥接层。请先运行 desktop/bridge/build-bridge.ps1，并确保 JDK 21 可通过 JAVA_HOME 找到。':
        'Java 21 or the bridge was not found. Run desktop/bridge/build-bridge.ps1 and make JDK 21 available via JAVA_HOME.',
    'Java 桥退出，退出码 ': 'Java bridge exited, code ',
    '桥返回了异常格式：': 'Bridge returned an unexpected format: ',
    '获取播放列表失败：HTTP ': 'Failed to fetch playlist: HTTP ',
    '下载分段失败：HTTP ': 'Failed to download segment: HTTP ',
    '读取播放列表失败：HTTP ': 'Failed to read playlist: HTTP ',
    '取画面失败：': 'Failed to get frame: ',
    '播放列表里没有可截取的分段': 'No capturable segment in playlist',
    '这个流是 AES-128 加密的，截图暂不支持': 'This stream is AES-128 encrypted; capture unsupported',
    '这个流不是 TS 分段，截图暂不支持': 'This stream is not TS segments; capture unsupported',
    '这个分段解不出画面，试前一个': 'Cannot decode this segment; trying the previous one',
    '这个播放列表里没有可用的视频流': 'No usable video stream in this playlist',
    '已经在录制中': 'Already recording',
    '发现新版本 ': 'New version available: ',
    '当前版本 ': 'Current version: ',
    '，是否更新？': ', update now?',
    '更新失败：': 'Update failed: ',
    '下载中…': 'Downloading…',
    '下载更新': 'Download update',
    '正在下载更新包': 'Downloading update package',
    '更新包已下载，请按提示完成安装': 'Update downloaded; follow the prompts to install',
    '设备未授权：请在电视上点「允许调试」': 'Device unauthorized: tap "Allow debugging" on the TV',
    '认证失败：配对码不正确或已过期': 'Auth failed: pairing code wrong or expired',
    '连接被拒绝：电视的无线调试是否开启？': 'Connection refused: is TV wireless debugging on?',
    '连接超时：请确保手机与电视在同一 Wi-Fi': 'Connection timed out: phone and TV must be on the same Wi-Fi',
    '连接被拒绝': 'Connection refused',
    '连接超时': 'Connection timed out',
    '未授权': 'Unauthorized',
    '配对码不正确或已过期': 'Pairing code wrong or expired',
    '已打开文件所在目录：{p}': 'Opened file folder: {p}',
    '文件位置：{p}': 'File location: {p}',
    '未在电视上点': 'Not tapped on TV',
    '点下方「截图」抓取电视当前画面': 'Tap "Screenshot" below to capture the TV screen',
    '输入电视 IP，端口留空默认 5555。\n\n注意：不要填「使用配对码配对设备」那个端口，\n那是配对用的，不能用来连接。':
        'Enter the TV IP; leave port blank for 5555.\n\nNote: do NOT use the port from "Pair using pairing code"—that is for pairing, not connecting.',
    '这个流是 AES-128 加密的，当前版本不支持': 'This stream is AES-128 encrypted; unsupported in this version',
    '这个流是 fMP4 分段，当前版本只能拼 TS，暂不支持': 'This stream uses fMP4 segments; this version only supports TS',
    '连接': 'Connect',
    '连接被拒绝：电视的无线调试是否已开启？': 'Connection refused: is TV wireless debugging on?',
    '连接超时：请确认手机与电视在同一 Wi-Fi': 'Connection timed out: check phone and TV are on the same Wi-Fi',
    '配对成功！现在点「手动连接」，填电视无线调试页的连接端口': 'Paired! Now tap "Manual connect" and enter the connection port shown on the TV',
    '配对成功，但未自动发现可连接端口，请手动输入 IP': 'Paired, but no connectable port found; enter the IP manually',
    '配对成功，正在查找可连接端口…': 'Paired, looking for a connectable port…',
    '配对码': 'Pairing code',
    '首次使用需要输入电视上的配对码': 'First use requires the pairing code shown on the TV',
    'Vimeo 请到视频库 → 三点菜单 → Video file links → Play the video → Copy Link，复制官方 m3u8/MP4 直链再粘贴（付费账号可用）。':
        'Vimeo: Library → three-dot menu → Video file links → Play the video → Copy Link; paste the official m3u8/MP4 direct link (paid plans).',
    '怎么拿到直链': 'How to get a direct link',
    'Vimeo（付费账号）': 'Vimeo (paid account)',
    '视频库 → 三点菜单 → Video file links → Play the video → Copy Link，复制官方 m3u8/MP4 直链。':
        'Library → three-dot menu → Video file links → Play the video → Copy Link; grab the official m3u8/MP4 link.',
    'Netflix / Disney+ 等': 'Netflix / Disney+, etc.',
    '官方不提供直链且条款禁止下载，本工具不支持。':
        'No official direct link and downloads are prohibited by their terms; not supported here.',
    '只播你有权保存的内容。': 'Only play content you have the right to save.',
    'Google Drive': 'Google Drive',
    '公开分享文件 → 取文件 ID → 拼成 drive.google.com/uc?export=download&id=ID。非官方规则，可能失效。':
        'Share publicly → get the file ID → build drive.google.com/uc?export=download&id=ID. Unofficial rule, may break.',
    'Dropbox': 'Dropbox',
    '分享链接末尾 dl=0 改成 dl=1，保留 rlkey。': 'Change dl=0 to dl=1 at the end of the share link; keep rlkey.',
    'OneDrive': 'OneDrive',
    '公开分享后取直链；改写规则未文档化、可能失效。':
        'Share publicly then get the direct link; rewrite rules are undocumented and may break.',
    '只取你有权保存的文件；分享页需先转成直链。':
        'Only take files you may save; share pages must first be converted to a direct link.',
    // —— 授权 / 商用边界 ——
    '商用许可已激活': 'Commercial license active',
    '个人免费版': 'Free personal edition',
    '个人学习研究免费使用；商用需授权':
        'Free for personal study and research; commercial use requires a license',
    '输入商用授权码': 'Enter commercial license key',
    '激活': 'Activate',
    '授权码无效或已过期': 'License key invalid or expired',
    '无法连接网络验证，请检查网络后重试':
        'Cannot reach the verification server. Check your connection and try again',
    '这个授权码的激活设备数已达上限（2 台）':
        'This license has reached its activation limit (2 devices)',
    '已绑定本机，卸载重装不影响；可在手机+平板共 2 台设备使用':
        'Bound to this device (survives reinstall); usable on 2 devices, e.g. phone + tablet',
    // —— 升级引导 / 更新 / 直链引导（此前遗漏的动态文案）——
    '流媒体平台与网盘解析属于注册版功能。个人免费版可正常使用直连截图/录屏与 M3U 源流。\n\n在「关于」页输入授权码即可解锁。':
        'Platform & cloud-drive parsing is a Pro feature. The free edition fully supports direct TV capture/recording and M3U streams.\n\nEnter a license key on the About page to unlock.',
    '发现新版本 {v}': 'New version {v} available',
    '当前版本 {v}，是否更新？': 'Current version {v}. Update now?',
    '更新失败：{e}': 'Update failed: {e}',
    '获取播放列表失败：HTTP {c}': 'Failed to fetch playlist: HTTP {c}',
    '下载分段失败：HTTP {c}': 'Failed to download segment: HTTP {c}',
    '取画面失败：{e}': 'Failed to capture frame: {e}',
    '读取播放列表失败：HTTP {c}': 'Failed to read playlist: HTTP {c}',
    '桌面端直连 {h}:{p} 成功': 'Desktop direct connection to {h}:{p} succeeded',
    '付款或激活遇到问题？': 'Payment or activation issue?',
    '客服邮箱已复制': 'Support email copied',
    // —— 解析服务（可选后端）/ 分发失败反馈 ——
    '未能直接打开 {ch}，可改从相册选图/视频、粘贴文案手动发布。':
        'Could not open {ch}. Pick the image/video from the album and paste the caption to publish manually.',
    '解析服务': 'Parser service',
    '解析服务（可选）': 'Parser service (optional)',
    '服务根地址': 'Service base URL',
    '兼容 /parser?url= 接口（如 netdisk-fast-download 及其兼容站点）。配置后，贴的分享链接会发送给该服务换取直链，请只填你信任的服务；留空则保持引导模式。':
        'Works with /parser?url= APIs (netdisk-fast-download and compatible sites). Pasted share links are sent to this service for a direct link—only use services you trust. Leave empty for guidance-only mode.',
    '已配置：{u}': 'Configured: {u}',
    '未配置：贴分享链接时仅显示获取直链的引导':
        'Not set up: share links only show guidance for getting a direct link',
    '解析服务已保存': 'Parser service saved',
    '解析服务已清除': 'Parser service cleared',
    '清除': 'Clear',
    '贴分享链接，交给解析服务换直链':
        'Paste a share link; the parser service converts it to a direct link',
    '解析直链': 'Parsed direct link',
    '连不上解析服务：{e}。请检查服务地址或网络，也可在设置里更换解析服务。':
        'Cannot reach the parser service: {e}. Check the URL or network, or switch services in Settings.',
    '解析服务没有返回可用直链（HTTP {c}）。这个链接可能不被支持；可稍后重试或在设置里更换解析服务。':
        'Parser service returned no usable direct link (HTTP {c}). This link may be unsupported; retry later or switch services in Settings.',
    // —— 分发 / 作品墙 ——
    '生成分享卡片': 'Create share card',
    '写一句文案（可选）': 'Write a caption (optional)',
    '记下这一刻…': 'Capture this moment…',
    '将分享视频文件与这段文字，分享后按设置处理本地文件。':
        'Shares the video file with this text; local file handled per settings after sharing.',
    '将生成一张竖版卡片（含画面与这段文字），分享后按设置处理本地文件。':
        'Creates a portrait card (image + text); local file handled per settings after sharing.',
    '处理中…': 'Working…',
    '已分享，本地文件已保留': 'Shared. Local file kept.',
    '已分享，本地文件已清理': 'Shared. Local file cleaned up.',
    '分享后保留本地文件': 'Keep local file after sharing',
    '已开启：分享后原文件保留在本机': 'On: original file is kept on this device after sharing',
    '默认：分享后清理本地原文件，不占空间':
        'Default: clean up the original after sharing to save space',
    '我的分享': 'My shares',
    '回看分享过的画面，只留小图不占空间':
        'Review what you shared; tiny thumbnails only, no big files',
    '还没有分享记录。分享过的截图/录像会出现在这里（只留小图，不占空间）。':
        'No shares yet. Shared captures/recordings appear here (tiny thumbnails only).',
    '直连大屏': 'Direct TV connection',
    '源流': 'Stream',
    // —— 定时录制 / 频道管理 / 本机截屏 ——
    '定时录制是注册版功能': 'Scheduled recording is a Pro feature',
    '已有录制任务在进行': 'A recording task is already in progress',
    '定时录制': 'Scheduled recording',
    '到期自动开始录制，录满时长自动停止。请保持 App 在前台。':
        'Starts recording at the set time and stops after the duration. Keep the app in the foreground.',
    '多久后开始': 'Start after',
    '录制时长': 'Recording length',
    '开始定时': 'Schedule',
    '分钟': 'min',
    '已设定：{m} 分钟后开始录制': 'Scheduled: recording starts in {m} min',
    '定时录制时长已到，自动停止': 'Scheduled recording duration reached; stopped',
    '定时录制倒计时：{s} 秒后开始，录 {m} 分钟':
        'Scheduled: starts in {s}s, records {m} min',
    // —— 按时间段定时录制 / 阶梯状态 / 日韩平台 ——
    '按时间段自动录制（设备本地时间）。请保持 App 运行：退后台或关 App 可能错过任务，错过会如实标记。':
        'Record automatically by time range (device local time). Keep the app running: backgrounding or closing it may miss the task, and missed tasks are marked honestly.',
    '暂无定时任务，点下方新建。': 'No scheduled tasks yet. Create one below.',
    '新建定时': 'New schedule',
    '新建定时录制': 'New scheduled recording',
    '编辑定时录制': 'Edit scheduled recording',
    '先点一个频道，再设定时录制': 'Tap a channel first, then schedule recording',
    '频道：{name}': 'Channel: {name}',
    '开始': 'Start',
    '结束': 'End',
    '同一时间只录一路；与已有任务重叠会被拦下。':
        'Only one recording at a time; overlaps with existing tasks are blocked.',
    '结束时间必须晚于开始时间': 'End time must be after start time',
    '结束时间已过去，请改到将来': 'End time is in the past; pick a future time',
    '单次定时最长 12 小时': 'One schedule can be at most 12 hours',
    '与已有任务「{name}」时间重叠，同一时间只录一路':
        'Overlaps existing task "{name}"; only one recording at a time',
    '已设定：{t} 开始录制「{name}」': 'Scheduled: record "{name}" at {t}',
    '定时录制：{t} 录「{name}」': 'Scheduled: record "{name}" at {t}',
    '管理': 'Manage',
    '删除': 'Delete',
    '录制中的任务不能删除': 'A recording task cannot be deleted',
    '定时录制开始：{name}': 'Scheduled recording started: {name}',
    '定时录制完成：{name}': 'Scheduled recording done: {name}',
    '定时录制已错过：{name}': 'Scheduled recording missed: {name}',
    '定时录制跳过（正录制中）：{name}':
        'Scheduled recording skipped (busy recording): {name}',
    '错过时间段（App 当时未运行），未录制':
        'Missed the time range (app was not running); not recorded',
    '到点时已有录制在进行，跳过（同一时间只录一路）':
        'Another recording was running at start time; skipped (one at a time)',
    '已按计划录制并保存': 'Recorded and saved as scheduled',
    '开录失败，见状态栏原因': 'Failed to start recording; see status for the reason',
    '正在解析链接…': 'Resolving link…',
    '解析成功，共 {n} 个频道，点一个开始播放':
        'Resolved: {n} channels, tap one to play',
    '解析完成，但没解析出频道，检查地址是否正确':
        'Resolved, but no channels found; check the URL',
    '解析失败：{m}': 'Resolve failed: {m}',
    '解析失败：{e}': 'Resolve failed: {e}',
    '解析成功，正在连接播放服务器「{name}」…':
        'Resolved. Connecting to playback server "{name}"…',
    '连接播放服务器失败：{e}（地址失效或格式不支持时会出现）':
        'Failed to connect to playback server: {e} (expired URL or unsupported format)',
    '解析链接': 'Resolve',
    '连接服务器': 'Connect',
    '缓冲': 'Buffer',
    '缓冲中…': 'Buffering…',
    '缓冲中 {p}%': 'Buffering {p}%',
    '{p} 是 DRM/付费墙平台，本工具无法提取播放地址（不绕 DRM、不绕地区限制）。请在 {p} 官方 App 观看；自有文件可贴直链播放。':
        '{p} is a DRM/paywall platform; this tool cannot extract its playback URL (no DRM or geo bypass). Watch in the official {p} app; your own files can be played via direct link.',
    '这个{p}内容有地区限制：当前网络所在地区看不到（本工具不绕地区限制）。在该平台允许的地区网络下，或用自己的账号在官方 App 打开确认后再贴链接。':
        'This {p} content is geo-restricted: not visible from your current network region (this tool does not bypass geo restrictions). Use a network in an allowed region, or confirm it plays in the official app with your account first.',
    '这个{p}内容受 DRM/付费墙保护，App 内无法提取播放地址（不绕 DRM）。请在官方 App 观看；自有文件可贴直链播放。':
        'This {p} content is DRM/paywall protected; no playback URL can be extracted in-app (no DRM bypass). Watch in the official app; your own files can be played via direct link.',
    'iQIYI 国际版': 'iQIYI International',
    '搜索频道': 'Search channels',
    '只看收藏': 'Favorites only',
    '还没有收藏的频道': 'No favorite channels yet',
    '没有匹配的频道': 'No matching channels',
    '取消收藏': 'Remove favorite',
    '收藏频道': 'Favorite channel',
    '本机截屏': 'Capture this screen',
    '本机截屏仅支持 Android': 'Local screen capture is Android-only',
    '请在系统弹窗中确认截屏授权…': 'Confirm the capture permission in the system dialog…',
    '已取消截屏': 'Capture cancelled',
    '截取当前手机屏幕，加水印后分享': 'Capture the current phone screen, add watermark, then share',
    '截屏失败：{e}': 'Capture failed: {e}',
    '分发工作台': 'Distribution desk',
    '从相册选图或视频，加水印、拼卡片、一键分享':
        'Pick a photo or video from the gallery; add watermark, make a card, share in one tap',
    '相册': 'Gallery',
    '分享图片': 'Share image',
    '选一张图，加水印拼卡片': 'Pick an image; watermark + card',
    '分享视频': 'Share video',
    '选一段视频，带文案分享': 'Pick a video; share with a caption',
    // —— 分发渠道网格 ——
    '分发到': 'Distribute to',
    '下一步：选平台': 'Next: pick a platform',
    '分发到哪个平台？': 'Which platform?',
    '点平台会把卡片交给它，最后一步在平台里完成。':
        'Tapping a platform hands the card over; finish the last step there',
    '下一步选择平台；发布完成后回来确认，才会清理本地文件。':
        'Pick a platform next; local files are cleared only after you confirm publishing',
    '发布到{ch}了吗？': 'Published to {ch}?',
    '请确认已在 {ch} 里发布成功。只有你确认后，才会把这条记入作品墙并按设置处理本地文件。':
        'Please confirm it was published in {ch}. Only then will it be added to your wall and local files handled per settings',
    '还没，保留文件': 'Not yet, keep files',
    '已发布，归档': 'Published, archive',
    '已归档，本地文件已保留': 'Archived, local files kept',
    '已归档，本地文件已清理': 'Archived, local files cleared',
    // —— 素材就绪（剪贴板+相册）——
    '下一步选平台；我们会把文案放进剪贴板、图片存进相册，你再去粘贴发布。':
        'Pick a platform next; we copy the caption to clipboard and save the image to your gallery, then you paste and publish',
    '选好后会把素材备齐，你去目标 App 粘贴发布。':
        'We will prepare the materials; paste and publish in the target app',
    '素材已备好': 'Materials ready',
    '视频已存入相册 ScreenBridge，文案已复制。去 {ch} 从相册选这段视频、粘贴文案发布。':
        'Video saved to ScreenBridge album and caption copied. In {ch}, pick the video from gallery, paste the caption and publish',
    '图片已存入相册 ScreenBridge，文案已复制。去 {ch} 从相册选这张图、粘贴文案发布。':
        'Image saved to ScreenBridge album and caption copied. In {ch}, pick the image from gallery, paste the caption and publish',
    '文案已复制': 'Caption copied',
    '打开 {ch}': 'Open {ch}',
    '发完回来点「已发布」，才会归档并按需清理本地文件。':
        'After publishing, come back and tap "Published" to archive and clear local files per settings',
    // —— 保存位置 / 地址历史 / 录屏分档 ——
    '保存位置': 'Save location',
    '自定义保存目录是注册版功能': 'Custom save folder is a Pro feature',
    '已取消选择文件夹': 'Folder selection cancelled',
    '保存目录已设为：{n}': 'Save folder set to: {n}',
    '当前：{n}。要改回系统相册吗？': 'Current: {n}. Switch back to the gallery?',
    '改回相册': 'Use gallery',
    '历史记录': 'History',
    '清空': 'Clear',
    '录制中 · 免费版最长 {n} 秒': 'Recording - free version max {n}s',
    '免费版录屏到 30 秒已停止；注册版可录更长':
        'Free version stops at 30s; Pro records longer',
    '这个源的声音是独立轨道且为 fMP4 格式，录像暂无法无损合并音画，已拦下避免存出无声文件。可用「下载」保存完整文件，或配置自建解析服务后重新解析。':
        'This source has a separate audio track in fMP4 format; recording cannot merge audio and video losslessly yet, so it was blocked to avoid a silent file. Use Download for the complete file, or re-resolve via your self-hosted parser.',
    '这个源的声音是独立轨道且为 fMP4 格式，切片暂无法合并音画，已拦下避免存出无声文件。':
        'This source has a separate audio track in fMP4 format; clipping cannot merge audio and video yet, so it was blocked to avoid a silent file.',
    '正在录制「{name}」…免费版 30 秒':
        'Recording "{name}"... free version 30s',
    '免费版录像到 30 秒已停止；注册版不限时':
        'Free version stops at 30s; Pro is unlimited',
    '已离线激活（国内网络暂不可达），功能已解锁':
        'Activated offline (server unreachable); all features unlocked',
    '{n}（配对）': '{n} (pairing)',
    'Java 桥退出，退出码 {c}': 'Java bridge exited, code {c}',
    '桥返回了异常格式：{b}': 'Bridge returned an unexpected format: {b}',
    // —— 水印设置（注册版）——
    '水印设置': 'Watermark settings',
    '自定义/关闭水印是注册版功能': 'Custom / disable watermark is a Pro feature',
    '注册版可自定义或关闭水印': 'Pro can customize or disable watermark',
    '加水印': 'Add watermark',
    '水印文字': 'Watermark text',
    '恢复默认': 'Reset to default',
    '水印设置已保存': 'Watermark settings saved',
    '当前：{t}': 'Current: {t}',
    '当前：已关闭': 'Current: off',
    '本工具仅供个人学习研究使用。\n\n· 仅用于你拥有版权或已获得授权的内容；\n· 个人免费使用，禁止任何商业用途（商用需另行授权）；\n· 请遵守当地法律法规与平台服务条款；\n· 不得用于侵犯他人隐私、盗录或传播受保护内容；\n· 受 DRM / HDCP 保护的内容系统层面无法截取，本工具不会也不能绕过；\n· 使用 ADB 调试会赋予本机较高权限，用完请关闭电视的无线调试；\n· 播放器基于 media_kit / libmpv 等开源组件，解析能力由用户提供的流地址驱动，本项目不含任何破解或绕过手段。\n\n点击「我已了解并同意」表示你已阅读并接受以上约定。':
        'For personal study and research only.\n\n· Only for content you own or are authorized to use;\n· Free for personal use, commercial use prohibited (requires a separate license);\n· Follow local laws and platform terms;\n· No privacy invasion, piracy, or sharing protected content;\n· DRM / HDCP protected content cannot be captured at system level and this tool does not bypass it;\n· ADB debugging grants high privileges—turn off TV wireless debugging when done;\n· Playback is powered by open-source media_kit / libmpv; resolution is driven by stream URLs you provide. No cracking or bypassing is included.\n\nTap "I understand and agree" to accept the above.',
    // —— v0.16 编辑 / 剪辑 ——
    '编辑图片': 'Edit image',
    '编辑': 'Edit',
    '裁剪': 'Crop',
    '标注': 'Annotate',
    '马赛克': 'Mosaic',
    '旋转': 'Rotate',
    '翻转': 'Flip',
    '自由': 'Free',
    '撤销': 'Undo',
    '继续': 'Continue',
    '画笔': 'Pen',
    '方框': 'Rectangle',
    '箭头': 'Arrow',
    '文字': 'Text',
    '涂抹': 'Brush',
    '框选': 'Box select',
    '添加文字': 'Add text',
    '输入要标注的文字': 'Enter annotation text',
    '添加': 'Add',
    '涂抹或框选要遮挡的人脸、账号、聊天记录等隐私区域':
        'Brush or box-select private areas to cover: faces, accounts, chats',
    '{a}会清除已做的标注和马赛克，继续吗？':
        '{a} will clear your annotations and mosaics. Continue?',
    '修改裁剪': 'Changing the crop',
    '剪辑': 'Trim',
    '剪辑视频': 'Trim video',
    '导出': 'Export',
    '设为封面': 'Set as cover',
    '已把当前画面设为封面': 'Current frame set as cover',
    '预览选段': 'Preview selection',
    '选段 {a} - {b}（{c}）': 'Selection {a} - {b} ({c})',
    '剪辑失败：{e}': 'Trim failed: {e}',
    '无重编码剪辑：切点按关键帧对齐，实际起点可能比所选时间略早 1~2 秒；TS 录像导出时自动转成 MP4。':
        'No re-encoding: cuts align to keyframes, so the actual start may be 1-2s earlier than selected. TS recordings are converted to MP4 on export.',
    // —— B 站解析 ——
    '贴 B 站视频链接或 BV 号': 'Paste a Bilibili video link or BV id',
    '抖音': 'Douyin',
    '抖音 App 内解析': 'In-app Douyin parsing',
    '贴抖音分享链接直接在 App 内解析播放：WebView 打开分享页、页面自行签名，提取页面暴露的播放地址，不依赖自建后端（服务端解析已被抖音风控封死）。登录墙/私密视频如实报错。网关对抖音风控返回专属提示，健康检查报告 Cookie 配置状态。':
        'Paste a Douyin share link and play it directly: a WebView opens the share page, the page signs itself, and the exposed play address is extracted — no self-hosted backend needed (server-side parsing is blocked by Douyin risk control). Login-walled or private videos report honestly. The gateway returns a specific hint for Douyin risk control and its health check reports cookie-config presence.',
    '抖音视频': 'Douyin video',
    '贴抖音分享链接': 'Paste a Douyin share link',
    '抖音页面加载失败（{e}）。请检查网络后重试；也可以在抖音里复制直链后粘贴播放。':
        'Failed to load the Douyin page ({e}). Check your network and retry, or copy a direct link in Douyin and paste it here.',
    '这台 Windows 电脑没有安装 WebView2 运行时，无法在 App 内解析抖音链接。请安装微软 WebView2 Runtime 后重试；也可以在抖音里复制直链后粘贴播放。':
        'This Windows PC does not have the WebView2 Runtime installed, so Douyin links cannot be parsed in-app. Install the Microsoft WebView2 Runtime and retry, or copy a direct link in Douyin and paste it here.',
    '抖音页面加载超时。请检查网络后重试；也可以在抖音里复制直链后粘贴播放。':
        'Loading the Douyin page timed out. Check your network and retry, or copy a direct link in Douyin and paste it here.',
    '这个抖音视频需要登录才能看，App 内解析拿不到播放地址。可以先在抖音 App 里打开确认能播，再复制直链粘贴到这里。':
        'This Douyin video requires login, so in-app parsing cannot get a playable address. Open it in the Douyin app first, then copy a direct link and paste it here.',
    '这个抖音视频可能已被删除或设为私密，页面里没有可播放地址。':
        'This Douyin video may have been deleted or made private; the page has no playable address.',
    '没能从抖音页面里提取到播放地址（页面结构可能已变化）。可以稍后重试，或在抖音里复制直链后粘贴播放。':
        'Could not extract a playable address from the Douyin page (its structure may have changed). Retry later, or copy a direct link in Douyin and paste it here.',
    '抖音对这次访问弹出了验证码，App 内解析被风控拦下。稍等一会儿再试，或先在抖音 App 里打开这个视频再回来贴链接。':
        'Douyin showed a captcha for this visit, so in-app parsing was blocked by risk control. Wait a while and retry, or open the video in the Douyin app first, then paste the link again.',
    '抖音分享页只给了下载 App 的引导页，没有暴露播放地址。稍后重试，或在抖音里复制直链后粘贴播放。':
        'The Douyin share page only offered an app-download landing page with no playable address. Retry later, or copy a direct link in Douyin and paste it here.',
    '诊断：{d}': 'Diagnostics: {d}',
    // —— 微信视频号解析 ——
    '视频号': 'WeChat Channels',
    '贴微信视频号分享链接': 'Paste a WeChat Channels share link',
    '视频号视频': 'WeChat Channels video',
    // —— YouTube 自有账号登录解析 ——
    '登录 YouTube（自己的账号）': 'Log in to YouTube (your own account)',
    '游客解析被 YouTube 机器人检查拦下时，可以借你自己的账号重试：请用你自己的账号在 YouTube 官方页面登录一次。登录态只留在这台设备的浏览器会话里，App 不读取、不导出、不保存你的 Cookie；只在游客解析被机器人检查或要求登录时才借用，平时仍走游客解析。付费/会员/私密/年龄限制内容不会因此绕过，拿不到仍如实报错。':
        'When guest parsing is stopped by YouTube\'s bot check, it can retry with your own account: log in once on the official YouTube page. Your session stays in this device\'s browser session — the app never reads, exports or stores your cookies. It is only used when guest parsing hits a bot check or login requirement; otherwise guest parsing is unchanged. Paid/member/private/age-restricted content is never bypassed.',
    '在 YouTube 官方页面登录后，点右上角「登录完成」':
        'After logging in on the official YouTube page, tap "Done logging in"',
    '已开启登录解析：游客解析被机器人检查时将借你的账号重试':
        'Login parsing on: bot-checked guest parsing will retry with your account',
    '当前已登录（本机）。游客解析被机器人检查或要求登录时，会借这台设备浏览器会话里的登录态重试；App 不读取、不导出 Cookie。停用只是不再借登录态解析，不会清除浏览器会话里的登录状态；如需彻底退出，请点「重新登录」打开页面后在 YouTube 页面内退出账号。':
        'Logged in on this device. When guest parsing hits a bot check or login requirement, it retries using the session in this device\'s browser; the app never reads or exports cookies. Turning this off only stops using the session for parsing — it does not clear the browser session. To sign out completely, tap "Log in again" and sign out on the YouTube page.',
    '停用登录解析': 'Turn off login parsing',
    '重新登录': 'Log in again',
    '已停用登录解析（浏览器会话里的登录状态未清除）':
        'Login parsing off (browser session not cleared)',
    '已登录（本机）：游客被机器人检查时借你的账号重试':
        'Logged in on this device: bot-checked guest parsing retries with your account',
    '未登录：游客解析被机器人检查时可借你的账号重试':
        'Not logged in: bot-checked guest parsing can retry with your account',
    '登录解析也未成功。': 'Parsing with your logged-in account also failed.',
    '可在设置里登录自己的 YouTube 账号后重试。':
        'You can log in with your own YouTube account in Settings and retry.',
    '登录腾讯元宝': 'Log in to Tencent Yuanbao',
    '去登录': 'Log in',
    '登录完成': 'Done logging in',
    '确认登录成功？': 'Confirm you are logged in?',
    '请确认已在官方页面用自己的账号登录成功（页面能看到你的账号/头像）。还没登录就取消，继续登录。':
        'Confirm you have logged in with your own account on the official page (your account/avatar is visible). If not, cancel and keep logging in.',
    '还没登录': 'Not yet',
    '已登录成功': 'Logged in',
    'YouTube 登录态已失效，已清除登录标记；请在设置里重新登录自己的 YouTube 账号后重试。':
        'Your YouTube session has expired and the login flag was cleared; log in again with your own YouTube account in Settings and retry.',
    '在腾讯官方页面登录后，点右上角「登录完成」':
        'After logging in on the official Tencent page, tap "Done logging in"',
    '解析微信视频号需要借用腾讯元宝的解析能力：请用你自己的账号在腾讯官方页面登录一次。登录态只留在这台设备的浏览器会话里，App 不读取、不上传你的 Cookie；之后贴视频号链接即可解析播放/下载。只解你自己能看的公开内容，付费/私密内容不绕过。':
        'Parsing WeChat Channels uses Tencent Yuanbao: log in once with your own account on the official Tencent page. Your session stays in this device\'s browser session — the app never reads or uploads your cookies. Then paste Channels links to play/download. Only public content you can view; paid/private content is never bypassed.',
    '这台 Windows 电脑没有安装 WebView2 运行时，无法打开登录页。请安装微软 WebView2 Runtime 后重试。':
        'This Windows PC does not have the WebView2 Runtime installed, so the login page cannot open. Install the Microsoft WebView2 Runtime and retry.',
    '登录页打开失败：{e}': 'Failed to open the login page: {e}',
    '这台 Windows 电脑没有安装 WebView2 运行时，无法在 App 内解析视频号链接。请安装微软 WebView2 Runtime 后重试；也可以在微信里用官方保存后贴直链播放。':
        'This Windows PC does not have the WebView2 Runtime installed, so Channels links cannot be parsed in-app. Install the Microsoft WebView2 Runtime and retry, or save via WeChat officially and paste a direct link.',
    '视频号解析失败：连不上腾讯元宝页面（{e}）。请检查网络后重试。':
        'Channels parsing failed: cannot reach Tencent Yuanbao ({e}). Check your network and retry.',
    '视频号解析失败：连不上视频号接口（{e}）。请检查网络后重试。':
        'Channels parsing failed: cannot reach the Channels API ({e}). Check your network and retry.',
    '解析视频号需要先登录腾讯元宝（用你自己的账号，登录态只留在这台设备上）。登录后会自动重试。':
        'Parsing Channels requires logging in to Tencent Yuanbao first (your own account; the session stays on this device). Parsing retries automatically after login.',
    '腾讯元宝登录态已过期，需要重新登录（用你自己的账号）。登录后会自动重试。':
        'Your Tencent Yuanbao session has expired; please log in again (your own account). Parsing retries automatically after login.',
    '视频号解析失败：腾讯元宝没有返回可识别的结果（接口可能已变化）。可以稍后重试，或在微信里用官方保存。':
        'Channels parsing failed: Yuanbao returned an unrecognized result (the API may have changed). Retry later, or save via WeChat officially.',
    '视频号解析失败：腾讯元宝没有返回播放凭证（code={c}）。这个视频可能是付费/私密内容，或链接已过期；可以在微信里确认能播后再贴，或用官方保存。':
        'Channels parsing failed: Yuanbao returned no playback credential (code={c}). The video may be paid/private or the link expired; confirm it plays in WeChat, then paste again, or save officially.',
    '视频号解析失败：播放凭证不完整（接口可能已变化）。可以稍后重试，或在微信里用官方保存。':
        'Channels parsing failed: incomplete playback credential (the API may have changed). Retry later, or save via WeChat officially.',
    '视频号解析失败：视频号接口没有返回可识别的结果（HTTP {c}，接口可能已变化）。可以稍后重试，或在微信里用官方保存。':
        'Channels parsing failed: the Channels API returned an unrecognized result (HTTP {c}; the API may have changed). Retry later, or save via WeChat officially.',
    '这个视频号视频是付费/会员内容，App 内解析不绕过付费墙。请在微信里观看，或用官方保存。':
        'This Channels video is paid/member content; in-app parsing never bypasses paywalls. Watch it in WeChat or save officially.',
    '这个视频号视频是私密内容，App 内解析拿不到播放地址。请在微信里观看。':
        'This Channels video is private; in-app parsing cannot get a playable address. Watch it in WeChat.',
    '这个视频号视频可能已被删除或下架，拿不到播放地址。':
        'This Channels video may have been deleted or taken down; no playable address.',
    '这个视频号视频有地区限制，当前网络下拿不到播放地址（本工具不绕地区限制）。':
        'This Channels video is region-restricted on the current network (this tool never bypasses region limits).',
    '视频号播放凭证已失效或内容暂时无法播放。请重新复制分享链接再贴一次。':
        'The Channels playback credential expired or the content is temporarily unavailable. Copy the share link again and paste it.',
    '视频号解析失败：视频号接口没有返回播放地址（HTTP {c}{m}）。可能是付费/私密内容或接口已变化；可以在微信里确认能播后再贴，或用官方保存。':
        'Channels parsing failed: the Channels API returned no playable address (HTTP {c}{m}). It may be paid/private content or the API changed; confirm it plays in WeChat, then paste again, or save officially.',
    // —— 通用平台分享页解析 ——
    '平台分享链接': 'Platform share links',
    '贴各平台视频分享链接': 'Paste a video share link from any platform',
    '这个链接不属于已支持的平台分享页。':
        'This link is not a supported platform share page.',
    '这台 Windows 电脑没有安装 WebView2 运行时，无法在 App 内解析分享链接。请安装微软 WebView2 Runtime 后重试；也可以在平台里复制直链后粘贴播放。':
        'This Windows PC does not have the WebView2 Runtime installed, so share links cannot be parsed in-app. Install the Microsoft WebView2 Runtime and retry, or copy a direct link on the platform and paste it here.',
    '{p}视频': '{p} video',
    '{p}页面加载失败（{e}）。请检查网络后重试；也可以在平台里复制直链后粘贴播放。':
        'Failed to load the {p} page ({e}). Check your network and retry, or copy a direct link on the platform and paste it here.',
    '这个{p}内容需要登录才能看，App 内解析拿不到播放地址。可以先在{p}里用自己的账号打开确认能播，再复制直链粘贴到这里；或配置自建解析服务并在服务侧放自己的 Cookie。':
        'This {p} content requires login, so in-app parsing cannot get a playable address. Open it with your own account on {p} first, then copy a direct link and paste it here; or configure your own parser service with your cookies on the server side.',
    '这个{p}内容可能已被删除或设为私密，页面里没有可播放地址。':
        'This {p} content may have been deleted or made private; the page has no playable address.',
    '{p}对这次访问弹出了验证码，App 内解析被风控拦下。稍等一会儿再试，或先在{p}里打开这个内容再回来贴链接。':
        '{p} showed a captcha for this visit, so in-app parsing was blocked by risk control. Wait a while and retry, or open the content on {p} first, then paste the link again.',
    '没能从{p}页面里提取到播放地址（页面结构可能已变化，或该内容不向访客暴露播放地址）。可以稍后重试，或在{p}里复制直链后粘贴播放。':
        'Could not extract a playable address from the {p} page (its structure may have changed, or the content does not expose a playable address to visitors). Retry later, or copy a direct link on {p} and paste it here.',
    '快手': 'Kuaishou',
    '微博': 'Weibo',
    '小红书': 'Xiaohongshu',
    '西瓜视频': 'Xigua Video',
    '今日头条': 'Toutiao',
    '皮皮虾': 'Pipixia',
    '学习强国': 'Xuexi Qiangguo',
    '央视频': 'Yangshipin',
    '没有在这条链接里找到 BV 号，请贴完整的 B 站视频链接。':
        'No BV id found in this link. Paste a full Bilibili video link.',
    '这个视频不存在或不可见，可能已被删除或设为私密。':
        'This video does not exist or is not visible; it may be deleted or private.',
    'B 站拒绝了这次访问（-403），请稍后再试。':
        'Bilibili refused this request (-403). Try again later.',
    'B 站接口返回错误（代码 {c}）。': 'Bilibili API error (code {c}).',
    '没有读到这个视频的分集信息，解析停止。':
        'Could not read this video’s episode info; parsing stopped.',
    'B 站没有给出播放地址（代码 {c}）。':
        'Bilibili returned no playback URL (code {c}).',
    '这个视频没有可直接播放的单文件流：可能需要登录、大会员或属于付费/地区限定内容。本工具不绕过权限，请用你有权限的官方方式观看。':
        'This video has no directly playable single-file stream: it may need sign-in, a premium membership, or be paid/region-locked. This tool does not bypass access controls; please watch it through official means you are entitled to.',
    'B 站返回的播放地址为空，解析停止。':
        'Bilibili returned an empty playback URL; parsing stopped.',
    'B 站接口请求失败：HTTP {c}。': 'Bilibili API request failed: HTTP {c}.',
    '没有拿到 B 站的签名密钥，解析停止。':
        'Could not obtain Bilibili’s signing key; parsing stopped.',
    // —— YouTube 解析 ——
    '贴 YouTube 视频链接': 'Paste a YouTube video link',
    '没能确认这个频道当前直播的视频（无法确认频道身份，为避免播错频道已停止）。请稍后重试，或打开频道直播列表 {streams} 挑一条正在直播的链接贴回来解析。':
        'Could not confirm this channel\'s current live video (channel identity unverified; stopped to avoid playing the wrong channel). Retry later, or open the channel live list {streams} and paste a live link.',
    '没能确认这个频道当前直播的视频（当前网络出口被 YouTube 机器人检查，无法校验直播归属，为避免播错频道已停止）。换网络/代理出口或稍后重试，或打开频道直播列表 {streams} 挑一条正在直播的链接贴回来解析。':
        'Could not confirm this channel\'s current live video (this network exit is bot-checked by YouTube, so ownership cannot be verified; stopped to avoid playing the wrong channel). Switch network/proxy exit or retry later, or open the channel live list {streams} and paste a live link.',
    '没能确认这个频道当前直播的视频（候选经校验都不是这个频道的直播，为避免播错频道已停止）。请稍后重试，或打开频道直播列表 {streams} 挑一条正在直播的链接贴回来解析。':
        'Could not confirm this channel\'s current live video (candidates verified as not this channel\'s live stream; stopped to avoid playing the wrong channel). Retry later, or open the channel live list {streams} and paste a live link.',
    '没有在这条链接里找到 YouTube 视频 ID，请贴完整的 YouTube 视频链接。':
        'No YouTube video ID found in this link. Paste a full YouTube video link.',
    '这个视频需要登录、会员或年龄验证，本工具不绕过权限，请用你有权限的官方方式观看。':
        'This video needs sign-in, membership or age verification. This tool does not bypass access controls; please watch it through official means you are entitled to.',
    '这个视频不可播：{r}': 'This video is not playable: {r}',
    'YouTube 接口没有返回播放信息，解析停止。':
        'YouTube returned no playback info; parsing stopped.',
    '这个视频是直播，接口没有给出可播放的直播流。':
        'This is a live stream, but the API returned no playable live stream.',
    '直播': 'Live',
    'B站直播 · 房间 {id}': 'Bilibili Live · Room {id}',
    '哔哩哔哩 · 直播': 'Bilibili · Live',
    'B 站直播接口返回错误（代码 {c}）。':
        'Bilibili live API returned an error (code {c}).',
    'B 站直播接口返回了无法识别的数据，解析停止。':
        'Bilibili live API returned unrecognized data; parsing stopped.',
    '这个直播间已加密或被锁定，无法播放（不绕过权限）。':
        'This live room is encrypted or locked and cannot be played (access controls are not bypassed).',
    '这个直播间当前未开播，开播后再贴链接试试。':
        'This live room is not streaming right now; try again once it goes live.',
    '这个直播间没有给出可播放的拉流地址，可能需要登录或属于付费内容。':
        'This live room returned no playable stream URL; it may require sign-in or be paid content.',
    'YouTube 没有给出可直接播放的流：合成流和可配对的分离音视频流都没有（带签名加密的格式本工具不解密）。配置自建解析服务后可自动转交处理。':
        'YouTube returned no directly playable stream: neither a muxed stream nor a pairable set of separate audio/video streams (signature-ciphered formats are not deciphered). Configure your own parser service and it will be handed off automatically.',
    '合流': 'merged A/V',
    '画面已播放，但合流声音轨加载失败（地址可能已过期），重新解析这条链接可重试':
        'Video is playing, but the separate audio track failed to load (the address may have expired). Resolve the link again to retry.',
    '合流声音轨加载失败，现在只有画面；重新解析链接可重试':
        'Separate audio track failed to load; video only for now. Resolve the link again to retry.',
    '正在合并音视频（下载中）…': 'Merging audio and video (downloading)…',
    '正在下载画面轨…': 'Downloading video track…',
    '正在下载声音轨…': 'Downloading audio track…',
    '正在合并音视频…': 'Merging audio and video…',
    '合流下载是注册版（Pro）功能：解锁后可把画面与声音合并保存为带声音的文件': 'Merged download is a Pro feature: unlock to save video and audio merged into one file with sound',
    '画面轨不是可合并的 H.264 格式': 'Video track is not mergeable H.264',
    '声音轨不是可合并的 AAC 格式': 'Audio track is not mergeable AAC',
    '合并后没有可播放内容': 'Nothing playable after merging',
    '合并下载失败：HTTP {c}': 'Merge download failed: HTTP {c}',
    '文件太大，改用流式播放': 'File too large; falling back to streaming',
    '合并下载失败：服务器没有返回内容':
        'Merge download failed: server returned nothing',
    '这是合流播放源（画面与声音是两条流），录像只能录到无声画面，已拦下避免存出坏文件。截图可用；需要完整文件时，配置自建解析服务后重新解析可拿到音画合一的地址再下载。':
        'This is a merged A/V source (video and audio are separate streams); recording would capture silent video, so it is blocked to avoid a broken file. Screenshots still work. For a complete file, resolve again via your self-hosted parser service to get a single audio+video address, then download.',
    '合流播放源（画面与声音分离）不支持切片；截图可用。':
        'Merged A/V sources (separate audio/video) do not support clipping; screenshots still work.',
    '这是合流播放源（画面与声音是两条流），整文件下载只能下到无声画面，已拦下避免存出坏文件。配置自建解析服务后重新解析，可拿到音画合一的地址再下载。':
        'This is a merged A/V source (video and audio are separate streams); a full-file download would be silent video, so it is blocked to avoid a broken file. Resolve again via your self-hosted parser service to get a single audio+video address, then download.',
    '合流播放源（画面与声音分离）不支持转推；转推目前支持 HLS 直播源。':
        'Merged A/V sources (separate audio/video) do not support relay; relay currently supports HLS live sources.',
    'YouTube 接口请求失败：HTTP {c}。': 'YouTube API request failed: HTTP {c}.',
    '连不上 YouTube 接口：{e}。请检查网络（海外站点常需代理）。':
        'Cannot reach the YouTube API: {e}. Check your network (overseas sites often need a proxy).',
    '{m}（已自动转交你的解析服务，同样没有解析成功。）':
        '{m} (Also handed off to your parser service automatically; it could not resolve it either.)',
    '{m}（已自动转交你的解析服务，同样没有解析成功：{d}。若解析服务与本机走同一网络出口、或服务侧没有配置你自己的该平台账号 Cookie，平台的机器人检查/登录墙同样会拦它。）':
        '{m} (Also handed off to your parser service automatically; it failed too: {d}. If the service shares this device\'s network exit, or has no cookie from your own account for that platform configured on the server side, the platform bot check / sign-in wall will block it the same way.)',
    '出路：换一个网络/代理出口或稍后重试；或在设置里配置你自己的解析服务并在服务侧登录你自己的 YouTube 账号（Cookie 只留在你的服务器），之后这类链接会自动转交处理。':
        'Options: switch network/proxy exit or retry later; or configure your own parser service in Settings and sign in with your own YouTube account on the server side (cookies stay on your server), after which links like this are handed off automatically.',
    'YouTube（App 内直解）': 'YouTube (in-app)',
    '贴视频链接（watch / youtu.be / Shorts 都行），App 直接解析出可播放的画面。':
        'Paste a video link (watch / youtu.be / Shorts); the app resolves a playable stream in-app.',
    '只支持公开视频；需要登录、会员或年龄验证的内容会如实提示，本工具不绕过。':
        'Public videos only; content needing sign-in, membership or age verification is reported honestly — this tool does not bypass access controls.',
    '优先取带声音的合成流；只有分离音视频流时自动合流播放（画面+声音两条流同播）；仍不行且配置了自建解析服务时自动转交处理。':
        'Muxed streams with audio are preferred; when only separate audio/video streams exist they are played merged (two streams in sync); failing that, with a self-hosted parser service configured the link is handed off automatically.',
    // —— 一键分发队列 ——
    '可多选平台一次备齐：文案会按各平台习惯自动适配，图片按推荐比例生成变体。':
        'Select multiple platforms to prepare at once: captions adapt to each platform’s conventions and images get recommended-aspect variants.',
    '先选要分发的平台': 'Pick at least one platform',
    '已选 {n} 个平台': '{n} platform(s) selected',
    '下一步': 'Next',
    '一键备齐 {n} 个平台': 'Prepare {n} platforms',
    '全部跳过，未归档': 'All skipped; nothing archived',
    '已归档：{chs}': 'Archived: {chs}',
    '发布队列': 'Publish queue',
    '已完成': 'Done',
    '第 {a}/{b} 个': '{a} of {b}',
    '已发布': 'Published',
    '已跳过': 'Skipped',
    '当前': 'Current',
    '待发布': 'Pending',
    '跳过': 'Skip',
    '已发布，下一个': 'Published, next',
    '结束队列': 'End queue',
    '已发布 {a} 个 · 跳过 {b} 个': '{a} published · {b} skipped',
    '平台推荐比例与素材不一致，未做适配（改比例需重编码）':
        'The platform’s recommended aspect differs from this media; not adapted (changing aspect needs re-encoding).',
    '问题修复与稳定性改进': 'Bug fixes & stability improvements',
    '播放列表解析兼容更多格式，频道可用性探测更准；语言选择会被记住，重启不重置；分享流程细节修复。':
        'Playlist parsing accepts more formats and channel probing is more accurate; your language choice is now remembered across restarts; share-flow fixes.',
    // —— 保存到相册 / 更新包位置 ——
    '已保存到相册「ScreenBridge」': 'Saved to the ScreenBridge album',
    '保存失败，请重试': 'Save failed, please try again',
    '更新包保存位置': 'Update download folder',
    '更新包会下载到这个文件夹': 'Update packages download to this folder',
    '路径已复制': 'Path copied',
    '更新包已下载到 {p}，请按提示完成安装。若系统提示签名冲突或版本降级，不要卸载旧版（会丢授权/配对/登录数据），先截图联系支持。':
        'Update downloaded to {p}; follow the prompts to install. If the system reports a signature conflict or version downgrade, do not uninstall the old version (license/pairing/login data would be lost) — screenshot it and contact support.',
    // —— 解析结果整文件下载 ——
    '下载文件': 'Download file',
    '这个频道没有可下载的地址': 'This channel has no downloadable address',
    '这是流媒体（HLS），已为你选中，点「录像」即可完整保存':
        "This is an HLS stream and is now selected; use Record to save it in full",
    '正在下载「{name}」': 'Downloading "{name}"',
    '下载完成': 'Download complete',
    '已完整保存到相册 ScreenBridge': 'Saved in full to the ScreenBridge album',
    '文件已保存到 {p}': 'File saved to {p}',
    '下载失败：HTTP {c}': 'Download failed: HTTP {c}',
    '下载失败：服务器没有返回内容': 'Download failed: the server returned no content',
    '下载失败：{e}': 'Download failed: {e}',
    // —— 推广入口（可封存） ——
    '给项目点个 Star': 'Star the project',
    '在 GitHub 上鼓励一下，帮更多人发现 ScreenBridge':
        'Give it a star on GitHub and help more people discover ScreenBridge',
    '把 ScreenBridge 推荐给朋友': 'Recommend ScreenBridge to friends',
    '电视截图、源流解析、一键分发，分享给用得上的人':
        'TV capture, stream parsing and one-tap distribution — share it with people who need it',
    '开通解析会员（Pro）': 'Unlock Parsing Pro',
    '解锁平台/网盘解析、整文件下载与全部注册版功能':
        'Unlock platform & cloud-drive parsing, full-file downloads and all Pro features',
    '推广文案已复制，去粘贴分享吧': 'Promo text copied — paste it anywhere to share',
    '保存解析文件前先确认': 'One check before saving parsed files',
    '整文件下载会把解析到的原始文件完整存到本机。请只下载你有权保存的内容（自己账号的、公开授权的，或供个人时移观看的），不要批量下载、传播或用于商业用途。\n\n会员、付费与 DRM 保护的内容，解析器不会提供下载，本工具也不会绕过。':
        'Full-file download saves the original parsed file to this device. Only download content you have the right to keep (your own account, openly licensed, or for personal time-shifting). Do not bulk-download, redistribute, or use commercially.\n\nMember-only, paid and DRM-protected content is never offered for download, and this tool does not bypass those protections.',
    '确认并下载': 'Confirm & download',
    '今日下载量已达安全上限': "Today's download safety limit reached",
    '今日已完成 {c} 个文件、约 {gb} GB。为防止批量滥用，整文件下载设有每日安全上限（对所有人一致，与付费无关），明天自动恢复。':
        'You have completed {c} files today, about {gb} GB. To prevent bulk abuse, full-file downloads have a daily safety limit (the same for everyone, unrelated to payment). It resets tomorrow.',
    '知道了': 'Got it',
    // —— 黑屏帧引导 / 分享卡模板 / 我的 ——
    '这段内容受保护，只能截到黑屏': 'This content is protected; only a black frame can be captured',
    '这段内容截不到图': 'This content cannot be captured',
    '电视正在播放的内容受版权保护（DRM/安全窗口），系统截图只能得到黑屏，本工具不会绕过保护。\n\n换个路子：如果这段内容来自视频平台或直播源，到「源流」页贴上链接解析播放，解析到的画面可以截图、录制和下载。':
        'What the TV is playing is protected (DRM / secure window), so system capture only gets a black frame, and this tool does not bypass that protection.\n\nAnother route: if the content comes from a video platform or a live stream, paste its link on the Streams page and play it there — parsed playback can be captured, recorded and downloaded.',
    '去源流解析': 'Parse it instead',
    '卡片模板': 'Card style',
    '极简白': 'Clean white',
    '幻影': 'Phantom blur',
    '经典黑': 'Classic black',
    '我的': 'Me',
    '还没设置昵称': 'No nickname yet',
    '点右侧编辑，分享卡片会署上你的名字': 'Tap edit — share cards will carry your name',
    '编辑个人资料': 'Edit profile',
    '昵称': 'Nickname',
    '分享卡片上署你的名字': 'Your name on share cards',
    '签名': 'Signature',
    '一句话介绍自己（可选）': 'One line about you (optional)',
    '语言、授权、水印、保存位置等': 'Language, license, watermark, save location…',
    '关于 ScreenBridge': 'About ScreenBridge',
    '版本与发展历程': 'Version & milestones',
    '熄屏播放': 'Background playback',
    '已开启：熄屏/切后台不断声，通知栏可控制':
        'On: audio keeps playing with screen off, controllable from notifications',
    '已关闭：切后台自动暂停': 'Off: pauses when backgrounded',
    '解析会员（Pro）权益：熄屏不断声 + 睡眠定时':
        'Pro feature: background playback + sleep timer',
    '熄屏播放是解析会员（Pro）权益': 'Background playback is a Pro feature',
    '熄屏播放是解析会员（Pro）权益，解锁后切后台不断声':
        'Background playback is a Pro feature — unlock to keep audio playing',
    '熄屏播放与睡眠定时属于解析会员（Pro）权益：熄屏/切后台不断声，通知栏与锁屏可控制。':
        'Background playback and the sleep timer are Pro features: audio keeps playing with the screen off, controllable from notifications and the lock screen.',
    '睡眠定时': 'Sleep timer',
    '剩余 {t}': '{t} left',
    '播完本集后暂停': 'Pause when this episode ends',
    '未开启': 'Off',
    '{m} 分钟后暂停': 'Pause in {m} min',
    '{m} 分钟后自动暂停': 'Will pause in {m} min',
    '播完本集后自动暂停': 'Will pause at the end of this episode',
    '取消定时': 'Cancel timer',
    '睡眠定时到，已暂停播放': 'Sleep timer reached — paused',
    '本集播完，已暂停播放': 'Episode finished — paused',
    '录制中': 'Recording',
    '最近播放': 'Recently played',
    '已从 {t} 继续播放': 'Resumed from {t}',
    '自动播放下一频道': 'Playing next channel',
    '音量': 'Volume',
    '亮度': 'Brightness',
    '直播中': 'LIVE',
    '直播中 · 缓冲保护 {s} 秒': 'LIVE · {s}s buffer',
    '上一频道': 'Previous channel',
    '下一频道': 'Next channel',
    '倍速': 'Playback speed',
    '正常速度': 'Normal speed',
    '退出全屏': 'Exit fullscreen',
    '正在播放「{name}」— 点画面出控制层，可全屏 / 截图 / 录像':
        'Playing "{name}" — tap the picture for controls: fullscreen / screenshot / record',
    '缓冲中「{name}」…': 'Buffering "{name}"…',
    '自动清晰度': 'Auto quality',
    '合流声音轨加载失败（地址可能已过期），画面缓冲中；重新解析这条链接可重试':
        'Merged audio track failed to load (link may have expired); picture is buffering. Re-resolve the link to retry',
    '高清流一直缓冲不出画，正在改用低清晰度重试…':
        'HD stream keeps buffering with no picture; retrying at lower quality…',
    'App 内流一直缓冲不出画，正在转交解析服务重试…':
        'In-app stream keeps buffering with no picture; handing off to your parse service…',
    '播放失败：一直缓冲不出画（{type}，{host}）。已自动试过{stages}。多为网络到播放服务器太慢或地址被限速，换网络或稍后重试；配置自建解析服务后可自动转交处理。':
        'Playback failed: buffering with no picture ({type}, {host}). Already tried {stages}. Usually the network path to the playback server is too slow or the URL is throttled; try another network or later. A self-hosted parse service enables automatic hand-off.',
    '播放器日志：{log}': 'Player log: {log}',
    '播放被服务器拒绝（403），正在改走直连重试…':
        'Server rejected playback (403); retrying with a direct connection…',
    '播放被服务器拒绝（403），正在用极简请求头重试…':
        'Server rejected playback (403); retrying with minimal request headers…',
    '请求形态：{d}': 'Request shape: {d}',
    '有界 {a}，开放 {b}': 'bounded {a}, open-ended {b}',
    '原始流': 'the original stream',
    '低清晰度/解析服务回退': 'lower-quality / parse-service fallback',
    '源流播放器化': 'Stream playback becomes a real player',
    '源流播放补齐完整播放器操作：全屏横屏、点画面出控制层（上下频道/进度/倍速）、双击快进快退、直播标记、播放常亮；捕获按钮移到窗口下方不挡画面；大屏自动双栏，左播放右频道。':
        'Full player controls for stream playback: fullscreen landscape, tap for controls (prev/next channel, seek, speed), double-tap seek, LIVE badge, screen stays awake; capture buttons moved below the window; wide screens get a two-pane layout.',
    '分享与解析体验改进': 'Sharing & parsing experience pass',
    '粘贴整段分享文案自动截出网址；分享卡日期可定制；更新包下载位置可选；新增自建解析后端引导；Pro 价格口径与购买页统一。':
        'Pasted share text yields its URL automatically; share-card date is customizable; the update download folder is selectable; self-hosted parser guidance added; Pro pricing aligned with the store pages.',
    '自建解析后端': 'Self-hosted parser backend',
    '如何自建解析后端？': 'How do I self-host a parser backend?',
    '抖音、快手、小红书、微博、X、Instagram、Facebook、Reddit 等平台的分享链接，需要一个跑在你自己电脑或 NAS 上的解析后端（项目自带、免费开源）。App 本身不运营解析服务器，你的链接只发给自己的后端。':
        'Share links from Douyin, Kuaishou, Xiaohongshu, Weibo, X, Instagram, Facebook, Reddit and similar platforms need a parser backend running on your own PC or NAS (included with the project, free and open source). The app runs no parsing servers; your links go only to your own backend.',
    '1. 在电脑上装好 Docker，打开项目的 backend 文件夹':
        '1. Install Docker on your PC and open the project\'s backend folder',
    '2. 一条命令启动：docker compose up -d --build（Windows 可直接运行 backend 里的 deploy-windows.ps1 一键脚本）':
        '2. Start it with one command: docker compose up -d --build (on Windows, just run deploy-windows.ps1 in backend)',
    '3. 手机与电脑连同一个 Wi-Fi，在「设置 → 解析服务」里填 http://电脑局域网IP:8080 并保存':
        '3. Put phone and PC on the same Wi-Fi, then enter http://<PC LAN IP>:8080 under Settings → Parse service and save',
    '配好后，贴这些平台的分享链接就能直接解析播放。B 站与 YouTube 公开视频 App 内已能直解，不需要后端。':
        'Once set up, share links from those platforms resolve and play directly. Bilibili and public YouTube videos resolve in-app and need no backend.',
    '只在自己的局域网内使用，不要把端口映射到公网；个别站点需要的 Cookie 只放在你自己的后端里，不经过 App。':
        'Use it only on your own LAN; never forward the ports to the public internet. Cookies some sites need live only in your own backend, never in the app.',
    '完整部署指南': 'Full deployment guide',
    '自建后端（一劳永逸，推荐）': 'Self-hosted backend (set up once, recommended)',
    '在自己的电脑/NAS 上跑项目自带的解析后端（设置 → 解析服务 →「如何自建解析后端？」有最短步骤），抖音、快手、小红书、微博、X、Instagram、Facebook、Reddit 等平台的分享链接贴进来就能直接播。':
        'Run the included parser backend on your own PC/NAS (shortest steps under Settings → Parse service → "How do I self-host?"), and share links from Douyin, Kuaishou, Xiaohongshu, Weibo, X, Instagram, Facebook, Reddit and more will just play.',
    '一次性买断 {p}': 'One-time purchase: {p}',
    '流媒体平台与网盘解析属于注册版功能。个人免费版可正常使用直连截图/录屏与 M3U 源流。':
        'Platform and cloud-drive parsing are Pro features. The free version covers direct capture and M3U streams.',
    '在「关于」页输入授权码即可解锁。':
        'Enter a license code on the About page to unlock.',
    '选择文件夹…': 'Choose folder…',
    '选择下载位置…': 'Choose download location…',
    '打开文件夹': 'Open folder',
    '复制路径': 'Copy path',
    '复制诊断日志': 'Copy diagnostics',
    '诊断日志已复制（不含 Cookie/签名）': 'Diagnostics copied (no cookies/signatures)',
    '手动代理': 'Manual proxy',
    '代理地址': 'Proxy address',
    '检测不到系统代理时填这里（如浏览器单独走代理）。格式 host:端口，可带账号密码 user:pass@host:端口；只支持 http/https 代理。设置后解析与播放都经此代理，国内与局域网仍直连；留空清除回自动检测。':
        'Fill this in when no system proxy is detected (e.g. only your browser uses a proxy). Format host:port, optionally user:pass@host:port; http/https proxies only. Parsing and playback will use it; domestic and LAN hosts stay direct. Leave empty to return to auto-detection.',
    '手动代理已清除，回自动检测': 'Manual proxy cleared; back to auto-detection',
    '手动代理已保存，解析与播放将经此代理':
        'Manual proxy saved; parsing and playback will use it',
    '代理地址格式不对：{e}': 'Invalid proxy address: {e}',
    '只支持 http/https 代理': 'http/https proxies only',
    '必须带端口（1-65535）': 'a port (1-65535) is required',
    '主机名无效': 'invalid host',
    '不要带路径': 'no path allowed',
    '请按 host:端口 填写': 'use host:port',
    '已设置：{u}（覆盖自动检测）': 'Set: {u} (overrides auto-detection)',
    '未设置：自动检测系统代理': 'Not set: auto-detect system proxy',
    '配对自建网关': 'Pair self-hosted gateway',
    '粘贴配对码一键配置，免手填地址': 'Paste a pairing code to auto-configure',
    '登录取 Cookie': 'Sign in for cookies',
    '登录自己的账号，Cookie 只发往你的网关': 'Sign in with your account; cookies go only to your gateway',
    '双轨声音加载失败，正在下载合并后播放…': 'Dual-track audio failed; downloading to merge…',
    '频道健康检查': 'Channel health check',
    '正在检查频道健康…': 'Checking channel health…',
    '已失效': 'Dead',
    '较慢': 'Slow',
    '恢复默认位置': 'Restore default location',
    '已恢复默认位置': 'Default location restored',
    '更新包将下载到新位置': 'Updates will download to the new location',
    '选择下载位置': 'Choose download location',
    '应用内部目录（默认）': 'App internal folder (default)',
    '手机存储（应用目录）': 'Phone storage (app folder)',
    '卡片日期': 'Card date',
    '今天': 'Today',
    '昨天': 'Yesterday',
    '选日期': 'Pick a date',
    '不显示': 'No date',
    '解析下载与分享卡升级': 'Parsed-file downloads & new share cards',
    '源流频道可整文件下载到本机（带防滥用安全限制）；分享卡三套新模板、署名改用自己的昵称；新增「我的」个人页；截图黑屏检测并引导改走解析；更新包下载位置明确并有设置入口。':
        'Stream channels can now be downloaded in full (with anti-abuse safety limits); three new share-card templates signed with your own nickname; a new Me page; black-frame detection with a route to parsing instead; update downloads land in a named folder shown in Settings.',
    // —— 直播推流 / 转推 / 切片（v0.18） ——
    '停止推流': 'Stop streaming',
    '切片': 'Clip',
    '切片失败：{e}': 'Clip failed: {e}',
    '切片目前支持 HLS 直播源；这个源可用「录像」手动截取': 'Clipping currently supports HLS live sources; use Record to capture this source manually',
    '切片缓冲还没准备好，直播播放几秒后再试': 'Clip buffer is not ready yet — play the live stream for a few seconds and retry',
    '加密流缺少密钥地址': 'Encrypted stream is missing its key URL',
    '去解锁': 'Unlock',
    '只保存在内存里，不会存到手机上': 'Kept in memory only, never stored on this phone',
    '只支持 rtmp:// 或 rtmps:// 推流地址': 'Only rtmp:// or rtmps:// stream URLs are supported',
    '在你直播间后台的「开播设置」里获取': 'From the streaming settings in your live room dashboard',
    '已切片最近 {s} 秒': 'Clipped the last {s} seconds',
    '已开始推流': 'Streaming started',
    '已有一路推流在进行，先停止当前推流': 'A stream is already live — stop it first',
    '开始推流': 'Start streaming',
    '我确认': 'I confirm',
    '把解析到的直播流转推到你自己的直播间，属于注册版功能。电视画面推流免费可用。': 'Relaying a parsed live stream to your own live room is a Pro feature. TV-screen streaming is free.',
    '推流': 'Stream',
    '推流中 {t}': 'Live {t}',
    '推流地址缺少应用名，应形如 rtmp://服务器/应用名': 'Stream URL is missing the app name, e.g. rtmp://server/app',
    '推流已停止': 'Streaming stopped',
    '推流服务器地址': 'Stream server URL',
    '推流服务器地址格式不对，应形如 rtmp://服务器/应用名': 'Stream server URL looks wrong; expected rtmp://server/app',
    '推流码': 'Stream key',
    '推流连接已断开': 'Stream connection lost',
    '推流连接被服务器关闭': 'Stream connection closed by the server',
    '服务器创建推流通道失败': 'Server failed to create the publish stream',
    '服务器拒绝了连接（检查推流地址与应用名）': 'Server rejected the connection (check the stream URL and app name)',
    '服务器未接受推流（推流码可能已过期，请到直播间后台重新获取）': 'Server did not accept the stream (the stream key may have expired — get a fresh one from your live room dashboard)',
    '桌面版暂不支持电视推流，请用手机端': 'TV streaming is not supported on desktop yet; use the phone app',
    '正在连接推流服务器…': 'Connecting to stream server…',
    '注册版功能': 'Pro feature',
    '源直播已结束，转推停止': 'Source live stream ended; relay stopped',
    '电视画面推流': 'Stream TV screen',
    '获取密钥失败：HTTP {c}': 'Failed to fetch key: HTTP {c}',
    '请先确认转推合规声明': 'Please confirm the relay compliance notice first',
    '请填写推流服务器地址': 'Enter the stream server URL',
    '请填写推流码（在你直播间后台获取）': 'Enter the stream key (from your live room dashboard)',
    '转推你有权分发的内容到你自己的直播间': 'Relay content you have the right to distribute, to your own live room',
    '转推到我的直播间': 'Relay to my live room',
    '转推合规确认': 'Relay compliance confirmation',
    '转推是注册版功能': 'Relay is a Pro feature',
    '转推目前支持 TS 分段的 HLS 直播源，这个源是 fMP4 格式': 'Relay currently supports HLS live sources with TS segments; this source is fMP4',
    '这个流用的是 {m} 加密，当前只支持 AES-128': 'This stream uses {m} encryption; only AES-128 is supported',
    '连不上推流服务器：{e}': 'Cannot reach the stream server: {e}',
    '这个源的编码是 {c}，转推目前只支持 H.264 + AAC': 'This source uses {c}; relay currently supports H.264 + AAC only',
    '转推是把你解析到的直播流，推送到你自己填写的 RTMP 地址（你自己的直播间）。\n\n请确认：\n· 只转推你有权分发的内容（你自己的直播、已获授权的内容）；\n· 未经授权转播他人直播内容可能侵犯版权，责任由你自行承担；\n· 本工具不提供任何直播源，也不与任何平台账号打通。\n\n点击「我确认」表示你已阅读并接受以上约定。': 'Relay pushes the live stream you parsed to the RTMP address you entered (your own live room).\n\nPlease confirm:\n· Only relay content you have the right to distribute (your own stream, or content you are licensed for);\n· Rebroadcasting others’ live content without permission may infringe copyright, and that responsibility is yours;\n· This tool provides no live sources and does not integrate with any platform account.\n\nTapping “I confirm” means you have read and accept the above.',
    '说明：转推的是你当前解析播放的这一条直播流，目标是你自己的直播间。只转推你有权分发的内容；同时只能转推一路；转推内容不保存在手机上。目前支持 TS 分段的 HLS 源（H.264 + AAC）。': 'Note: this relays the live stream you are currently playing, to your own live room. Only relay content you have the right to distribute; one relay at a time; relayed content is not stored on this phone. Currently supports HLS sources with TS segments (H.264 + AAC).',
    '说明：把已连接电视的画面实时推到你自己的直播间，电视端不用装任何东西。只有画面、没有声音（电视录屏不采集音频）；电视端单次录制上限约 3 分钟，到期会自动续上，续上瞬间画面可能短暂停顿。受 DRM 保护的内容系统层面无法截取，推流同样会是黑屏。': 'Note: streams the connected TV screen live to your own live room, with nothing installed on the TV. Video only, no audio (TV screen recording captures no sound); the TV records in ~3-minute stretches and restarts automatically, which may cause a brief pause. DRM-protected content cannot be captured at system level and will stream as a black screen.',
    '播单里没有启用的条目': 'No enabled items in the playlist',
    '推流中': 'Streaming',
    '开始推流「{t}」': 'Now streaming "{t}"',
    '已播完': 'Finished',
    '「{t}」播完': '"{t}" finished',
    '连接断开': 'Connection lost',
    '推流连接断开：{e}': 'Stream connection lost: {e}',
    '{s} 秒后重连…': 'Reconnecting in {s}s…',
    '重连成功，重新推流「{t}」': 'Reconnected; restarting "{t}"',
    '重连失败：{e}': 'Reconnect failed: {e}',
    '跳过：{e}': 'Skipped: {e}',
    '「{t}」出错跳过：{e}': '"{t}" failed, skipped: {e}',
    '播单第 {n} 轮播完，开始下一轮': 'Playlist round {n} done; starting next round',
    '无人推流直播是注册版功能': 'Unattended loop streaming is a Pro feature',
    '文件不存在：{p}': 'File not found: {p}',
    '文件超过 512MB，无人推流暂不支持这么大的本地文件': 'File is over 512MB; unattended streaming does not support local files that large yet',
    '无人推流的网络条目目前支持 HLS 源，这个地址不是 HLS 播放列表': 'Network items currently support HLS sources; this URL is not an HLS playlist',
    '无人推流目前支持 TS 分段的 HLS 源，这个源是 fMP4 格式': 'Currently supports HLS sources with TS segments; this source is fMP4',
    '这个源的编码是 {c}，无人推流目前只支持 H.264 + AAC': 'This source uses {c}; unattended streaming currently supports H.264 + AAC only',
    '添加 HLS 频道': 'Add HLS channel',
    'HLS 地址（m3u8）': 'HLS URL (m3u8)',
    '名称（可空）': 'Name (optional)',
    '最近播放里没有 HLS 频道，先去源流解析播放一条': 'No HLS channels in recent playback yet — play one from stream parsing first',
    '从最近播放添加 HLS 频道': 'Add HLS channel from recent playback',
    '已开始无人推流': 'Unattended streaming started',
    '无人推流已停止': 'Unattended streaming stopped',
    '无人推流直播（播单循环推流）属于注册版功能。电视画面推流免费可用。': 'Unattended loop streaming is a Pro feature. TV-screen streaming is free.',
    '无人推流直播': 'Unattended loop streaming',
    '播单（按顺序推，播完自动下一条）': 'Playlist (plays in order, auto-advances)',
    '播单是空的：添加本地视频文件或 HLS 频道。': 'Playlist is empty: add local video files or HLS channels.',
    '添加本地视频': 'Add local video',
    '添加文件夹（整批循环）': 'Add folder (batch loop)',
    '读取文件夹失败：{e}': 'Could not read folder: {e}',
    '这个文件夹里没有视频文件': 'No video files in this folder',
    '已加入 {n} 个视频': 'Added {n} videos',
    'ffmpeg 推流（{w}）：{t}': 'ffmpeg streaming ({w}): {t}',
    '水印叠加': 'watermark overlay',
    '转码': 'transcode',
    '大文件': 'large file',
    '水印需要本机 ffmpeg，未探测到，本条不叠水印照常推流': 'Watermark needs a local ffmpeg; none found, streaming this item without watermark',
    '这个格式需要本机 ffmpeg 转码推流，未探测到 ffmpeg（放到程序同目录或加入 PATH 后重试）': 'This format needs a local ffmpeg to transcode; none found (put ffmpeg next to the app or on PATH and retry)',
    '推流时 Logo 作水印（右上角）': 'Logo as watermark while streaming (top-right)',
    '需桌面版本机 ffmpeg 转码；没有则不叠水印照常推流': 'Needs a local ffmpeg on desktop; without it, streams without watermark',
    '从最近播放添加': 'Add from recent',
    '循环播放播单': 'Loop playlist',
    '关：整单播完自动停止': 'Off: stop after the playlist finishes',
    '无人推流中 {t} · 第 {n} 轮': 'Unattended streaming {t} · round {n}',
    '本条已推 {t}': 'This item {t}',
    '开始无人推流': 'Start unattended streaming',
    '推流日志': 'Streaming log',
    '无人推流直播（播单循环）': 'Unattended loop streaming (playlist)',
    '无人推流直播是把你播单里的内容（本地文件 / 你添加的频道），循环推送到你自己填写的 RTMP 地址（你自己的直播间）。\n\n请确认：\n· 只推你有权分发的内容（你自己的作品、已获授权的内容）；\n· 未经授权直播他人内容可能侵犯版权，责任由你自行承担；\n· 本工具不提供任何直播源，也不与任何平台账号打通；\n· 直播平台对无人/循环直播的规则由你自行遵守。\n\n点击「我确认」表示你已阅读并接受以上约定。': 'Unattended loop streaming pushes your playlist (local files / channels you added) in a loop to the RTMP address you entered (your own live room).\n\nPlease confirm:\n· Only stream content you have the right to distribute (your own work, or content you are licensed for);\n· Streaming others’ content without permission may infringe copyright, and that responsibility is yours;\n· This tool provides no live sources and does not integrate with any platform account;\n· Platform rules on unattended/loop streaming are yours to follow.\n\nTapping “I confirm” means you have read and accept the above.',
    '说明：本地 H.264 + AAC 的 MP4/MOV 直接推；桌面版探测到本机 ffmpeg 时，其他格式/编码、大文件自动转码推，个人包装里开启后 Logo 作水印叠右上角（ffmpeg 放程序同目录或加入 PATH）。网络条目支持 TS 分段的 HLS 源，直播频道没有结束点会一直推。条目切换不是帧级无缝，会有短暂间隔。推流期间保持唤醒；安卓退后台仍可能被系统回收，建议保持 App 在前台。只推你有权分发的内容，直播平台对无人直播的规则由你自行遵守。': 'Note: local H.264 + AAC MP4/MOV streams directly; on desktop with a local ffmpeg detected, other formats/codecs and large files transcode automatically, and the Logo can overlay as a top-right watermark when enabled in Personal packaging (put ffmpeg next to the app or on PATH). Network items support HLS with TS segments, and live channels have no end point so they stream until stopped or error. Item transitions are not frame-seamless — expect a brief gap. The device stays awake while streaming; on Android the app may still be reclaimed in the background, so keep it in the foreground. Only stream content you have the right to distribute; platform rules on unattended streaming are yours to follow.',
    '全部推流通道已断开': 'All stream channels disconnected',
    '至少添加一个推流通道': 'Add at least one stream channel',
    '全部推流通道连接失败': 'All stream channels failed to connect',
    '全部推流通道重连失败': 'All stream channels failed to reconnect',
    '哔哩哔哩': 'Bilibili',
    '抖音（需平台权限）': 'Douyin (platform permission required)',
    '快手（需平台权限）': 'Kuaishou (platform permission required)',
    '微信视频号（需平台权限）': 'WeChat Channels (platform permission required)',
    '自定义地址': 'Custom endpoint',
    '在 B 站直播中心开播后复制推流地址与推流码（地址可能因账号而异，以后台为准）': 'Copy the stream URL and key from Bilibili Live Center after starting a stream (the URL may vary by account)',
    '在 YouTube 直播控制室复制串流网址与串流密钥': 'Copy the stream URL and stream key from YouTube Live Control Room',
    '在 Twitch 创作者仪表板复制主串流密钥': 'Copy your primary stream key from the Twitch Creator Dashboard',
    '抖音第三方 RTMP 推流需平台直播权限/白名单；有权限时把平台给的推流地址填到服务器地址里': 'Third-party RTMP to Douyin requires platform live permission/whitelist; if you have it, paste the platform-provided stream URL as the server address',
    '快手第三方 RTMP 推流需平台直播权限/白名单；有权限时把平台给的推流地址填到服务器地址里': 'Third-party RTMP to Kuaishou requires platform live permission/whitelist; if you have it, paste the platform-provided stream URL as the server address',
    '视频号第三方 RTMP 推流需平台直播权限/白名单；有权限时把平台给的推流地址填到服务器地址里': 'Third-party RTMP to WeChat Channels requires platform live permission/whitelist; if you have it, paste the platform-provided stream URL as the server address',
    '填你自己直播间/服务器的 RTMP 地址': 'Enter the RTMP URL of your own live room/server',
    '推流通道（可同时推多个直播间）': 'Stream channels (push to multiple live rooms at once)',
    '平台': 'Platform',
    '添加推流通道': 'Add stream channel',
    '● {n} 推流中': '● {n} streaming',
    '○ {n} 已断开，自动重连中：{e}': '○ {n} disconnected, auto-reconnecting: {e}',
    '个人包装': 'Personal branding',
    '我的直播间': 'My live room',
    '标题模板': 'Title template',
    '可用 {nickname} 与 {date} 占位': 'Placeholders: {nickname} and {date}',
    '选择 Logo/头像': 'Choose logo/avatar',
    '背景色': 'Background color',
    '强调色': 'Accent color',
    '片头每轮都播': 'Play intro every round',
    '关：片头只在开播时播一次；片尾每轮末尾播': 'Off: intro plays once at start; outro plays at the end of each round',
    '生成封面卡': 'Generate cover card',
    '封面卡已生成，可在播单页查看，也可上传到直播间作封面': 'Cover card generated — see it on the playlist page, or upload it as your live room cover',
    '封面卡生成失败：{e}': 'Cover card failed: {e}',
    '包装槽位': 'Branding slot',
    '普通条目': 'Regular item',
    '设为片头': 'Set as intro',
    '设为片尾': 'Set as outro',
    '说明：包装只加你自己的品牌（昵称/Logo/标题/片头片尾），不去除或遮挡他人水印与品牌标识。封面卡可作播单封面，也可上传到直播间作封面；把封面卡做成片头短片（静帧+静音）需要编码管线，排在包装二期，当前可用自己的片头视频文件代替。': 'Note: branding only adds your own identity (nickname/logo/title/intro/outro); it never removes or covers others’ watermarks or branding. The cover card works as playlist cover and can be uploaded as your live room cover; turning it into an intro clip (still image + silence) needs an encoding pipeline, planned for branding phase 2 — use your own intro video file for now.',
    '直播推流与切片': 'Live streaming & clipping',
    '熄屏播放、直播推流与切片': 'Screen-off playback, live streaming & clipping',
    '源流可熄屏/后台播放（注册版，含睡眠定时、锁屏控制、断点续播）；电视画面可实时推到自己的直播间（免费，零安装、无音频）；解析到的直播流可转推到自己的 RTMP 地址（注册版，只转推有权分发的内容，首次需合规确认）；播放 HLS 直播时可一键切片最近约 60 秒进剪辑与分发。': 'Screen-off/background playback for streams (Pro, with sleep timer, lock-screen controls and resume); stream the TV screen live to your own live room (free, zero install, video only); relay a parsed live stream to your own RTMP address (Pro, only content you have the right to distribute, one-time compliance confirmation); clip the last ~60 seconds of an HLS live stream into editing and distribution.',
    '电视画面可实时推到自己的直播间（免费，零安装、无音频）；解析到的直播流可转推到自己的 RTMP 地址（注册版，只转推有权分发的内容，首次需合规确认）；播放 HLS 直播时可一键切片最近约 60 秒进剪辑与分发。': 'Stream the TV screen live to your own live room (free, zero install, video only); relay a parsed live stream to your own RTMP address (Pro, only content you have the right to distribute, one-time compliance confirmation); clip the last ~60 seconds of an HLS live stream into editing and distribution.',
    '转推目前支持 HLS 直播源，这个地址不是 HLS 播放列表': 'Relay currently supports HLS live sources; this URL is not an HLS playlist',
    '全平台解析、合流播放与无人推流':
        'All-platform parsing, merged playback & unattended streaming',
    '解析覆盖 X/Facebook/Reddit/TikTok/快手/微博/小红书/西瓜/头条/学习强国等国内外平台（App 内 WebView 提取 + 自建解析服务兜底）；YouTube 分离音视频流真合流播放；循环播单无人推流直播、多通道同时推流、个人包装封面卡与片头片尾——源流解析 → 包装推流 → 无人直播一条链打通。':
        'Parsing covers X/Facebook/Reddit/TikTok/Kuaishou/Weibo/Xiaohongshu/Xigua/Toutiao/Xuexi and more (in-app WebView extraction + self-hosted parser fallback); true merged playback for YouTube adaptive streams; loop-playlist unattended live streaming, multi-target push, personal branding cover cards and intro/outro — parse → brand → stream unattended, one chain.',
    '播放与录制可靠性修复': 'Playback & recording reliability fixes',
    'YouTube 证书校验与合流黑屏缓冲、Windows 海外 CDN 缓冲与播放 403 自动换形态恢复、X 等独立音轨平台录制/切片/转推无声修复；日韩国际流媒体（TVer/ABEMA/NHK 等）经解析服务覆盖，DRM 平台如实引导；阶梯式播放引导、缓冲进度条与按时间段定时录制。':
        'YouTube TLS and merged-playback black-screen buffering, Windows overseas-CDN buffering and automatic 403 request-shape recovery, silent recording/clipping/relay on separate-audio platforms like X; JP/KR streaming (TVer/ABEMA/NHK…) via the parser service with honest DRM guidance; staged playback guidance, buffering progress and scheduled recording.',
    '微信视频号 App 内解析': 'In-app WeChat Channels parsing',
    '贴视频号分享链接直接解析播放/下载：用自己的腾讯元宝登录态（官方登录页，Cookie 不出设备）换播放凭证，本机解密代理出明文 MP4。只解自己能看的公开内容，付费/私密不绕过。':
        'Paste a WeChat Channels share link to play/download: your own Tencent Yuanbao session (official login page, cookies never leave the device) exchanges a playback credential, and a local decrypting proxy serves plain MP4. Only public content you can view; paid/private never bypassed.',
    '首页改版': 'Home redesign',
    '首页去掉分发工作台（分享图片/视频），换成自建配置入口（带连接状态探活）与最近播放快捷；「源流录制」改名「源流解析·播放」。分发流程仍可从捕获结果与作品墙进入。': 'Home drops the distribution workbench (share photo/video) for a self-host setup entry with live connection status and a recently-played shortcut; "Stream capture" is renamed "Parse & play streams". Distribution remains reachable from capture results and the works wall.',
    // —— 磁力 P1 / YouTube 声音备选链 / 智能填充+BGM + 历史缺译补齐（v0.23） ——
    '配乐文件里没有可用的 AAC 音频帧': 'No usable AAC audio frames in the music file',
    '配乐文件采样率不受支持': 'Unsupported sample rate in the music file',
    '配乐文件不存在：{p}': 'Music file not found: {p}',
    '配乐文件超过 128MB，暂不支持这么大的文件': 'Music file is over 128MB; files that large are not supported yet',
    '这个文件里没有 AAC 音轨，无法作配乐/配音': 'This file has no AAC audio track, so it cannot be used as music/voiceover',
    '配乐/配音目前支持 AAC 文件（.aac/.m4a），这个格式需要转码，请先转成 .m4a 再选': 'Music/voiceover currently supports AAC files (.aac/.m4a); this format needs transcoding — convert it to .m4a first',
    '配乐文件音频参数中途变化（采样率/声道不一致），暂不支持': 'Music file audio parameters change mid-file (sample rate/channels differ); not supported yet',
    '密钥长度不对（需要 16 字节 AES-128）': 'Wrong key length (needs a 16-byte AES-128 key)',
    '已探到独立声音轨': 'Separate audio track detected',
    '该源音画合一，无独立声音轨': 'This source has muxed audio/video, no separate audio track',
    '声音轨探测：清单声明了独立音频组「{g}」却没有可用的声音地址，只播画面会无声': 'Audio probe: the playlist declares a separate audio group "{g}" but has no usable audio URL; playing video only would be silent',
    '声音轨探测失败：抓取播放清单被拒绝（HTTP {c}），无法确认声音形态': 'Audio probe failed: fetching the playlist was rejected (HTTP {c}); cannot confirm the audio layout',
    '声音轨探测失败：连不上播放清单（{e}），无法确认声音形态': 'Audio probe failed: cannot reach the playlist ({e}); cannot confirm the audio layout',
    '声音轨探测失败：播放清单内容无法识别，无法确认声音形态': 'Audio probe failed: playlist content not recognized; cannot confirm the audio layout',
    '智能填充：源 {w}x{h} 与 16:9 比例不同，视频合成需要转码管线，当前推流为原画面（封面图填充已生效）': 'Smart fill: source {w}x{h} is not 16:9; video compositing needs a transcoding pipeline, so this stream pushes the original frame (cover-image fill is active)',
    '源本身有声音，配乐/配音混音需要转码管线，本条跳过配乐（原声照常）': 'Source already has audio; mixing music/voiceover needs a transcoding pipeline, so music is skipped for this item (original audio unchanged)',
    '源无声音，已铺上配乐/配音（循环）': 'Source is silent; music/voiceover added (looping)',
    '尚未配置解析服务，磁力任务需要自建网关': 'No parser service configured; magnet tasks need your own gateway',
    '先在「设置 → 解析服务」填你的自建网关地址（如 http://192.168.0.1:8090），网关再连你自己的 qBittorrent。': 'First enter your gateway address in Settings → Parser service (e.g. http://192.168.0.1:8090); the gateway then connects to your own qBittorrent.',
    '连接解析网关超时': 'Timed out connecting to the parser gateway',
    '确认手机与网关在同一局域网（或已连 VPN/Tailscale），且网关正在运行。': 'Make sure the phone and gateway are on the same LAN (or connected via VPN/Tailscale) and the gateway is running.',
    '连不上解析网关：{e}': 'Cannot reach the parser gateway: {e}',
    '确认「设置 → 解析服务」的地址正确，且手机与网关在同一局域网。': 'Check the address in Settings → Parser service, and that the phone and gateway are on the same LAN.',
    '网关返回了无法解析的数据（HTTP {c}）': 'Gateway returned unparseable data (HTTP {c})',
    '确认解析服务地址指向 ScreenBridge 网关，且网关已更新到支持磁力的版本。': 'Make sure the parser address points to the ScreenBridge gateway and the gateway is updated to a version with magnet support.',
    '磁力任务请求失败': 'Magnet task request failed',
    '磁力任务请求失败（HTTP {c}）': 'Magnet task request failed (HTTP {c})',
    '下载画面轨': 'Downloading video track',
    '下载声音轨': 'Downloading audio track',
    '合并音视频格式': 'Merging audio/video format',
    '文件过大': 'File too large',
    '服务器返回空内容': 'Server returned empty content',
    '网络连接': 'Network connection',
    '合并播放失败（{stage}{http}）：{m}': 'Merged playback failed ({stage}{http}): {m}',
    '合并后没有声音轨': 'No audio track after merging',
    '合并后没有画面轨': 'No video track after merging',
    '{m}（首选声音轨先失败：{first}）': '{m} (preferred audio track failed first: {first})',
    '连不上播放服务器：{e}': 'Cannot reach the playback server: {e}',
    '服务器拒绝了下载请求（地址可能已过期或防盗链拦截）': 'Server rejected the download (the URL may have expired or hotlink protection blocked it)',
    '下载中途中断：{e}': 'Download interrupted: {e}',
    '服务器没有返回内容': 'Server returned no content',
    '这个流是 fMP4 分段，截图暂不支持（录制已支持）': 'This stream uses fMP4 segments; screenshots are not supported yet (recording is)',
    '这个流用的是 {m} 加密，截图只支持 AES-128': 'This stream uses {m} encryption; screenshots support AES-128 only',
    '画面轨一直没有加载出来，声音轨无从挂载': 'Video track never loaded, so the audio track could not be attached',
    '播放器拒绝挂载声音轨（重试 {n} 次）': 'Player refused to attach the audio track (retried {n} times)',
    '声音轨挂载后始终没有出现（重试 {n} 次，地址可能被拒绝或格式不支持）': 'Audio track never appeared after attaching (retried {n} times; the URL may be rejected or the format unsupported)',
    '外挂声音轨失败：{stage}': 'External audio track failed: {stage}',
    '外挂声音轨失败：{stage}。播放器日志：{log}': 'External audio track failed: {stage}. Player log: {log}',
    '更新包校验失败（SHA-256 不一致），已拒绝安装': 'Update package verification failed (SHA-256 mismatch); installation refused',
    'YouTube 解析失败（{client}）：{m}': 'YouTube parsing failed ({client}): {m}',
    'YouTube 全部客户端解析失败。{detail}': 'YouTube parsing failed on all clients. {detail}',
    '连不上 YouTube 接口（{client}）：{e}。请检查网络（海外站点常需代理）。': 'Cannot reach the YouTube API ({client}): {e}. Check your network (overseas sites often need a proxy).',
    'YouTube 接口请求失败（{client}）：HTTP {c}。': 'YouTube API request failed ({client}): HTTP {c}.',
    '中英双语与授权边界': 'Bilingual UI & licensing boundaries',
    '全 App 中英双语、入口按语言切换优先级；频道分页每页20条；明确个人免费/商用需授权的许可边界。': 'Full Chinese/English UI with language-ordered entry points; channels paged 20 per page; clear personal-free / commercial-license boundaries.',
    '功能分层与注册版': 'Feature tiers & Pro',
    '个人免费版锁平台/网盘解析与水印自定义；注册码离线验签打通；注册版可改水印文字或关闭水印。': 'Free tier locks platform/cloud-drive parsing and watermark customization; offline license-code verification works; Pro can change or disable the watermark.',
    '接入 Gumroad 自动验证': 'Gumroad auto-verification',
    '国外注册码改走 Gumroad 联网验证，区分码无效与网络不通；国内码继续离线验签。': 'Overseas license codes verify online via Gumroad, distinguishing invalid codes from network failures; domestic codes keep offline verification.',
    '商业化就绪': 'Commercialization ready',
    '国内码联网激活一码限2台、卸载重装不占名额；全 App 中英双语补齐；新增客服邮箱；修正 Gumroad 商品 ID。': 'Domestic codes activate online, one code for 2 devices, reinstalls do not consume a slot; bilingual UI completed; support email added; Gumroad product ID fixed.',
    '国内可用与三合一': 'Domestic usability & unified entry',
    '国内网络连不上时离线兜底激活；首页加设置入口、语言切换提速；源流改统一地址栏自动识别来源并给针对性引导。': 'Offline activation fallback when the domestic network cannot connect; Settings entry on home, faster language switching; unified stream address bar with source detection and targeted guidance.',
    '独立设置页': 'Dedicated Settings page',
    '语言切换、授权、水印、客服统一进设置页，关于页只留应用信息与发展历程；release 构建强制固定签名，杜绝异签名安装包。': 'Language, licensing, watermark and support moved into Settings; About keeps only app info and history; release builds enforce a fixed signature, no mismatched-signature packages.',
    '收尾细节': 'Finishing details',
    '源流地址历史留存、一键填回；设置里可选自定义保存目录（注册版）；录屏按时长分档：免费 30 秒、注册版直连 180 秒 / 源流不限时。': 'Stream URL history with one-tap refill; custom save folder in Settings (Pro); recording length tiers: free 30s, Pro 180s direct / unlimited for streams.',
    '分发为核心': 'Distribution first',
    '新增分发工作台：选图/选视频→水印+文案卡片→一键分享→作品墙，默认分享后清理本地；注册版定时录制；频道收藏与搜索。': 'New distribution workbench: pick image/video → watermark + caption card → one-tap share → works wall, local cleanup after sharing by default; scheduled recording (Pro); channel favorites and search.',
    '渠道可见': 'Visible channels',
    '分发加渠道网格：中文国内优先、英文海外优先，点平台拉起对应App或网页版；改为确认已发布后才归档清理本地。': 'Channel grid for distribution: domestic-first in Chinese, overseas-first in English; tapping a platform opens its app or web version; local cleanup only after you confirm publishing.',
    '一步到位与解析服务': 'One-step sharing & parser service',
    '分发弹层合并：文案+选平台一步完成；声明目标包可见性（manifest queries），指定平台可真正直达；打开失败明确提示、素材兜底在相册与剪贴板；新增可选解析服务：兼容 /parser?url= 后端，网盘/平台分享链接贴上即换直链播放。': 'Merged share sheet: caption + platform in one step; declared package visibility (manifest queries) so target platforms truly open; clear failure messages with album/clipboard fallback; optional parser service compatible with /parser?url= backends — paste cloud-drive/platform share links to get direct playback links.',
    'PC 端分发与解析路由修复': 'PC distribution & parser routing fixes',
    '修复配置解析服务后，无扩展名的播放列表被误送解析导致播不出（v0.14.0 回归；带凭据的列表不再发去第三方）；PC 端分享：成品图直接进剪贴板（聊天框 Ctrl+V 即发）、已装微信时自动拉起客户端。': 'Fixed extension-less playlists being misrouted to the parser after configuring a parser service (v0.14.0 regression; credentialed playlists no longer go to third parties); PC sharing: finished image goes straight to the clipboard (Ctrl+V in chat), WeChat client auto-opens if installed.',
    '安全与解析升级': 'Security & parsing upgrade',
    '授权系统换 Ed25519 非对称签名，杜绝注册码伪造，旧码平滑过渡；HLS 录制支持 AES-128 加密流与 fMP4 格式、直播流按序号追踪、多段并发预取；应用内更新下载后先验 SHA-256 校验再安装；双平台并行构建发版。': 'Licensing moved to Ed25519 asymmetric signatures, ending code forgery with smooth migration for old codes; HLS recording supports AES-128 encrypted streams and fMP4, sequence-tracked live streams and parallel segment prefetch; in-app updates verify SHA-256 before installing; parallel dual-platform release builds.',
    '创建磁力下载任务属于注册版功能；查看已有任务进度与媒体库免费。': 'Creating magnet download tasks is a Pro feature; viewing existing task progress and the library is free.',
    '磁力下载确认': 'Magnet download confirmation',
    '磁力任务只下载你自己粘贴的链接，下载发生在你自己的服务器上。\n\n· 只下载你有权获取的内容，版权责任自负；\n· 本工具不提供资源搜索、索引或推荐，也不内置任何来源；\n· 做种默认分享率 1.0 或 24 小时先到为准，可在 qBittorrent 里调整。': 'Magnet tasks only download links you paste yourself, and downloading happens on your own server.\n\n· Only download content you have the right to obtain; copyright responsibility is yours;\n· This tool provides no resource search, index or recommendations, and has no built-in sources;\n· Seeding defaults to a 1.0 ratio or 24 hours, whichever comes first; adjustable in qBittorrent.',
    '不是合法的磁力链接（需要 magnet:?xt=urn:btih:… 形态）': 'Not a valid magnet link (needs the magnet:?xt=urn:btih:… form)',
    '任务已添加，正在获取元数据…': 'Task added, fetching metadata…',
    '元数据还没到达（做种者少或网络慢），任务已暂停保留，稍后点任务的「文件」再选': 'Metadata has not arrived yet (few seeders or slow network); the task is kept paused — tap Files on the task later to choose',
    '正在获取元数据（文件列表）…': 'Fetching metadata (file list)…',
    '稍后再选': 'Choose later',
    '选择要下载的文件': 'Choose files to download',
    '开始下载': 'Start download',
    '任务保持暂停，点任务的「文件」可再选': 'Task stays paused; tap Files on the task to choose again',
    '已开始下载': 'Download started',
    '元数据还没到达，稍后再试': 'Metadata has not arrived yet; try again later',
    '删除任务': 'Delete task',
    '只删任务': 'Delete task only',
    '连文件一起删': 'Delete with files',
    '下载中': 'Downloading',
    '获取元数据中': 'Fetching metadata',
    '等待做种者': 'Waiting for seeders',
    '做种中': 'Seeding',
    '做种中（无人下载）': 'Seeding (no leechers)',
    '校验中': 'Checking',
    '排队中': 'Queued',
    '出错（文件缺失或磁盘问题）': 'Error (missing files or disk problem)',
    '文件': 'Files',
    '剩余': 'Remaining',
    '分享率': 'Ratio',
    '刷新': 'Refresh',
    '磁力链接': 'Magnet link',
    '添加中…': 'Adding…',
    '下载发生在你自己的服务器（qBittorrent）上，文件不出你的网络；只处理你自己粘贴的链接。': 'Downloading happens on your own server (qBittorrent); files never leave your network; only links you paste are handled.',
    '服务器磁盘剩余 {s}': 'Server disk free: {s}',
    '还没有下载任务，贴一条磁力链接开始': 'No download tasks yet — paste a magnet link to start',
    '媒体库（已下载文件）': 'Library (downloaded files)',
    '竖屏智能填充': 'Vertical smart fill',
    '模糊填充': 'Blur fill',
    '镜像填充': 'Mirror fill',
    '封面图立即生效：竖图补成 16:9，画面完整不拉伸。视频推流合成填充需要转码管线，当前推流仍为原画面。': 'Applies to cover images immediately: vertical images are filled to 16:9, complete and unstretched. Compositing fill into streamed video needs a transcoding pipeline; streaming currently pushes the original frame.',
    '配乐/配音（无人推流）': 'Music/voiceover (unattended streaming)',
    '选择配乐文件': 'Choose music file',
    '支持 AAC 文件（.aac/.m4a），循环铺到无声源上；源本身有声音时混音需要转码管线，会如实跳过配乐。': 'Supports AAC files (.aac/.m4a), looped over silent sources; if the source already has audio, mixing needs a transcoding pipeline and music is honestly skipped.',
    '选图片生成封面（智能填充）': 'Pick an image to make a cover (smart fill)',
    '当前：{n}': 'Current: {n}',
    '{d}，正在改播备选地址…': '{d}; switching to the fallback URL…',
    '{d}。若现在没有声音，请重新解析这条链接，或配置自建解析服务后自动转交处理。': '{d}. If there is still no sound, re-parse this link, or configure your own parser service so it is handed over automatically.',
    '声音轨加载失败（{d}），正在改播备选地址…': 'Audio track failed to load ({d}); switching to the fallback URL…',
    '声音轨加载失败（{d}），正在换 YouTube 客户端重新解析…': 'Audio track failed to load ({d}); re-parsing with a different YouTube client…',
    '声音轨加载失败（{d}），正在转交解析服务重试…': 'Audio track failed to load ({d}); handing over to the parser service to retry…',
    '现在只有画面、没有声音。{d}。已自动试过备选声音/客户端{backend}；请重新解析这条链接，或配置自建解析服务后自动转交处理。': 'Video only, no sound right now. {d}. Fallback audio/clients{backend} were already tried automatically; re-parse this link, or configure your own parser service so it is handed over automatically.',
    '声音轨加载失败': 'Audio track failed to load',
    '/解析服务': '/parser service',
    '（{d}，已改用外挂声音轨播放）': '({d}; now playing with an external audio track)',
    '声音轨加载失败，现在只有画面；诊断见状态区': 'Audio track failed to load; video only now — see the status area for diagnostics',
    '{label} {pct}%': '{label} {pct}%',
    '首选声音轨失败，正在换备选声音格式下载…': 'Preferred audio track failed; downloading the fallback audio format…',
    '合并播放失败：{m}': 'Merged playback failed: {m}',
    '合并播放失败：{e}': 'Merged playback failed: {e}',
    '磁力任务、声音备选链与智能填充': 'Magnet tasks, audio fallback chain & smart fill',
    '磁力任务中心正式可用（注册版创建、查看免费）：贴你自己的磁力链接，经自建网关转交你自己的 qBittorrent 下载（首次合规确认，做种分享率 1.0/24 小时），选文件、看进度，已完成文件进媒体库播放；加入播单推流排在后续版本。YouTube 等分离音轨声音失败时自动换备选声音格式/客户端/解析服务，仍失败如实报诊断，绝不静默无声。竖屏智能填充（模糊/镜像）用于封面图，配乐/配音 AAC 可循环铺到无声源推流；视频画面合成填充与有声源混音需要转码管线，当前如实提示不假装。': 'Magnet task center is live (Pro to create, free to view): paste your own magnet link and your gateway hands it to your own qBittorrent (one-time compliance confirmation, seeding ratio 1.0 / 24h); pick files, watch progress, play completed files from the library; adding to streaming playlists comes in a later version. When separate audio tracks (YouTube etc.) fail, playback automatically tries fallback audio formats/clients/parser service and reports diagnostics if all fail — never silently soundless. Vertical smart fill (blur/mirror) for cover images, and AAC music/voiceover looped over silent sources when streaming; compositing fill into video and mixing over audible sources need a transcoding pipeline and are honestly flagged, not faked.',
    // —— 内置磁力引擎（零配置，v0.23） ——
    '服务器下载（高级）': 'Server download (advanced)',
    '做种者': 'seeders',
    '磁力下载中': 'Magnet downloading',
    'ScreenBridge 正在下载你添加的磁力任务': 'ScreenBridge is downloading your magnet tasks',
    '内置引擎本机下载、边下边播，无需自建服务器；只处理你自己粘贴的链接，文件只落本机。': 'Built-in engine downloads on this device and streams while downloading — no server needed. Only links you paste are handled; files stay on this device.',
    '本机磁力文件占用 {s}（删任务时选「连文件一起删」可清理）': 'Magnet files on this device: {s} (delete a task with its files to clean up)',
    '此安装包未内置磁力引擎（{e}）。请使用官方发布的 Android/Windows 包；其余功能不受影响。': 'This package does not bundle the magnet engine ({e}). Please use the official Android/Windows build; other features are unaffected.',
    '磁力引擎启动失败（代码 {c}），其余功能不受影响。': 'Magnet engine failed to start (code {c}); other features are unaffected.',
    '磁力链接无法解析，请确认链接完整。': 'Could not parse the magnet link; make sure it is complete.',
    '磁力任务只下载你自己粘贴的链接，下载在本机进行、文件只落本机。\n\n· 只下载你有权获取的内容，版权责任自负；\n· 本工具不提供资源搜索、索引或推荐，也不内置任何来源；\n· 做种默认分享率 1.0 或 24 小时先到为准，达到自动停止。': 'Magnet tasks only download links you paste yourself, on this device; files stay on this device.\n\n· Only download content you have the right to obtain; copyright responsibility is yours;\n· This tool provides no resource search, index or recommendations, and has no built-in sources;\n· Seeding stops automatically at a 1.0 ratio or 24 hours, whichever comes first.',
    '磁力任务中心正式可用（注册版创建、查看免费，零配置）：引擎内置本机下载、边下边播，不用自建服务器；贴你自己的磁力链接（首次合规确认，做种分享率 1.0/24 小时自动停），选文件、看进度，已完成文件进媒体库播放；网关+qBittorrent 保留为可选高级项，加入播单推流排在后续版本。YouTube 等分离音轨声音失败时自动换备选声音格式/客户端/解析服务，仍失败如实报诊断，绝不静默无声。竖屏智能填充（模糊/镜像）用于封面图，配乐/配音 AAC 可循环铺到无声源推流；视频画面合成填充与有声源混音需要转码管线，当前如实提示不假装。': 'Magnet task center is live (Pro to create, free to view, zero config): the engine is built in — download on-device and stream while downloading, no server needed. Paste your own magnet link (one-time compliance confirmation; seeding auto-stops at ratio 1.0 / 24h), pick files, watch progress, play completed files from the library. Gateway + qBittorrent remains an optional advanced route; adding to streaming playlists comes later. When separate audio tracks (YouTube etc.) fail, playback tries fallback audio formats/clients/parser service and reports diagnostics if all fail — never silently soundless. Vertical smart fill (blur/mirror) for cover images, and AAC music/voiceover looped over silent sources when streaming; compositing fill into video and mixing over audible sources need a transcoding pipeline and are honestly flagged, not faked.',
    // —— 源流解析修复收尾（2026-12-14）：stall/partial/probe 文案 ——
    '画面长时间不动': 'Picture frozen for a long time',
    '一直缓冲不出画': 'Buffering with no picture',
    '直播流已断开': 'Live stream disconnected',
    '直播流中断': 'Live stream interrupted',
    '{r}，{s} 秒后自动重新连接同一频道（第 {n}/{m} 次）…': '{r}; reconnecting to the same channel in {s}s (attempt {n}/{m})…',
    '{r}，已自动重连 {m} 次仍未恢复，请手动重播或切换频道': '{r}; {m} automatic reconnects did not recover it — please replay manually or switch channel',
    '直播流中断，正在重新连接同一频道（第 {n}/{m} 次）…': 'Live stream interrupted; reconnecting to the same channel (attempt {n}/{m})…',
    '直播流自动重连失败（第 {n}/{m} 次）：{e}': 'Automatic live reconnect failed (attempt {n}/{m}): {e}',
    '直播流已恢复播放（自动重连 {n} 次）': 'Live stream recovered (after {n} automatic reconnects)',
    '已交付部分文件（{seg} 段 · {kb} KB），内容不完整': 'Partial file delivered ({seg} segments · {kb} KB); content is incomplete',
    '跳过 {n} 个失败分段，缺失处播放会跳变': '{n} failed segments skipped; playback will jump at the gaps',
    '源重启不连续 {n} 处': '{n} source-restart discontinuities',
    '录制部分完成：{note}': 'Recording partially complete: {note}',
    '已跳过 {n} 个失败分段': '{n} failed segments skipped',
    '下载部分完成：{note}（文件：{p}）': 'Download partially complete: {note} (file: {p})',
    '部分文件已保存到相册 ScreenBridge：{note}': 'Partial file saved to the ScreenBridge album: {note}',
    '已按计划录制，但部分分段缺失，交付的是部分文件（见状态栏）': 'Recorded as scheduled, but some segments are missing — a partial file was delivered (see status area)',
    '定时录制部分完成（有分段缺失）：{name}': 'Scheduled recording partially complete (segments missing): {name}',
    '地址探测：{probe}': 'URL probe: {probe}',
    '分段 {seq} 获取失败已跳过：{e}': 'Segment {seq} failed to fetch and was skipped: {e}',
    '直播序号回退（源可能已重启），已按不连续继续录制': 'Live sequence went backwards (source may have restarted); recording continues across the discontinuity',
    '录制没有拿到任何分段': 'Recording captured no segments',
    '录制没有拿到任何分段：{e}': 'Recording captured no segments: {e}',
    '获取 fMP4 初始化段失败：{e}': 'Failed to fetch the fMP4 init segment: {e}',
    '已跳过 {n} 个分集：{parts}': 'Skipped {n} parts: {parts}',
    '共 {total} 集，只解析前 {n} 集': '{total} parts in total; only the first {n} were parsed',
    '播放列表过大（超过 {n} MB），已中止下载。': 'Playlist too large (over {n} MB); download aborted.',
    '解析服务报告解析失败，没有可用直链。': 'Parser service reported a parse failure; no usable direct link.',
    '解析服务返回内容过大（超过 {n} MB），已中止读取。': 'Parser service response too large (over {n} MB); reading aborted.',
    '解析服务返回错误（HTTP {c}），没有可用直链。': 'Parser service returned an error (HTTP {c}); no usable direct link.',
    // —— 直播间地址获取辅助 ——
    '如何获取直播间地址': 'How to get a live room URL',
    '在直播间里点「分享 → 复制链接」，回来粘贴即可；整段分享文案也能直接贴，会自动截出网址。':
        'In the live room, tap Share → Copy link, then paste it here. Pasting the whole share text also works; the URL is extracted automatically.',
    '粘贴剪贴板并检测': 'Paste clipboard and check',
    '剪贴板是空的，先去直播间复制链接再回来。':
        'Clipboard is empty. Copy the link in the live room first, then come back.',
    '这是{platform}直播间地址，可以直接解析播放。':
        'This is a {platform} live room URL. You can parse and play it directly.',
    '填入地址栏并解析': 'Fill in and parse',
    '这是{platform}的链接，但不像直播间地址（可能是点播、主页或短链）。按下面步骤重新复制，或直接试着解析。':
        'This is a {platform} link, but it does not look like a live room URL (it may be a VOD, a channel page, or a short link). Copy it again following the steps below, or just try parsing it.',
    '仍填入并解析': 'Fill in and parse anyway',
    '没认出这是哪个平台的直播间。直链和播单地址不用看本页，直接粘贴到地址栏解析即可。':
        'Could not tell which platform this live room belongs to. Direct stream and playlist URLs do not need this page; paste them into the address bar and parse.',
    '只解析播放你有权观看的内容；转推直播请用自己的推流地址，并确认有权分发。':
        'Only parse and play content you have the right to watch. When relaying a live stream, use your own push endpoint and make sure you have the right to distribute it.',
    'YouTube 直播': 'YouTube Live',
    '打开正在直播的视频，点播放器下方的「分享」':
        'Open the live video and tap Share below the player',
    '点「复制链接」，粘贴到这里即可': 'Tap Copy link and paste it here',
    '电脑浏览器也可以直接复制地址栏里的 youtube.com/live/… 地址':
        'On desktop, you can also copy the youtube.com/live/… address from the browser address bar',
    '别复制频道主页地址，那不是直播间；直播结束后链接会变成回放。':
        'Do not copy the channel page URL; that is not the live room. After the stream ends, the link becomes a replay.',
    '哔哩哔哩直播': 'Bilibili Live',
    '进入直播间，点右上角「分享」': 'Open the live room and tap Share at the top right',
    '选「复制链接」，粘贴到这里即可': 'Choose Copy link and paste it here',
    '电脑浏览器也可以直接复制地址栏里的 live.bilibili.com/房间号':
        'On desktop, you can also copy live.bilibili.com/room-id from the browser address bar',
    '复制到的是 b23.tv 短链也可以，解析时会自动跳转到直播间。':
        'A b23.tv short link also works; parsing follows it to the live room.',
    '抖音直播': 'Douyin Live',
    '进入直播间，点右下角「分享」箭头':
        'Open the live room and tap the Share arrow at the bottom right',
    '选「复制链接」，整段分享文案直接粘贴即可，会自动截出网址':
        'Choose Copy link. Pasting the whole share text works; the URL is extracted automatically',
    '电脑浏览器打开 live.douyin.com 后复制地址栏地址也可以':
        'On desktop, open live.douyin.com and copy the address bar URL',
    '快手直播': 'Kuaishou Live',
    '进入直播间，点「分享」': 'Open the live room and tap Share',
    '电脑浏览器也可以复制 live.kuaishou.com/u/… 地址':
        'On desktop, you can also copy the live.kuaishou.com/u/… address',
    'Twitch 直播': 'Twitch Live',
    '打开主播频道页，复制浏览器地址栏的 twitch.tv/频道名':
        'Open the streamer channel page and copy twitch.tv/channel from the browser address bar',
    '手机 App 里点频道页「分享」→「复制链接」也可以':
        'In the mobile app, tap Share → Copy link on the channel page',
    'Twitch 直播页不向访客暴露播放地址，App 内多半解不出；配置自建解析服务后可自动转交处理。':
        'Twitch live pages do not expose playback URLs to visitors, so in-app parsing usually fails. With a self-hosted parser service configured, it is handed off automatically.',
    'TikTok 直播': 'TikTok Live',
    '进入直播间，点「分享」→「复制链接」': 'Open the live room and tap Share → Copy link',
    '电脑浏览器也可以复制 tiktok.com/@用户名/live 地址':
        'On desktop, you can also copy the tiktok.com/@user/live address',
    'X 直播': 'X Live',
    '打开正在直播的帖子，点「分享」→「复制链接」':
        'Open the live post and tap Share → Copy link',
    '电脑浏览器也可以复制 x.com/i/broadcasts/… 地址':
        'On desktop, you can also copy the x.com/i/broadcasts/… address',
    '普通帖子链接不是直播间，地址里要带 /broadcasts/。':
        'A regular post link is not a live room; the URL must contain /broadcasts/.',
    // —— 推流地址获取辅助 ——
    '如何获取推流地址': 'How to get your stream URL',
    '已填入推流地址': 'Stream endpoint filled in',
    '推流地址在你自己直播间后台的「开播设置」里：服务器地址填第一栏，推流码（串流密钥）填第二栏。整段复制回来粘贴检测，会自动拆开。':
        'Your stream endpoint is in your own channel dashboard under stream settings: server URL in the first field, stream key in the second. Paste the whole copied text and it will be split automatically.',
    '剪贴板是空的，先去直播间后台复制推流地址再回来。':
        'Clipboard is empty. Copy the stream endpoint from your channel dashboard first, then come back.',
    '已拆出服务器地址和推流码：{masked}':
        'Split into server URL and stream key: {masked}',
    '填入服务器与推流码': 'Fill in server and key',
    '这是服务器地址，还缺推流码。回开播后台把推流码（串流密钥）也复制过来。':
        'This is the server URL; the stream key is still missing. Copy the stream key from your dashboard too.',
    '先填入服务器地址': 'Fill in the server URL for now',
    '这像是一串推流码，还缺服务器地址。回开播后台把服务器地址也复制过来。':
        'This looks like a stream key; the server URL is still missing. Copy the server URL from your dashboard too.',
    '先填入推流码': 'Fill in the stream key for now',
    '没认出推流地址。推流地址形如 rtmp://服务器/应用名，推流码在自己直播间后台的开播设置里。':
        'Could not recognize a stream endpoint. It looks like rtmp://server/app, and the stream key is in your own channel dashboard stream settings.',
    '只用你自己账号的推流地址推流；推流码等同密码，不要分享给任何人，泄露后立即回后台重置。':
        'Only stream to your own account endpoint. The stream key is like a password: never share it, and reset it in the dashboard immediately if it leaks.',
    '哔哩哔哩推流': 'Bilibili streaming',
    '电脑浏览器打开哔哩哔哩直播中心，进入「我的直播间」':
        'Open the Bilibili live center in a desktop browser and go to My Live Room',
    '点「开播设置」，开播方式选「第三方推流」':
        'Open stream settings and choose third-party streaming',
    '页面会给出服务器地址和串流密钥（推流码），分别复制到这里两栏':
        'The page shows a server URL and stream key; copy them into the two fields here',
    '也可以把拼好的完整地址整段粘贴检测，会自动拆开':
        'You can also paste the combined full URL and it will be split automatically',
    '串流密钥每次开播可能刷新，推流失败先回后台重新复制；需要先开通直播权限。':
        'The stream key may refresh each session; if streaming fails, copy it again from the dashboard. Live permission must be enabled first.',
    '抖音推流': 'Douyin streaming',
    'rtmp://…（以开播后台显示为准）':
        'rtmp://… (as shown in your dashboard)',
    '电脑浏览器打开抖音创作者服务中心，登录自己的账号':
        'Open the Douyin creator center in a desktop browser and sign in to your own account',
    '进入「开播设置」，查看是否有第三方推流/网页开播入口':
        'Open stream settings and check for a third-party / web streaming entry',
    '有入口时页面会给出推流服务器地址和推流码，分别复制到这里两栏':
        'If available, the page shows a server URL and stream key; copy them into the two fields here',
    '抖音默认用直播伴侣开播，第三方推流需要账号开通相应权限；后台没有入口就是还没开通，本工具无法代开。':
        'Douyin normally streams via its Live Companion; third-party streaming needs account permission. No entry in the dashboard means it is not enabled, and this tool cannot enable it for you.',
    '快手推流': 'Kuaishou streaming',
    '电脑浏览器打开快手创作者中心，登录自己的账号':
        'Open the Kuaishou creator center in a desktop browser and sign in to your own account',
    '进入直播开播设置，查看第三方推流入口':
        'Open the live stream settings and check for a third-party streaming entry',
    '页面会给出推流服务器地址和推流码，分别复制到这里两栏':
        'The page shows a server URL and stream key; copy them into the two fields here',
    '没有第三方推流入口时只能用快手直播伴侣开播；权限以平台后台为准。':
        'Without a third-party entry, streaming is only via the Kuaishou Live Companion; permission is up to the platform dashboard.',
    'YouTube 推流': 'YouTube streaming',
    '电脑浏览器打开 YouTube Studio，点右上角「创建」→「直播」':
        'Open YouTube Studio in a desktop browser and click Create → Go live',
    '在直播控制面板的「直播设置」里找到流网址和流密钥':
        'In the live control room stream settings, find the stream URL and stream key',
    '流网址填服务器栏，流密钥填推流码栏':
        'Put the stream URL in the server field and the stream key in the key field',
    '流密钥不要公开，泄露后在同一页面重置；频道需要先开通直播功能。':
        'Never publish the stream key; reset it on the same page if it leaks. Live streaming must be enabled on the channel first.',
    'Twitch 推流': 'Twitch streaming',
    '电脑浏览器打开 Twitch 创作者仪表板，进入「设置」→「直播」':
        'Open the Twitch Creator Dashboard and go to Settings → Stream',
    '复制「主直播密钥」，填到推流码栏':
        'Copy the Primary Stream Key into the key field',
    '服务器栏填 rtmp://live.twitch.tv/app':
        'Put rtmp://live.twitch.tv/app in the server field',
    '直播密钥等同密码，不要截图分享；泄露后在同一页面重置。':
        'The stream key is like a password; never share screenshots of it, and reset it on the same page if it leaks.',
    '微信视频号推流': 'WeChat Channels streaming',
    'rtmp://…（以视频号助手显示为准）':
        'rtmp://… (as shown in Channels Assistant)',
    '电脑浏览器打开微信视频号助手，扫码登录自己的视频号':
        'Open WeChat Channels Assistant in a desktop browser and sign in to your own Channels account',
    '进入「直播」，选择推流开播（第三方推流）':
        'Open Live and choose stream-push broadcasting (third-party streaming)',
    '页面会给出推流地址和推流码，分别复制到这里两栏':
        'The page shows a stream URL and stream key; copy them into the two fields here',
    '需要先开通视频号直播权限；没有推流开播入口时先在助手里确认权限状态。':
        'Channels live permission must be enabled first; if there is no stream-push entry, check your permission status in the assistant.',
  };

  /// 语言词表注册表：key 是语言代码，value 是该语言的词表。
  /// 中文是原文，不需要词表。加新语言 = 加一张表 + 在此注册。
  static final Map<String, Map<String, String>> _tables = {'en': _en};

  /// 翻译入口：当前语言有词表就查表（缺条目回退中文原文），否则返回中文原文。
  /// named 参数用于替换 {placeholder}。
  static String tr(String key, [Map<String, String>? named]) {
    final table = _tables[lang];
    var text = table == null ? key : (table[key] ?? key);
    if (named != null) {
      named.forEach((k, v) => text = text.replaceAll('{$k}', v));
    }
    return text;
  }

  /// 根据系统语言初始化。非中文环境默认英文。
  static void initFromPlatform() {
    try {
      final loc = Platform.localeName.toLowerCase();
      lang = loc.startsWith('zh') ? 'zh' : 'en';
    } catch (_) {
      lang = 'zh';
    }
  }
}
