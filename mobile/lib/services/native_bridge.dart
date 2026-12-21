import 'package:flutter/services.dart';

/// 调用 Android 原生能力（MainActivity.kt 中的 MethodChannel）
class NativeBridge {
  static const MethodChannel _channel = MethodChannel('tunwell/native');

  /// 是否正在充电（自动备份「仅充电时」条件使用）
  static Future<bool> isCharging() async {
    try {
      return await _channel.invokeMethod<bool>('isCharging') ?? false;
    } catch (_) {
      return false;
    }
  }
}
