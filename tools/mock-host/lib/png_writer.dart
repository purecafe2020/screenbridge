// 极简 PNG 编码器 + 动态测试图样生成。
//
// 为什么不用现成的图片库：mock-host 需要在零第三方依赖的前提下跑起来，
// 这样 CI 和贡献者 clone 后 `dart run` 就能用，不需要 `pub get` 拉一堆包。
//
// 输出：RGB、8bit、无隔行。zlib 用 dart:io 自带的 ZLibCodec。

import 'dart:io';
import 'dart:typed_data';

class PngWriter {
  /// 静态背景缓存（渐变 + 色条）。移动元素每帧重绘，避免重复算多项式。
  static final Map<String, Uint8List> _bgCache = {};

  /// 生成一帧动态测试图样。
  ///
  /// [seq] 决定移动竖条的位置，用来肉眼确认「画面真的在动」；
  /// [timestampMs] 会以大字形式画在左上角，便于核对是哪一帧。
  static Uint8List testPattern({
    required int width,
    required int height,
    required int seq,
    required int timestampMs,
  }) {
    final key = '${width}x$height';
    final bg = _bgCache.putIfAbsent(key, () => _buildBackground(width, height));

    // 拷一份背景（memcpy 级别，成本可忽略）
    final px = Uint8List.fromList(bg);

    // --- 移动竖条 ---
    final barW = (width * 0.02).round().clamp(6, 64);
    final barX = (seq * 13) % width;
    for (var x = barX; x < barX + barW && x < width; x++) {
      for (var y = 0; y < height; y++) {
        final i = (y * width + x) * 3;
        px[i] = 255;
        px[i + 1] = 235;
        px[i + 2] = 90;
      }
    }

    // --- 左上角信息块 ---
    final scale = (height / 180).round().clamp(2, 8); // 字号跟着分辨率走
    final pad = scale * 4;
    final lines = <String>[
      'SEQ $seq',
      _fmtTime(timestampMs),
    ];
    final blockW = lines
            .map((l) => l.length * (4 * scale))
            .reduce((a, b) => a > b ? a : b) +
        pad * 2;
    final blockH = lines.length * (6 * scale) + pad * 2;

    _fillRect(px, width, height, 0, 0, blockW, blockH, 12, 14, 22);

    var ty = pad;
    for (final line in lines) {
      var tx = pad;
      for (final ch in line.split('')) {
        _drawChar(px, width, height, tx, ty, scale, ch, 235, 240, 250);
        tx += 4 * scale;
      }
      ty += 6 * scale;
    }

    // --- 右下角分辨率标注的小方块（用于确认 scale 生效） ---
    final mark = scale * 6;
    _fillRect(px, width, height, width - mark - pad, height - mark - pad, mark,
        mark, 255, 90, 90);

    return _encodeRgbPng(width, height, px);
  }

  // -------------------------------------------------------------------------
  // 背景
  // -------------------------------------------------------------------------

  static Uint8List _buildBackground(int w, int h) {
    final px = Uint8List(w * h * 3);
    for (var y = 0; y < h; y++) {
      final vy = y / h;
      for (var x = 0; x < w; x++) {
        final vx = x / w;
        final i = (y * w + x) * 3;
        // 深蓝 -> 青 的斜向渐变
        px[i] = (14 + 26 * vx + 10 * vy).round();
        px[i + 1] = (20 + 60 * vy + 20 * vx).round();
        px[i + 2] = (34 + 70 * (1 - vy * 0.6) + 25 * vx).round();
      }
    }

    // 中部 8 段色条：用来核对色彩是否失真
    final barTop = (h * 0.62).round();
    final barH = (h * 0.10).round();
    const colors = [
      [255, 255, 255],
      [255, 235, 59],
      [0, 230, 200],
      [0, 220, 100],
      [80, 120, 255],
      [190, 90, 255],
      [255, 70, 70],
      [20, 20, 20],
    ];
    final segW = (w / colors.length).round();
    for (var s = 0; s < colors.length; s++) {
      final c = colors[s];
      for (var y = barTop; y < barTop + barH && y < h; y++) {
        for (var x = s * segW; x < (s + 1) * segW && x < w; x++) {
          final i = (y * w + x) * 3;
          px[i] = c[0];
          px[i + 1] = c[1];
          px[i + 2] = c[2];
        }
      }
    }
    return px;
  }

  // -------------------------------------------------------------------------
  // 绘制
  // -------------------------------------------------------------------------

  static void _fillRect(Uint8List px, int w, int h, int x0, int y0, int rw,
      int rh, int r, int g, int b) {
    for (var y = y0; y < y0 + rh && y < h; y++) {
      if (y < 0) continue;
      for (var x = x0; x < x0 + rw && x < w; x++) {
        if (x < 0) continue;
        final i = (y * w + x) * 3;
        px[i] = r;
        px[i + 1] = g;
        px[i + 2] = b;
      }
    }
  }

  /// 3x5 点阵字体，只覆盖数字、大写字母与少数符号。
  static const Map<String, List<int>> _glyphs = {
    '0': [0x7, 0x5, 0x5, 0x5, 0x7],
    '1': [0x2, 0x6, 0x2, 0x2, 0x7],
    '2': [0x7, 0x1, 0x7, 0x4, 0x7],
    '3': [0x7, 0x1, 0x7, 0x1, 0x7],
    '4': [0x5, 0x5, 0x7, 0x1, 0x1],
    '5': [0x7, 0x4, 0x7, 0x1, 0x7],
    '6': [0x7, 0x4, 0x7, 0x5, 0x7],
    '7': [0x7, 0x1, 0x1, 0x1, 0x1],
    '8': [0x7, 0x5, 0x7, 0x5, 0x7],
    '9': [0x7, 0x5, 0x7, 0x1, 0x7],
    'S': [0x7, 0x4, 0x7, 0x1, 0x7],
    'E': [0x7, 0x4, 0x6, 0x4, 0x7],
    'Q': [0x7, 0x5, 0x5, 0x7, 0x1],
    'T': [0x7, 0x2, 0x2, 0x2, 0x2],
    ':': [0x0, 0x2, 0x0, 0x2, 0x0],
    '.': [0x0, 0x0, 0x0, 0x0, 0x2],
    '-': [0x0, 0x0, 0x7, 0x0, 0x0],
    ' ': [0x0, 0x0, 0x0, 0x0, 0x0],
  };

  static void _drawChar(Uint8List px, int w, int h, int x0, int y0, int scale,
      String ch, int r, int g, int b) {
    final glyph = _glyphs[ch.toUpperCase()] ?? _glyphs[' ']!;
    for (var row = 0; row < 5; row++) {
      final bits = glyph[row];
      for (var col = 0; col < 3; col++) {
        if ((bits & (0x4 >> col)) == 0) continue;
        _fillRect(px, w, h, x0 + col * scale, y0 + row * scale, scale, scale,
            r, g, b);
      }
    }
  }

  static String _fmtTime(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(d.hour)}:${two(d.minute)}:${two(d.second)}.${(d.millisecond ~/ 100)}';
  }

  // -------------------------------------------------------------------------
  // PNG 封装
  // -------------------------------------------------------------------------

  static Uint8List _encodeRgbPng(int w, int h, Uint8List rgb) {
    // 每行前置一个 filter byte(0)
    final raw = Uint8List(h * (1 + w * 3));
    var o = 0;
    for (var y = 0; y < h; y++) {
      raw[o++] = 0;
      raw.setRange(o, o + w * 3, rgb, y * w * 3);
      o += w * 3;
    }

    final idat = ZLibCodec(level: 3).encode(raw);

    final out = BytesBuilder(copy: false)
      ..add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);

    // IHDR
    final ihdr = Uint8List(13);
    final bd = ByteData.view(ihdr.buffer);
    bd.setUint32(0, w);
    bd.setUint32(4, h);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 2; // color type: truecolor RGB
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter
    ihdr[12] = 0; // interlace
    _chunk(out, 'IHDR', ihdr);
    _chunk(out, 'IDAT', Uint8List.fromList(idat));
    _chunk(out, 'IEND', Uint8List(0));

    return out.takeBytes();
  }

  static void _chunk(BytesBuilder out, String type, Uint8List data) {
    final len = ByteData(4)..setUint32(0, data.length);
    out.add(len.buffer.asUint8List());

    final typeBytes = Uint8List.fromList(type.codeUnits);
    out.add(typeBytes);
    if (data.isNotEmpty) out.add(data);

    final crcInput = Uint8List(typeBytes.length + data.length)
      ..setRange(0, typeBytes.length, typeBytes)
      ..setRange(typeBytes.length, typeBytes.length + data.length, data);

    final crc = ByteData(4)..setUint32(0, _crc32(crcInput));
    out.add(crc.buffer.asUint8List());
  }

  static final Uint32List _crcTable = _buildCrcTable();

  static Uint32List _buildCrcTable() {
    final table = Uint32List(256);
    for (var n = 0; n < 256; n++) {
      var c = n;
      for (var k = 0; k < 8; k++) {
        c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
      }
      table[n] = c;
    }
    return table;
  }

  static int _crc32(Uint8List data) {
    var c = 0xFFFFFFFF;
    for (final byte in data) {
      c = _crcTable[(c ^ byte) & 0xFF] ^ (c >> 8);
    }
    return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }
}
