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

  /// 手机型号（如 "Xiaomi 14"），配对时上报给电脑端用于按手机名/型号过滤备份文件
  static Future<String> deviceModel() async {
    try {
      return (await _channel.invokeMethod<String>('deviceModel')) ?? '';
    } catch (_) {
      return '';
    }
  }
}
