import 'hls_recorder.dart';
import 'l10n.dart';

/// 对当前频道可执行的操作（录像/切片/下载/转推的可用性判定）。
enum ChannelFeature { record, clip, download, relay }

/// 合流频道（画面/声音分离）各操作的诚实门控。
///
/// 合流源的画面与声音是两条独立流：录像/切片/转推管线处理的是
/// 单条 HLS 流，硬做只会产出无声文件冒充成功，所以明确拦下
/// 并说明原因与替代路径；下载已接双轨合并管线（画面+声音
/// 分别下载、本地合并为带声音单文件，Pro），不再拦截。
/// 播放、截图、熄屏听不受影响。
/// 返回 null 表示可用；否则返回给用户看的说明（已本地化）。
String? channelFeatureBlockReason(StreamChannel c, ChannelFeature f) {
  if (!c.hasSeparateAudio) return null;
  switch (f) {
    case ChannelFeature.record:
      return S.tr(
          '这是合流播放源（画面与声音是两条流），录像只能录到无声画面，已拦下避免存出坏文件。截图可用；需要完整文件时点「下载」，合流下载会把画面与声音合并保存为带声音的文件（注册版）。');
    case ChannelFeature.clip:
      return S.tr('合流播放源（画面与声音分离）不支持切片；截图可用。');
    case ChannelFeature.download:
      // 双轨合并下载已落地（MergedPlayback FLV 合并 +
      // HLS 双路合流），Pro 门控在下载入口按 License 判定，
      // 这里不再拦截；合并失败如实报错，绝不产出无声文件。
      return null;
    case ChannelFeature.relay:
      return S.tr('合流播放源（画面与声音分离）不支持转推；转推目前支持 HLS 直播源。');
  }
}
