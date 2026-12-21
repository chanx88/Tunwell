import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tunwell_mobile/api/sync_api.dart';
import 'package:tunwell_mobile/models.dart';
import 'package:tunwell_mobile/services/settings_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 测试环境没有原生安全存储插件，用内存假实现替代（read 返回 null，write/delete 忽略）
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => null,
    );
  });

  group('手机型号设置', () {
    test('默认型号为空，copyWith 可设置并保留', () {
      final s = AppSettings();
      expect(s.deviceModel, '');
      final withModel = s.copyWith(deviceModel: 'Xiaomi 14');
      expect(withModel.deviceModel, 'Xiaomi 14');
      expect(withModel.copyWith(autoBackup: true).deviceModel, 'Xiaomi 14');
      expect(withModel.copyWith(deviceModel: 'Pixel 8 Pro').deviceModel, 'Pixel 8 Pro');
    });

    test('旧版本配置（没有型号字段）加载为空串', () async {
      SharedPreferences.setMockInitialValues({'device_name': '旧手机'});
      final store = await SettingsStore.load();
      expect(store.settings.deviceModel, '');
      expect(store.settings.deviceName, '旧手机');
    });

    test('配对保存型号后重新加载保持一致', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await SettingsStore.load();
      await store.savePairing(
        primaryUrl: 'http://192.168.1.5:9527',
        fallbackUrl: '',
        pair: PairResult(
          deviceId: 'd1',
          deviceToken: 'token-1',
          serverName: 'OldPC',
          version: '1.0.0',
          chunkSize: 8 * 1024 * 1024,
        ),
        deviceName: '我的手机',
        deviceModel: 'Xiaomi 14',
      );
      final reloaded = await SettingsStore.load();
      expect(reloaded.settings.deviceModel, 'Xiaomi 14');
      expect(reloaded.settings.deviceName, '我的手机');
      expect(reloaded.settings.deviceId, 'd1');
    });

    test('已配对设备可单独更新型号（无需重新配对）', () async {
      SharedPreferences.setMockInitialValues({'device_model': ''});
      final store = await SettingsStore.load();
      await store.update(store.settings.copyWith(deviceModel: 'Pixel 8 Pro'));
      final reloaded = await SettingsStore.load();
      expect(reloaded.settings.deviceModel, 'Pixel 8 Pro');
    });
  });

  group('同步请求上报手机型号', () {
    late HttpServer server;
    final requests = <Map<String, dynamic>>[];

    setUpAll(() async {
      // flutter_test 默认拦截所有 HTTP 请求，这里恢复真实的本机回环连接
      HttpOverrides.global = null;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        requests.add({
          'path': req.uri.path,
          'authorization': req.headers.value('authorization'),
          'model': req.headers.value('x-device-model'),
          'body': body.isEmpty ? null : jsonDecode(body),
        });
        req.response.headers.contentType = ContentType.json;
        if (req.uri.path == '/api/pair') {
          req.response.write(jsonEncode({
            'deviceId': 'dev-1',
            'deviceToken': 'tok-1',
            'serverName': 'TestPC',
            'version': '1.0.0',
            'chunkSize': 1024,
          }));
        } else {
          req.response.write(jsonEncode({
            'serverName': 'TestPC',
            'version': '1.0.0',
            'chunkSize': 1024,
            'fileCount': 0,
            'totalBytes': 0,
            'freeBytes': 1000,
          }));
        }
        await req.response.close();
      });
    });

    tearDownAll(() async {
      await server.close(force: true);
    });

    setUp(requests.clear);

    test('已配对设备请求携带 Authorization 与 X-Device-Model', () async {
      final api = SyncApi('http://127.0.0.1:${server.port}', token: 'tok', deviceModel: 'Xiaomi 14');
      final info = await api.me();
      expect(info.serverName, 'TestPC');
      expect(requests.single['authorization'], 'Bearer tok');
      expect(requests.single['model'], 'Xiaomi 14');
      api.close();
    });

    test('型号为空时不发送 X-Device-Model 头', () async {
      final api = SyncApi('http://127.0.0.1:${server.port}', token: 'tok', deviceModel: '');
      await api.me();
      expect(requests.single['model'], isNull);
      api.close();
    });

    test('配对请求体包含手机型号', () async {
      final api = SyncApi('http://127.0.0.1:${server.port}');
      final res = await api.pair('123456', '我的手机', deviceModel: 'Pixel 8 Pro');
      expect(res.deviceToken, 'tok-1');
      expect(res.chunkSize, 1024);
      expect(requests.single['body']['code'], '123456');
      expect(requests.single['body']['deviceName'], '我的手机');
      expect(requests.single['body']['deviceModel'], 'Pixel 8 Pro');
      api.close();
    });

    test('未取到型号时配对请求体不包含 deviceModel', () async {
      final api = SyncApi('http://127.0.0.1:${server.port}');
      await api.pair('123456', '我的手机');
      expect(requests.single['body'].containsKey('deviceModel'), isFalse);
      api.close();
    });
  });
}
