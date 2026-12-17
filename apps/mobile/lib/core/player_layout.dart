// 播放器画面比例与全屏方向（纯函数，2026-12-17 抖音全屏修复）。
//
// 根因：窗口写死 16/9，竖屏短视频被压成小画面；全屏写死横屏，
// 竖屏视频全屏后更小。按视频真实宽高决定窗口比例与方向。

// 视频宽高比；未知/异常回退 16/9，极端比例钳制防布局崩坏。
double videoAspectRatio(int? width, int? height) {
  if (width == null || height == null || width <= 0 || height <= 0) {
    return 16 / 9;
  }
  return (width / height).clamp(9 / 21, 21 / 9);
}

bool isPortraitVideo(int? width, int? height) =>
    width != null && height != null && width > 0 && height > width;

// 非全屏窗口比例：竖屏用竖比例（高度由外层 maxHeight 钳制），
// 横屏 16/9 附近用真实比例。
double playerWindowAspect(int? width, int? height) =>
    videoAspectRatio(width, height);
