import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// 缩略图大小上限：50KB。列表页只加载压缩后的缩略图，点击查看时再加载原图。
const int kThumbMaxBytes = 50 * 1024;

/// 把图片字节压缩为不超过 [maxBytes]（默认 50KB）的 JPEG 缩略图；无法解码时返回 null。
///
/// 先按最长边 [maxSide] 缩放，再逐档降低 JPEG 质量；仍然超出时继续缩小尺寸，
/// 直到满足上限（普通图片在第一、二档即可满足，不会继续降档）。
Uint8List? encodeThumbJpeg(
  Uint8List bytes, {
  int maxSide = 480,
  int quality = 72,
  int maxBytes = kThumbMaxBytes,
}) {
  try {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return null;
    final longest = decoded.width >= decoded.height ? decoded.width : decoded.height;

    const sideSteps = [480, 400, 320, 256, 192, 128, 96];
    final qualities = <int>{quality, 72, 60, 50, 40, 30, 22, 15}.where((q) => q <= quality).toList()
      ..sort((a, b) => b.compareTo(a));

    Uint8List? fallback;
    var lastSide = -1;
    for (final rawSide in sideSteps) {
      final side = rawSide > maxSide ? maxSide : rawSide;
      if (side == lastSide) continue;
      lastSide = side;
      final img.Image resized;
      if (longest <= side) {
        resized = decoded;
      } else if (decoded.width >= decoded.height) {
        resized = img.copyResize(decoded, width: side, interpolation: img.Interpolation.average);
      } else {
        resized = img.copyResize(decoded, height: side, interpolation: img.Interpolation.average);
      }
      for (final q in qualities) {
        final out = Uint8List.fromList(img.encodeJpg(resized, quality: q));
        if (out.length <= maxBytes) return out;
        fallback = out;
      }
      if (side <= 96) break;
    }
    return fallback;
  } catch (_) {
    return null;
  }
}
