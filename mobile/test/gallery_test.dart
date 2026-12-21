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

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => null,
    );
  });

  group('已备份文件模型', () {
    test('解析文件条目与媒体类型', () {
      final img = BackedUpFile.fromJson({
        'fileId': 'f-1',
        'name': 'IMG_0001.jpg',
        'relPath': '2025/05/IMG_0001.jpg',
        'size': 12345,
        'sha256': 'a' * 64,
        'mime': 'image/jpeg',
        'mtime': 1700000000000,
        'deviceId': 'dev-1',
        'deviceName': '我的手机',
        'deviceModel': 'Xiaomi 14',
        'hasThumb': true,
        'backedUpAt': 1700000001000,
      });
      expect(img.id, 'f-1');
      expect(img.isVideo, isFalse);
      expect(img.hasThumb, isTrue);
      expect(img.modelLabel, 'Xiaomi 14');

      final vid = BackedUpFile.fromJson({
        'fileId': 'f-2',
        'name': 'VID_0001.mp4',
        'mime': 'video/mp4',
        'size': 999,
        'deviceModel': '',
        'hasThumb': false,
      });
      expect(vid.isVideo, isTrue);
      expect(vid.modelLabel, '未知型号');
      expect(vid.hasThumb, isFalse);
    });

    test('解析分页结果与来源统计', () {
      final page = FilePage.fromJson({
        'files': [
          {'fileId': 'a', 'name': 'a.jpg', 'mime': 'image/jpeg'},
          {'fileId': 'b', 'name': 'b.jpg', 'mime': 'image/jpeg'},
        ],
        'total': 8,
        'offset': 0,
        'limit': 2,
        'sources': [
          {'deviceId': 'dev-1', 'deviceName': '我的手机', 'deviceModel': 'Xiaomi 14', 'fileCount': 6},
          {'deviceId': 'dev-2', 'deviceName': '旧手机', 'deviceModel': '', 'fileCount': 2},
        ],
      });
      expect(page.items.length, 2);
      expect(page.total, 8);
      expect(page.sources.length, 2);
      expect(page.sources.first.deviceModel, 'Xiaomi 14');
      expect(FilePage.fromJson({}).items, isEmpty);
    });

    test('按手机型号合并来源（同型号多台手机合并，未知型号单独一组）', () {
      final groups = groupSourcesByModel([
        DeviceSource(deviceId: 'd1', deviceName: '手机A', deviceModel: 'Xiaomi 14', fileCount: 3),
        DeviceSource(deviceId: 'd2', deviceName: '手机B', deviceModel: 'Xiaomi 14', fileCount: 2),
        DeviceSource(deviceId: 'd3', deviceName: '旧手机', deviceModel: '', fileCount: 5),
        DeviceSource(deviceId: 'd4', deviceName: '手机C', deviceModel: 'Pixel 8 Pro', fileCount: 4),
      ]);
      expect(groups.length, 3);
      expect(groups.map((g) => g.label), containsAll(['Xiaomi 14', '未知型号', 'Pixel 8 Pro']));
      final xiaomi = groups.firstWhere((g) => g.model == 'Xiaomi 14');
      expect(xiaomi.fileCount, 5);
      expect(xiaomi.deviceNames, ['手机A', '手机B']);
      final unknown = groups.firstWhere((g) => g.model.isEmpty);
      expect(unknown.label, '未知型号');
      expect(unknown.fileCount, 5);
    });
  });

  group('设备标识与免配对重连', () {
    test('旧版本配置没有 device_uid 时为空串', () async {
      SharedPreferences.setMockInitialValues({'primary_url': 'http://192.168.1.5:9527'});
      final store = await SettingsStore.load();
      expect(store.settings.deviceUid, '');
    });

    test('配对保存设备标识后重新加载保持一致', () async {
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
          chunkSize: 1024,
        ),
        deviceName: '我的手机',
        deviceModel: 'Xiaomi 14',
        deviceUid: 'android-id-123',
      );
      final reloaded = await SettingsStore.load();
      expect(reloaded.settings.deviceUid, 'android-id-123');
    });
  });

  group('同步 API：免配对重连与文件列表参数', () {
    late HttpServer server;
    final requests = <Map<String, dynamic>>[];

    setUpAll(() async {
      HttpOverrides.global = null;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        requests.add({
          'method': req.method,
          'path': req.uri.path,
          'query': req.uri.queryParameters,
          'auth': req.headers.value('authorization'),
          'body': body.isEmpty ? null : jsonDecode(body),
        });
        req.response.headers.contentType = ContentType.json;
        if (req.uri.path == '/api/reauth' || req.uri.path == '/api/pair') {
          req.response.write(jsonEncode({
            'deviceId': 'dev-1',
            'deviceToken': 'tok-new',
            'serverName': 'TestPC',
            'version': '1.0.0',
            'chunkSize': 1024,
          }));
        } else if (req.uri.path == '/api/files') {
          req.response.write(jsonEncode({
            'files': [
              {'fileId': 'f1', 'name': 'a.jpg', 'mime': 'image/jpeg', 'deviceModel': 'Xiaomi 14', 'hasThumb': true},
            ],
            'total': 1,
            'offset': 0,
            'limit': 60,
            'sources': [
              {'deviceId': 'dev-1', 'deviceName': '手机', 'deviceModel': 'Xiaomi 14', 'fileCount': 1},
            ],
          }));
        } else {
          req.response.write(jsonEncode({'ok': true}));
        }
        await req.response.close();
      });
    });

    tearDownAll(() async {
      await server.close(force: true);
    });

    setUp(requests.clear);

    test('免配对重连提交设备标识与型号', () async {
      final api = SyncApi('http://127.0.0.1:${server.port}');
      final res = await api.reauth(deviceUid: 'android-id-123', deviceName: '我的手机', deviceModel: 'Xiaomi 14');
      expect(res.deviceToken, 'tok-new');
      final req = requests.single;
      expect(req['method'], 'POST');
      expect(req['path'], '/api/reauth');
      expect(req['body']['deviceUid'], 'android-id-123');
      expect(req['body']['deviceName'], '我的手机');
      expect(req['body']['deviceModel'], 'Xiaomi 14');
      api.close();
    });

    test('配对请求同时上报手机型号与设备标识', () async {
      final api = SyncApi('http://127.0.0.1:${server.port}');
      await api.pair('123456', '我的手机', deviceModel: 'Pixel 8 Pro', deviceUid: 'uid-9');
      final body = requests.single['body'];
      expect(body['code'], '123456');
      expect(body['deviceModel'], 'Pixel 8 Pro');
      expect(body['deviceUid'], 'uid-9');
      api.close();
    });

    test('文件列表按类型/型号分页查询并携带鉴权头', () async {
      final api = SyncApi('http://127.0.0.1:${server.port}', token: 'tok-1', deviceModel: 'Xiaomi 14');
      final page = await api.listFiles(limit: 30, offset: 60, type: 'image', model: 'Xiaomi 14');
      expect(page.items.single.id, 'f1');
      expect(page.sources.single.deviceModel, 'Xiaomi 14');
      final req = requests.single;
      expect(req['path'], '/api/files');
      expect(req['auth'], 'Bearer tok-1');
      expect(req['query']['limit'], '30');
      expect(req['query']['offset'], '60');
      expect(req['query']['type'], 'image');
      expect(req['query']['model'], 'Xiaomi 14');
      api.close();
    });

    test('未知型号筛选时 model 参数为空串而不是缺失', () async {
      final api = SyncApi('http://127.0.0.1:${server.port}', token: 'tok-1');
      await api.listFiles(type: 'video', model: '');
      final req = requests.single;
      expect(req['query'].containsKey('model'), isTrue);
      expect(req['query']['model'], '');
      expect(req['query']['type'], 'video');
      api.close();
    });

    test('媒体地址与鉴权头', () {
      final api = SyncApi('http://127.0.0.1:9527', token: 'tok-1', deviceModel: 'Xiaomi 14');
      expect(api.fileContentUrl('abc'), 'http://127.0.0.1:9527/api/files/abc/content');
      expect(api.fileThumbUrl('abc'), 'http://127.0.0.1:9527/api/files/abc/thumb');
      expect(api.authHeaders['Authorization'], 'Bearer tok-1');
      expect(api.authHeaders['X-Device-Model'], 'Xiaomi 14');
      api.close();
    });
  });
}
