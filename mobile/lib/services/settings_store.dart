import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models.dart';

/// 设置与本地备份记录存储：
/// - 普通配置与已备份清单存 SharedPreferences
/// - 设备 Token 存系统安全存储（Android Keystore 加密），不明文落盘
class SettingsStore extends ChangeNotifier {
  SettingsStore._(this._prefs, this._secure, this._settings);

  final SharedPreferences _prefs;
  final FlutterSecureStorage _secure;
  AppSettings _settings;

  static const _tokenKey = 'device_token';

  AppSettings get settings => _settings;

  static Future<SettingsStore> load() async {
    final prefs = await SharedPreferences.getInstance();
    const secure = FlutterSecureStorage();
    var token = '';
    try {
      token = await secure.read(key: _tokenKey) ?? '';
    } catch (_) {
      token = '';
    }
    final backedUp = <String, int>{};
    final backedUpSha = <String, String>{};
    try {
      final raw = prefs.getString('backed_up');
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (v is num) backedUp[k.toString()] = v.toInt();
          });
        }
      }
      final rawSha = prefs.getString('backed_up_sha');
      if (rawSha != null && rawSha.isNotEmpty) {
        final decoded = jsonDecode(rawSha);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            final sha = v?.toString() ?? '';
            if (sha.isNotEmpty) backedUpSha[k.toString()] = sha;
          });
        }
      }
    } catch (_) {
      /* 记录损坏时从空清单开始，服务端仍会按 SHA-256 去重 */
    }
    final s = AppSettings(
      primaryUrl: prefs.getString('primary_url') ?? '',
      fallbackUrl: prefs.getString('fallback_url') ?? '',
      deviceToken: token,
      deviceId: prefs.getString('device_id') ?? '',
      deviceName: prefs.getString('device_name') ?? '我的 Android 手机',
      deviceModel: prefs.getString('device_model') ?? '',
      deviceUid: prefs.getString('device_uid') ?? '',
      serverName: prefs.getString('server_name') ?? '',
      chunkSize: prefs.getInt('chunk_size') ?? 8 * 1024 * 1024,
      autoBackup: prefs.getBool('auto_backup') ?? false,
      wifiOnly: prefs.getBool('wifi_only') ?? true,
      chargingOnly: prefs.getBool('charging_only') ?? false,
      lastBackupAt: prefs.getInt('last_backup_at') ?? 0,
      backedUp: backedUp,
      backedUpSha: backedUpSha,
    );
    return SettingsStore._(prefs, secure, s);
  }

  Future<void> update(AppSettings next) async {
    final tokenChanged = next.deviceToken != _settings.deviceToken;
    _settings = next;
    await _persist(tokenChanged: tokenChanged);
    notifyListeners();
  }

  Future<void> _persist({required bool tokenChanged}) async {
    final s = _settings;
    await _prefs.setString('primary_url', s.primaryUrl);
    await _prefs.setString('fallback_url', s.fallbackUrl);
    await _prefs.setString('device_id', s.deviceId);
    await _prefs.setString('device_name', s.deviceName);
    await _prefs.setString('device_model', s.deviceModel);
    await _prefs.setString('device_uid', s.deviceUid);
    await _prefs.setString('server_name', s.serverName);
    await _prefs.setInt('chunk_size', s.chunkSize);
    await _prefs.setBool('auto_backup', s.autoBackup);
    await _prefs.setBool('wifi_only', s.wifiOnly);
    await _prefs.setBool('charging_only', s.chargingOnly);
    await _prefs.setInt('last_backup_at', s.lastBackupAt);
    await _prefs.setString('backed_up', jsonEncode(s.backedUp));
    await _prefs.setString('backed_up_sha', jsonEncode(s.backedUpSha));
    if (tokenChanged) {
      if (s.deviceToken.isEmpty) {
        await _secure.delete(key: _tokenKey);
      } else {
        await _secure.write(key: _tokenKey, value: s.deviceToken);
      }
    }
  }

  /// 配对成功后保存（地址 + 设备 Token + 电脑名称）
  Future<void> savePairing({
    required String primaryUrl,
    required String fallbackUrl,
    required PairResult pair,
    required String deviceName,
    String deviceModel = '',
    String deviceUid = '',
  }) async {
    await update(_settings.copyWith(
      primaryUrl: primaryUrl,
      fallbackUrl: fallbackUrl,
      deviceToken: pair.deviceToken,
      deviceId: pair.deviceId,
      deviceName: deviceName,
      deviceModel: deviceModel,
      deviceUid: deviceUid,
      serverName: pair.serverName,
      chunkSize: pair.chunkSize,
    ));
  }

  /// 解除配对：清除设备 Token，保留本地备份记录（重新配对后无需重复上传）
  Future<void> clearPairing() async {
    await update(_settings.copyWith(deviceToken: '', deviceId: '', serverName: ''));
  }

  Future<void> markBackedUp(Map<String, int> entries, {String? sha256}) async {
    if (entries.isEmpty) return;
    final map = Map<String, int>.from(_settings.backedUp)..addAll(entries);
    final shaMap = Map<String, String>.from(_settings.backedUpSha);
    if (sha256 != null && sha256.isNotEmpty) {
      for (final key in entries.keys) {
        shaMap[key] = sha256;
      }
    }
    _settings = _settings.copyWith(backedUp: map, backedUpSha: shaMap);
    await _prefs.setString('backed_up', jsonEncode(map));
    await _prefs.setString('backed_up_sha', jsonEncode(shaMap));
    notifyListeners();
  }

  /// 删除本地已备份记录（清理手机原片后调用，避免残留记录）
  Future<void> removeBackedUpEntries(Iterable<String> keys) async {
    final drop = keys.toSet();
    if (drop.isEmpty) return;
    final map = Map<String, int>.from(_settings.backedUp)..removeWhere((k, _) => drop.contains(k));
    final shaMap = Map<String, String>.from(_settings.backedUpSha)..removeWhere((k, _) => drop.contains(k));
    if (map.length == _settings.backedUp.length && shaMap.length == _settings.backedUpSha.length) return;
    _settings = _settings.copyWith(backedUp: map, backedUpSha: shaMap);
    await _prefs.setString('backed_up', jsonEncode(map));
    await _prefs.setString('backed_up_sha', jsonEncode(shaMap));
    notifyListeners();
  }

  Future<void> clearLocalRecords() async {
    await update(_settings.copyWith(backedUp: <String, int>{}, backedUpSha: <String, String>{}, lastBackupAt: 0));
  }
}
