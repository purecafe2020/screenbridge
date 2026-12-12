import 'hls_recorder.dart';
import 'l10n.dart';

/// 对当前频道可执行的操作（录像/切片/下载/转推的可用性判定）。
enum ChannelFeature { record, clip, download, relay }

/// 合流频道（画面/声音分离）各操作的诚实门控。
///
/// 合流源的画面与声音是两条独立流：录像/切片/转推管线处理的是
/// 单条 HLS 流，整文件下载下到的也只是无声画面。硬做只会产出
/// 无声文件冒充成功，所以明确拦下并说明原因与替代路径；
/// 播放、截图、熄屏听不受影响。
/// 返回 null 表示可用；否则返回给用户看的说明（已本地化）。
String? channelFeatureBlockReason(StreamChannel c, ChannelFeature f) {
  if (!c.hasSeparateAudio) return null;
  switch (f) {
    case ChannelFeature.record:
      return S.tr(
          '这是合流播放源（画面与声音是两条流），录像只能录到无声画面，已拦下避免存出坏文件。截图可用；需要完整文件时，配置自建解析服务后重新解析可拿到音画合一的地址再下载。');
    case ChannelFeature.clip:
      return S.tr('合流播放源（画面与声音分离）不支持切片；截图可用。');
    case ChannelFeature.download:
      return S.tr(
          '这是合流播放源（画面与声音是两条流），整文件下载只能下到无声画面，已拦下避免存出坏文件。配置自建解析服务后重新解析，可拿到音画合一的地址再下载。');
    case ChannelFeature.relay:
      return S.tr('合流播放源（画面与声音分离）不支持转推；转推目前支持 HLS 直播源。');
  }
}
