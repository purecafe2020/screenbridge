import 'dart:typed_data';

/// ISAAC64 流密码（Bob Jenkins 的 ISAAC 64 位变体）+ 微信视频号
/// 文件头解密。
///
/// 视频号 CDN 上的 MP4 前 [wxChannelsEncLimit] 字节被 ISAAC64
/// keystream XOR 加密，密钥是 feed 接口返回给已授权会话的
/// decodeKey（uint64）；其余部分是明文。decodeKey 为 0 表示
/// 该视频未加密（多数公开视频如此），解密为 no-op。
///
/// 种子约定（与腾讯官方播放页 WASM 一致）：seed[0]=decodeKey，
/// seed[1..255]=0，黄金常数初始化 + 两轮 fill + 一轮 isaac()；
/// 输出按 randCnt 从 255 递减取，64 位输出按大端拆成 8 字节
/// keystream。已用公开黄金向量校验（见 test/wechat_channels_test.dart）。
///
/// Dart int 是 64 位有符号且溢出回绕，正好承载 uint64 位模式；
/// 逻辑右移用 >>>，索引提取用 & 0xFF，不做有符号比较。
class Isaac64 {
  Isaac64(int encKey) {
    _init(encKey);
  }

  static const int _golden = 0x9e3779b97f4a7c13;

  final List<int> _seed = List<int>.filled(256, 0);
  final List<int> _mm = List<int>.filled(256, 0);
  int _aa = 0;
  int _bb = 0;
  int _cc = 0;
  int _randCnt = 255;

  void _init(int encKey) {
    var s = List<int>.filled(8, _golden);
    _seed[0] = encKey;
    for (var i = 0; i < 4; i++) {
      s = _mix(s);
    }
    void fill(List<int> src) {
      for (var i = 0; i < 256; i += 8) {
        for (var j = 0; j < 8; j++) {
          s[j] += src[i + j];
        }
        s = _mix(s);
        for (var j = 0; j < 8; j++) {
          _mm[i + j] = s[j];
        }
      }
    }

    fill(_seed);
    fill(_mm);
    _isaac();
  }

  static List<int> _mix(List<int> s) {
    var a = s[0], b = s[1], c = s[2], d = s[3];
    var e = s[4], f = s[5], g = s[6], h = s[7];
    a -= e;
    f ^= h >>> 9;
    h += a;
    b -= f;
    g ^= a << 9;
    a += b;
    c -= g;
    h ^= b >>> 23;
    b += c;
    d -= h;
    a ^= c << 15;
    c += d;
    e -= a;
    b ^= d >>> 14;
    d += e;
    f -= b;
    c ^= e << 20;
    e += f;
    g -= c;
    d ^= f >>> 17;
    f += g;
    h -= d;
    e ^= g << 14;
    g += h;
    return [a, b, c, d, e, f, g, h];
  }

  void _isaac() {
    _cc += 1;
    _bb += _cc;
    var aa = _aa;
    var bb = _bb;
    for (var i = 0; i < 256; i++) {
      switch (i % 4) {
        case 0:
          aa = ~(aa ^ (aa << 21));
          break;
        case 1:
          aa ^= aa >>> 5;
          break;
        case 2:
          aa ^= aa << 12;
          break;
        default:
          aa ^= aa >>> 33;
          break;
      }
      aa += _mm[(i + 128) % 256];
      final x = _mm[i];
      final y = _mm[(x >>> 3) & 0xFF] + aa + bb;
      _mm[i] = y;
      bb = _mm[(y >>> 11) & 0xFF] + x;
      _seed[i] = bb;
    }
    _aa = aa;
    _bb = bb;
  }

  /// 下一个 64 位输出（位模式，可能是负数）。
  int next() {
    final result = _seed[_randCnt];
    if (_randCnt == 0) {
      _isaac();
      _randCnt = 255;
    } else {
      _randCnt--;
    }
    return result;
  }

  /// 生成 [n] 字节 keystream（64 位输出大端拆分）。
  Uint8List keystream(int n) {
    final out = Uint8List(n);
    var i = 0;
    while (i < n) {
      final v = next();
      for (var j = 0; j < 8 && i + j < n; j++) {
        out[i + j] = (v >>> (56 - 8 * j)) & 0xFF;
      }
      i += 8;
    }
    return out;
  }
}

/// 视频号加密区长度：文件前 128 KiB。
const int wxChannelsEncLimit = 131072;

/// 就地解密 [buf] 的加密前缀（XOR keystream，加密/解密同一操作）。
/// [key] 为 0（未加密）或 buf 为空时 no-op；只动前
/// min(buf.length, encLimit) 字节，其余原样。
void wxDecryptPrefix(Uint8List buf, int key,
    {int encLimit = wxChannelsEncLimit}) {
  final n = buf.length < encLimit ? buf.length : encLimit;
  if (n == 0 || key == 0) return;
  final ks = Isaac64(key).keystream(n);
  for (var i = 0; i < n; i++) {
    buf[i] ^= ks[i];
  }
}
