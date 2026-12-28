import 'package:flutter/material.dart';

import '../core/version.dart';
import '../core/l10n.dart';

/// 关于页：应用定位、版本、发展历程。设置项已统一移到 [SettingsPage]。
class AboutPage extends StatelessWidget {
  const AboutPage({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    const version = appVersion;
    return Scaffold(
      appBar: AppBar(title: Text(S.tr('关于'))),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 32),
        children: [
          Center(
            child: Column(
              children: [
                Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Icon(Icons.tv, size: 40, color: cs.primary),
                ),
                const SizedBox(height: 12),
                const Text('ScreenBridge',
                    style:
                        TextStyle(fontWeight: FontWeight.bold, fontSize: 22)),
                const SizedBox(height: 4),
                Text(S.tr('版本 {v}', {'v': version}),
                    style: Theme.of(context).textTheme.bodyMedium),
              ],
            ),
          ),
          const SizedBox(height: 24),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                S.tr('把电视或大屏上的画面存下来。连上电视即可截图、录屏；有自己的直播源，也能直接录原画。电视端不用装任何应用。'),
                style: Theme.of(context).textTheme.bodyMedium,
                textAlign: TextAlign.center,
              ),
            ),
          ),
          const SizedBox(height: 24),
          Row(
            children: [
              Icon(Icons.history, size: 20, color: cs.primary),
              const SizedBox(width: 8),
              Text(S.tr('发展历程'),
                  style: Theme.of(context)
                      .textTheme
                      .titleMedium
                      ?.copyWith(fontWeight: FontWeight.w600)),
            ],
          ),
          const SizedBox(height: 12),
          ..._timeline.map((e) => _timelineTile(context, e, cs)),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(S.tr('使用边界'),
                      style: Theme.of(context).textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Text(
                    S.tr('仅供学习研究与自有版权、已获授权的内容使用。不破解、不绕过加密或版权保护，不用于侵犯他人隐私。'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Center(
            child: Text(
              S.tr('开源地址：github.com/purecafe2020/screenbridge'),
              style: Theme.of(context).textTheme.labelSmall,
            ),
          ),
        ],
      ),
    );
  }

  Widget _timelineTile(BuildContext context, _Milestone m, ColorScheme cs) {
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 58,
            child: Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                m.version,
                style: Theme.of(context)
                    .textTheme
                    .labelMedium
                    ?.copyWith(color: cs.primary, fontWeight: FontWeight.w600),
              ),
            ),
          ),
          SizedBox(
            width: 16,
            child: Column(
              children: [
                Container(
                  width: 10,
                  height: 10,
                  margin: const EdgeInsets.only(top: 4),
                  decoration: BoxDecoration(
                    color: cs.primary,
                    shape: BoxShape.circle,
                  ),
                ),
                Expanded(
                  child: Container(
                      width: 2, color: cs.primary.withValues(alpha: 0.3)),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(m.date,
                      style: Theme.of(context)
                          .textTheme
                          .labelSmall
                          ?.copyWith(color: cs.onSurfaceVariant)),
                  const SizedBox(height: 2),
                  Text(m.title,
                      style: const TextStyle(
                          fontWeight: FontWeight.w600, fontSize: 14)),
                  const SizedBox(height: 3),
                  Text(m.detail, style: Theme.of(context).textTheme.bodySmall),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Milestone {
  const _Milestone(this.version, this.date, this.title, this.detail);

  final String version;
  final String date;
  final String title;
  final String detail;
}

/// 时间线内容来自仓库真实的 tag 与提交历史。
final List<_Milestone> _timeline = [
  _Milestone('v0.4.0', '2026-12-04', S.tr('首个公开版'),
      S.tr('ADB 无线连接电视、截图、录屏、自动更新；同批加入源流录制与 Windows 桌面端。')),
  _Milestone('v0.5.0', '2026-12-05', S.tr('双端一起发'),
      S.tr('免责声明、连接指南、默认水印与分享全屏；Windows 端支持独立配对。')),
  _Milestone('v0.5.1', '2026-12-05', S.tr('修好自动更新'),
      S.tr('固定 Android 签名密钥，解决更新覆盖安装时的签名冲突。')),
  _Milestone('v0.5.2', '2026-12-05', S.tr('安全第一'),
      S.tr('密钥意外泄露后轮换签名；录像加缩略图预览与如实的保存提示。')),
  _Milestone('v0.5.3', '2026-12-05', S.tr('更好用、更轻'),
      S.tr('源流录制提升为主入口；APK 改为 arm64 单架构，体积从约 51MB 降到 19MB。')),
  _Milestone('v0.5.4', '2026-12-05', S.tr('源流看得见'),
      S.tr('源流录制加常驻预览区，点频道即出画面，可截图、可录视频；新增关于页与发展历程。')),
  _Milestone('v0.5.5', '2026-12-05', S.tr('截图更稳'),
      S.tr('源流取帧改从最新分段抓取，避免直播旧分段过期取不到画面；截图设为主操作。')),
  _Milestone('v0.6.0', '2026-12-05', S.tr('源流真正能播'),
      S.tr('源流内置开源播放器（libmpv），画面真正播放出来再决定截图或录像；播放/暂停/截图/录像集中到画面内，整页可滚动。')),
  _Milestone('v0.7.0', '2026-12-06', S.tr('中英双语与授权边界'),
      S.tr('全 App 中英双语、入口按语言切换优先级；频道分页每页20条；明确个人免费/商用需授权的许可边界。')),
  _Milestone('v0.7.1', '2026-12-06', S.tr('功能分层与注册版'),
      S.tr('个人免费版锁平台/网盘解析与水印自定义；注册码离线验签打通；注册版可改水印文字或关闭水印。')),
  _Milestone('v0.7.2', '2026-12-06', S.tr('接入 Gumroad 自动验证'),
      S.tr('国外注册码改走 Gumroad 联网验证，区分码无效与网络不通；国内码继续离线验签。')),
  _Milestone('v0.8.0', '2026-12-07', S.tr('商业化就绪'),
      S.tr('国内码联网激活一码限2台、卸载重装不占名额；全 App 中英双语补齐；新增客服邮箱；修正 Gumroad 商品 ID。')),
  _Milestone('v0.9.0', '2026-12-07', S.tr('国内可用与三合一'),
      S.tr('国内网络连不上时离线兜底激活；首页加设置入口、语言切换提速；源流改统一地址栏自动识别来源并给针对性引导。')),
  _Milestone('v0.10.0', '2026-12-07', S.tr('独立设置页'),
      S.tr('语言切换、授权、水印、客服统一进设置页，关于页只留应用信息与发展历程；release 构建强制固定签名，杜绝异签名安装包。')),
  _Milestone(
      'v0.11.0',
      '2026-12-08',
      S.tr('收尾细节'),
      S.tr(
          '源流地址历史留存、一键填回；设置里可选自定义保存目录（注册版）；录屏按时长分档：免费 30 秒、注册版直连 180 秒 / 源流不限时。')),
  _Milestone('v0.12.0', '2026-12-08', S.tr('分发为核心'),
      S.tr('新增分发工作台：选图/选视频→水印+文案卡片→一键分享→作品墙，默认分享后清理本地；注册版定时录制；频道收藏与搜索。')),
  _Milestone('v0.13.0', '2026-12-08', S.tr('渠道可见'),
      S.tr('分发加渠道网格：中文国内优先、英文海外优先，点平台拉起对应App或网页版；改为确认已发布后才归档清理本地。')),
  _Milestone(
      'v0.14.0',
      '2026-12-08',
      S.tr('一步到位与解析服务'),
      S.tr(
          '分发弹层合并：文案+选平台一步完成；声明目标包可见性（manifest queries），指定平台可真正直达；打开失败明确提示、素材兜底在相册与剪贴板；新增可选解析服务：兼容 /parser?url= 后端，网盘/平台分享链接贴上即换直链播放。')),
  _Milestone(
      'v0.14.1',
      '2026-12-08',
      S.tr('PC 端分发与解析路由修复'),
      S.tr(
          '修复配置解析服务后，无扩展名的播放列表被误送解析导致播不出（v0.14.0 回归；带凭据的列表不再发去第三方）；PC 端分享：成品图直接进剪贴板（聊天框 Ctrl+V 即发）、已装微信时自动拉起客户端。')),
  _Milestone(
      'v0.15.0',
      '2026-12-09',
      S.tr('安全与解析升级'),
      S.tr(
          '授权系统换 Ed25519 非对称签名，杜绝注册码伪造，旧码平滑过渡；HLS 录制支持 AES-128 加密流与 fMP4 格式、直播流按序号追踪、多段并发预取；应用内更新下载后先验 SHA-256 校验再安装；双平台并行构建发版。')),
  _Milestone('v0.15.1', '2026-12-09', S.tr('问题修复与稳定性改进'),
      S.tr('播放列表解析兼容更多格式，频道可用性探测更准；语言选择会被记住，重启不重置；分享流程细节修复。')),
  _Milestone(
      'v0.16.0',
      '2026-12-10',
      S.tr('解析下载与分享卡升级'),
      S.tr(
          '源流频道可整文件下载到本机（带防滥用安全限制）；分享卡三套新模板、署名改用自己的昵称；新增「我的」个人页；截图黑屏检测并引导改走解析；更新包下载位置明确并有设置入口。')),
  _Milestone('v0.16.1', '2026-12-10', S.tr('分享与解析体验改进'),
      S.tr('粘贴整段分享文案自动截出网址；分享卡日期可定制；更新包下载位置可选；新增自建解析后端引导；Pro 价格口径与购买页统一。')),
  _Milestone(
      'v0.16.2',
      '2026-12-11',
      S.tr('源流播放器化'),
      S.tr(
          '源流播放补齐完整播放器操作：全屏横屏、点画面出控制层（上下频道/进度/倍速）、双击快进快退、直播标记、播放常亮；捕获按钮移到窗口下方不挡画面；大屏自动双栏，左播放右频道。')),
  _Milestone(
      'v0.18.0',
      '2026-12-12',
      S.tr('熄屏播放、直播推流与切片'),
      S.tr(
          '源流可熄屏/后台播放（注册版，含睡眠定时、锁屏控制、断点续播）；电视画面可实时推到自己的直播间（免费，零安装、无音频）；解析到的直播流可转推到自己的 RTMP 地址（注册版，只转推有权分发的内容，首次需合规确认）；播放 HLS 直播时可一键切片最近约 60 秒进剪辑与分发。')),
  _Milestone(
      'v0.18.3',
      '2026-12-12',
      S.tr('首页改版'),
      S.tr(
          '首页去掉分发工作台（分享图片/视频），换成自建配置入口（带连接状态探活）与最近播放快捷；「源流录制」改名「源流解析·播放」。分发流程仍可从捕获结果与作品墙进入。')),
  _Milestone(
      'v0.19.0',
      '2026-12-12',
      S.tr('抖音 App 内解析'),
      S.tr(
          '贴抖音分享链接直接在 App 内解析播放：WebView 打开分享页、页面自行签名，提取页面暴露的播放地址，不依赖自建后端（服务端解析已被抖音风控封死）。登录墙/私密视频如实报错。网关对抖音风控返回专属提示，健康检查报告 Cookie 配置状态。')),
  _Milestone(
      'v0.20.0',
      '2026-12-12',
      S.tr('全平台解析、合流播放与无人推流'),
      S.tr(
          '解析覆盖 X/Facebook/Reddit/TikTok/快手/微博/小红书/西瓜/头条/学习强国等国内外平台（App 内 WebView 提取 + 自建解析服务兜底）；YouTube 分离音视频流真合流播放；循环播单无人推流直播、多通道同时推流、个人包装封面卡与片头片尾——源流解析 → 包装推流 → 无人直播一条链打通。')),
  _Milestone(
      'v0.20.x',
      '2026-12-12',
      S.tr('播放与录制可靠性修复'),
      S.tr(
          'YouTube 证书校验与合流黑屏缓冲、Windows 海外 CDN 缓冲与播放 403 自动换形态恢复、X 等独立音轨平台录制/切片/转推无声修复；日韩国际流媒体（TVer/ABEMA/NHK 等）经解析服务覆盖，DRM 平台如实引导；阶梯式播放引导、缓冲进度条与按时间段定时录制。')),
  _Milestone(
      'v0.20.8',
      '2026-12-12',
      S.tr('微信视频号 App 内解析'),
      S.tr(
          '贴视频号分享链接直接解析播放/下载：用自己的腾讯元宝登录态（官方登录页，Cookie 不出设备）换播放凭证，本机解密代理出明文 MP4。只解自己能看的公开内容，付费/私密不绕过。')),
  _Milestone(
      'v0.22.0',
      '2026-12-13',
      S.tr('界面改版与磁力入口'),
      S.tr(
          '全 App 换中性双主题（浅色默认、深色可选、跟随系统），首页四宫格（抓大屏/源流解析/播单推流/磁力），源流页地址栏单行化、动作格永不换行、频道列表同屏；分享面板预览为主角，平台按语言排序（微信/朋友圈分开），品牌只剩一行小字；磁力任务中心入口上线（功能即将推出，需自建服务器）。')),
  _Milestone(
      'v0.23.0',
      '2026-12-13',
      S.tr('磁力任务、声音备选链与智能填充'),
      S.tr(
          '磁力任务中心正式可用（注册版创建、查看免费，零配置）：引擎内置本机下载、边下边播，不用自建服务器；贴你自己的磁力链接（首次合规确认，做种分享率 1.0/24 小时自动停），选文件、看进度，已完成文件进媒体库播放；网关+qBittorrent 保留为可选高级项，加入播单推流排在后续版本。YouTube 等分离音轨声音失败时自动换备选声音格式/客户端/解析服务，仍失败如实报诊断，绝不静默无声。竖屏智能填充（模糊/镜像）用于封面图，配乐/配音 AAC 可循环铺到无声源推流；视频画面合成填充与有声源混音需要转码管线，当前如实提示不假装。')),
  _Milestone(
      'v0.25.0',
      '2026-12-15',
      S.tr('解析播放深度修复'),
      S.tr(
          '多平台深度测试后统一修复：点播中途断流同位置自动恢复、连播不再误跳集；探针通而播放器打不开时本地中转拉取；B站长合集全集可选、Facebook 预览流识别；播放器进度条常驻、清晰度/硬软解/音轨字幕可切；多档平台默认最高清晰度；合流双轨下载合并为带声音文件（注册版）；最近播放恢复频道列表与断点、直链过期自动重解析；YouTube 机器人检查时刷新游客身份重试并给出可执行出路。')),
  _Milestone(
      'v0.31.0',
      '2026-12-22',
      S.tr('YouTube 自己的账号登录解析'),
      S.tr(
          '游客解析被 YouTube 机器人检查拦截时，可在设置里用自己的账号登录（官方登录页，会话只留在 WebView，不读取/导出 Cookie），登录态仅作回退重试；游客优先不变，付费/私密/年龄限制不绕过。（2026-12-24 实测 Google 仍拦截 App 内登录，该入口已撤除，YouTube 改游客解析。）')),
  _Milestone(
      'v0.32.0',
      '2026-12-22',
      S.tr('热门国家地区专攻'),
      S.tr(
          '地址栏地球图标打开港台日韩新马泰七地区预设：港台新闻直播群、公共台入口、TVer/ABEMA/CHZZK/SOOP/meWATCH/Viu/iQIYI/WeTV/TrueID/LiTV 等平台识别补齐，付费电视抓屏指南；11 个平台可登录自己的账号（官方登录页，会话只留本机，不导出 Cookie），游客优先，付费/DRM 不绕。')),
  _Milestone(
      'v0.32.1',
      '2026-12-22',
      S.tr('地区预设审核修复'),
      S.tr(
          '新闻未直播如实提示（预检明确预告才拦、取不到 ID 放行兜底，不误报全客户端失败）；新闻直播候选逐个校验频道归属防串台，别家/点播跳过、校验不了如实提示不播错；首页类预设改引导弹窗不送首页解析；网关连接失败提示瘦身加 60 秒熔断；登录标记撞墙自清、弱信号收紧防假已登录。')),
  _Milestone('v0.32.2', '2026-12-22', S.tr('安卓编译修复'),
      S.tr('修复安卓 CI 编译类型错误（新闻直播候选空结果显式标注类型），同类写法全仓检查。')),
  _Milestone(
      'v0.32.3',
      '2026-12-23',
      S.tr('登录与签名修复'),
      S.tr('YouTube 及 11 个地区平台、X、Instagram 手机登录页改共享 Firefox 标识，避免被判嵌入式浏览器拦截，弹窗、返回键与 Cookie 落盘一并修复；安卓统一固定签名，覆盖安装不再因签名冲突被迫卸载丢数据。')),
  _Milestone(
      'v0.32.4',
      '2026-12-25',
      S.tr('全面做减法，点开即用'),
      S.tr(
          '撤除 Google/YouTube 登录入口（Google 拦截 App 内登录，YouTube 访客解析照常，地区平台自有账号登录保留）；撤除自建解析网关、手填代理设置与设置页推广入口，不用自建服务器、不用填地址/令牌/代理，解析全部在 App 内完成，系统代理自动检测保留；安卓分享改走系统面板，分享卡照旧。')),
  _Milestone(
      'v0.32.5',
      '2026-12-28',
      S.tr('配对分层引导与稳定性修复'),
      S.tr(
          '无设备时首页四步引导（同网络→开发者选项→无线调试→配对码），配对失败按错误分层排查，连接后显示电视架构与能力预检（32/64 位、旧安卓提示），手动连接预填上次 IP:端口；YouTube 频道直播候选标记归属以相邻 videoId 为界，无标记推荐位不再误收；Range 代理诊断计数同步更新，播放完成瞬间复制诊断不再读到上一块位置。')),
  _Milestone(
      'v0.32.6',
      '2026-12-29',
      S.tr('完全免费化'),
      S.tr(
          '原注册版（Pro）功能全部免费开放——平台/网盘解析、去水印/自定义水印、定时录制、熄屏播放、解析转推、磁力创建、合流下载、自定义保存目录、录屏时长放开，无需购买、无需输入授权码；设置页授权入口保留，文案为「当前完全免费，无需授权」；此前购买的授权码继续有效，已购用户权益不受影响。')),
];
