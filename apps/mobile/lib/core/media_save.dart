import 'dart:io';
import 'dart:typed_data';

import 'package:gal/gal.dart';

import 'app_data.dart';

/// 把截图/录像明确保存到系统相册（相册名 ScreenBridge）。
///
/// 捕获时本来就会自动存一份到相册；这个入口解决的是「结果页上再明确
/// 存一次」的需求：不用为了留一份而被迫走分享流程。图片优先存当前
/// 预览字节（所见即所得，含水印状态），视频存原文件。
class MediaSave {
  MediaSave._();

  /// 返回是否保存成功；失败原因不外抛，界面上如实提示即可。
  static Future<bool> toAlbum({
    required String path,
    Uint8List? bytes,
    required bool isVideo,
  }) async {
    try {
      if (!await Gal.hasAccess()) await Gal.requestAccess();
      if (isVideo) {
        await Gal.putVideo(path, album: 'ScreenBridge');
        return true;
      }
      if (bytes != null) {
        final dir = await AppData.createTemp('sb_save_');
        final f = File(
          '${dir.path}${Platform.pathSeparator}save_${DateTime.now().millisecondsSinceEpoch}.png',
        );
        await f.writeAsBytes(bytes);
        await Gal.putImage(f.path, album: 'ScreenBridge');
      } else {
        await Gal.putImage(path, album: 'ScreenBridge');
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}
