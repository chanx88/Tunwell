import 'settings_store.dart';
import 'native_bridge.dart';

/// 读取并缓存手机型号（配对/连接时上报给电脑端）
Future<String> ensureDeviceModel(SettingsStore store) async {
  final cur = store.settings.deviceModel;
  if (cur.isNotEmpty) return cur;
  final model = await NativeBridge.deviceModel();
  if (model.isNotEmpty) {
    await store.update(store.settings.copyWith(deviceModel: model));
  }
  return model;
}

/// 读取并缓存设备稳定标识（Android ID）：同一台手机重装/换地址时免配对重连
Future<String> ensureDeviceUid(SettingsStore store) async {
  final cur = store.settings.deviceUid;
  if (cur.isNotEmpty) return cur;
  final uid = await NativeBridge.deviceUid();
  if (uid.isNotEmpty) {
    await store.update(store.settings.copyWith(deviceUid: uid));
  }
  return uid;
}
