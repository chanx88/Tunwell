import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tunwell_mobile/models.dart';
import 'package:tunwell_mobile/services/backup_repository.dart';
import 'package:tunwell_mobile/services/cleanup_service.dart';
import 'package:tunwell_mobile/services/settings_store.dart';

BackedUpFile _remoteFile({
  String id = 'f1',
  String name = 'IMG_0001.jpg',
  int size = 1000,
  String sha256 = '',
  String deviceId = 'dev-1',
}) {
  return BackedUpFile(
    id: id,
    name: name,
    relPath: '2025/05/$name',
    size: size,
    sha256: sha256,
    mime: 'image/jpeg',
    mtime: 1700000000000,
    deviceId: deviceId,
    deviceName: '我的手机',
    deviceModel: 'Xiaomi 14',
    backedUpAt: 1700000001000,
    hasThumb: true,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => null,
    );
  });

  group('清理原片：电脑端备份核对', () {
    test('去掉电脑端重名追加的 (n) 后缀，保留扩展名', () {
      expect(normalizeBackupName('IMG_0001.jpg'), 'IMG_0001.jpg');
      expect(normalizeBackupName('IMG_0001 (1).jpg'), 'IMG_0001.jpg');
      expect(normalizeBackupName('VID_2025 (12).mp4'), 'VID_2025.mp4');
      expect(normalizeBackupName('无扩展名 (2)'), '无扩展名');
      expect(normalizeBackupName('  a (1).png  '), 'a.png');
    });

    test('有 SHA-256 时按哈希精确匹配（电脑端改名也能对上）', () {
      final index = RemoteBackupIndex.fromFiles([
        _remoteFile(name: 'IMG_0001 (1).jpg', size: 1000, sha256: 'AA' * 32),
      ]);
      expect(index.matches(name: 'IMG_0001.jpg', size: 1000, sha256: 'aa' * 32), isTrue);
      expect(index.matches(name: 'IMG_0001.jpg', size: 1000, sha256: 'bb' * 32), isFalse);
      // 哈希对不上时不回退到文件名匹配，避免同名的其他文件被误删
      expect(index.matches(name: 'IMG_0001 (1).jpg', size: 1000, sha256: 'bb' * 32), isFalse);
    });

    test('旧备份记录没有 SHA-256 时按规范化文件名 + 大小匹配', () {
      final index = RemoteBackupIndex.fromFiles([
        _remoteFile(name: 'IMG_0001 (1).jpg', size: 1000, sha256: 'aa' * 32),
        _remoteFile(id: 'f2', name: 'VID_0001.mp4', size: 9000, sha256: ''),
      ]);
      expect(index.matches(name: 'IMG_0001.jpg', size: 1000), isTrue);
      expect(index.matches(name: 'IMG_0001.jpg', size: 999), isFalse);
      expect(index.matches(name: 'VID_0001.mp4', size: 9000), isTrue);
      expect(index.matches(name: 'IMG_0001.jpg', size: 1000, sha256: ''), isTrue);
    });

    test('只认可本机设备上传的备份', () {
      final index = RemoteBackupIndex.fromFiles([
        _remoteFile(name: 'IMG_0001.jpg', size: 1000, deviceId: 'other-device'),
        _remoteFile(id: 'f2', name: 'IMG_0002.jpg', size: 2000, deviceId: 'dev-1'),
      ], deviceId: 'dev-1');
      expect(index.matches(name: 'IMG_0001.jpg', size: 1000), isFalse);
      expect(index.matches(name: 'IMG_0002.jpg', size: 2000), isTrue);
    });

    test('未记录设备 ID 时不按设备过滤（兼容旧配对数据）', () {
      final index = RemoteBackupIndex.fromFiles([
        _remoteFile(name: 'IMG_0001.jpg', size: 1000, deviceId: 'dev-9'),
      ]);
      expect(index.matches(name: 'IMG_0001.jpg', size: 1000), isTrue);
    });

    test('本地没有已备份记录时不扫描相册', () async {
      final index = RemoteBackupIndex.fromFiles([]);
      final scan = await scanBackedUpAssets(
        backedUp: const {},
        backedUpSha: const {},
        remote: index,
      );
      expect(scan.items, isEmpty);
      expect(scan.unverifiedCount, 0);
      expect(scan.staleKeys, isEmpty);
    });

    test('匹配时返回电脑端对应的备份文件，供双端删除使用', () {
      final f1 = _remoteFile(id: 'f1', name: 'IMG_0001 (1).jpg', size: 1000, sha256: 'aa' * 32);
      final f2 = _remoteFile(id: 'f2', name: 'VID_0001.mp4', size: 9000, sha256: 'bb' * 32);
      final index = RemoteBackupIndex.fromFiles([f1, f2]);

      final matched = index.matchFiles(name: 'IMG_0001.jpg', size: 1000, sha256: 'aa' * 32);
      expect(matched.map((f) => f.id), ['f1']);
      expect(index.matchFiles(name: 'IMG_0001.jpg', size: 1000, sha256: 'cc' * 32), isEmpty);
      expect(index.matchFiles(name: 'VID_0001.mp4', size: 9000).map((f) => f.id), ['f2']);
      expect(index.matchFiles(name: 'VID_0001.mp4', size: 1), isEmpty);
    });

    test('匹配电脑端文件时同样只认本机设备的备份', () {
      final other = _remoteFile(id: 'f1', name: 'IMG_0001.jpg', size: 1000, sha256: 'aa' * 32, deviceId: 'other-device');
      final mine = _remoteFile(id: 'f2', name: 'IMG_0002.jpg', size: 2000, sha256: 'bb' * 32, deviceId: 'dev-1');
      final index = RemoteBackupIndex.fromFiles([other, mine], deviceId: 'dev-1');
      expect(index.matchFiles(name: 'IMG_0001.jpg', size: 1000, sha256: 'aa' * 32), isEmpty);
      expect(index.matchFiles(name: 'IMG_0002.jpg', size: 2000, sha256: 'bb' * 32).map((f) => f.id), ['f2']);
    });
  });

  group('删除电脑端备份：反向匹配手机原片', () {
    test('解析本地备份记录 key', () {
      expect(parseAssetKey('1000000018:1700000000000'), (assetId: '1000000018', modifiedMillis: 1700000000000));
      expect(parseAssetKey('a:b:123'), (assetId: 'a:b', modifiedMillis: 123));
      expect(parseAssetKey('no-colon'), isNull);
      expect(parseAssetKey(':123'), isNull);
      expect(parseAssetKey('a1:abc'), isNull);
      expect(parseAssetKey('a1:'), isNull);
    });

    test('有 SHA-256 时按哈希匹配到手机原片记录', () {
      final f = _remoteFile(id: 'f1', name: 'IMG_0001 (1).jpg', size: 1000, sha256: 'aa' * 32);
      final matches = matchLocalRecords(
        remoteFiles: [f],
        backedUp: {'a1:100': 1, 'a2:200': 2},
        backedUpSha: {'a1:100': 'bb' * 32, 'a2:200': 'aa' * 32},
      );
      expect(matches.length, 1);
      expect(matches.single.remote.id, 'f1');
      expect(matches.single.key, 'a2:200');
      expect(matches.single.assetId, 'a2');
    });

    test('本地有 SHA-256 但哈希对不上时，不回退到文件名匹配', () {
      final f = _remoteFile(id: 'f1', name: 'IMG_0001.jpg', size: 1000, sha256: 'aa' * 32);
      final matches = matchLocalRecords(
        remoteFiles: [f],
        backedUp: {'a1:100': 1},
        backedUpSha: {'a1:100': 'bb' * 32},
        localFiles: {'a1:100': (name: 'IMG_0001.jpg', size: 1000)},
      );
      expect(matches, isEmpty);
    });

    test('本地旧记录没有 SHA-256 时按规范化文件名 + 大小匹配', () {
      final f = _remoteFile(id: 'f1', name: 'IMG_0001 (2).jpg', size: 1000, sha256: 'aa' * 32);
      final matches = matchLocalRecords(
        remoteFiles: [f],
        backedUp: {'a1:100': 1, 'a2:200': 2},
        backedUpSha: const {},
        localFiles: {
          'a1:100': (name: 'IMG_0001.jpg', size: 1000),
          'a2:200': (name: 'IMG_0001.jpg', size: 999),
        },
      );
      expect(matches.length, 1);
      expect(matches.single.key, 'a1:100');
      expect(matches.single.assetId, 'a1');
    });

    test('同一个手机原片不会被多个电脑端文件重复匹配', () {
      final f1 = _remoteFile(id: 'f1', name: 'IMG_0001.jpg', size: 1000, sha256: 'aa' * 32);
      final f2 = _remoteFile(id: 'f2', name: 'IMG_0001.jpg', size: 1000, sha256: 'aa' * 32);
      final matches = matchLocalRecords(
        remoteFiles: [f1, f2],
        backedUp: {'a1:100': 1},
        backedUpSha: {'a1:100': 'aa' * 32},
      );
      expect(matches.length, 1);
      expect(matches.single.remote.id, 'f1');
    });

    test('没有对应本地记录时不匹配，避免误删手机上的文件', () {
      final f = _remoteFile(id: 'f1', name: 'IMG_0001.jpg', size: 1000, sha256: 'aa' * 32);
      expect(
        matchLocalRecords(
          remoteFiles: [f],
          backedUp: {'a1:100': 1},
          backedUpSha: {'a1:100': 'bb' * 32},
        ),
        isEmpty,
      );
      expect(matchLocalRecords(remoteFiles: [f], backedUp: const {}, backedUpSha: const {}), isEmpty);
      expect(matchLocalRecords(remoteFiles: const [], backedUp: {'a1:100': 1}, backedUpSha: const {}), isEmpty);
    });

    test('没有本地记录时 matchLocalAssets 不访问相册直接返回空', () async {
      var loaded = 0;
      final result = await matchLocalAssets(
        remoteFiles: [_remoteFile(id: 'f1', sha256: 'aa' * 32)],
        backedUp: const {},
        backedUpSha: const {},
        loadAsset: (id) async {
          loaded++;
          return null;
        },
      );
      expect(result, isEmpty);
      expect(loaded, 0);
    });
  });

  group('清理原片：本地备份记录', () {
    test('备份成功时保存 SHA-256，重新加载仍保留', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await SettingsStore.load();
      await store.markBackedUp({'a1:100': 1700000000000}, sha256: 'cc' * 32);

      final reloaded = await SettingsStore.load();
      expect(reloaded.settings.backedUp['a1:100'], 1700000000000);
      expect(reloaded.settings.backedUpSha['a1:100'], 'cc' * 32);
    });

    test('旧版本没有 backed_up_sha 也能正常加载', () async {
      SharedPreferences.setMockInitialValues({
        'backed_up': jsonEncode({'a1:100': 1700000000000}),
      });
      final store = await SettingsStore.load();
      expect(store.settings.backedUp['a1:100'], 1700000000000);
      expect(store.settings.backedUpSha, isEmpty);
    });

    test('清理后删除对应的备份记录与哈希，不影响其他文件', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await SettingsStore.load();
      await store.markBackedUp({'a1:100': 1, 'a2:200': 2}, sha256: 'aa' * 32);
      await store.markBackedUp({'a3:300': 3}, sha256: 'bb' * 32);

      await store.removeBackedUpEntries(['a1:100', 'a3:300']);

      final reloaded = await SettingsStore.load();
      expect(reloaded.settings.backedUp.keys, ['a2:200']);
      expect(reloaded.settings.backedUpSha.keys, ['a2:200']);
      expect(reloaded.settings.backedUpSha['a2:200'], 'aa' * 32);
    });

    test('清除本地记录同时清空哈希', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await SettingsStore.load();
      await store.markBackedUp({'a1:100': 1}, sha256: 'aa' * 32);
      await store.clearLocalRecords();
      final reloaded = await SettingsStore.load();
      expect(reloaded.settings.backedUp, isEmpty);
      expect(reloaded.settings.backedUpSha, isEmpty);
    });
  });

  group('清理原片：分页拉取电脑端全部备份', () {
    late HttpServer server;
    final offsets = <int>[];

    setUp(() async {
      offsets.clear();
      HttpOverrides.global = null;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final offset = int.tryParse(req.uri.queryParameters['offset'] ?? '0') ?? 0;
        offsets.add(offset);
        req.response.headers.contentType = ContentType.json;
        final files = <Map<String, dynamic>>[];
        if (offset == 0) {
          files.add({
            'fileId': 'f1',
            'name': 'a.jpg',
            'size': 100,
            'sha256': 'aa' * 32,
            'deviceId': 'dev-1',
            'mime': 'image/jpeg',
          });
          files.add({
            'fileId': 'f2',
            'name': 'b.jpg',
            'size': 200,
            'sha256': 'bb' * 32,
            'deviceId': 'dev-1',
            'mime': 'image/jpeg',
          });
        } else if (offset == 2) {
          files.add({
            'fileId': 'f3',
            'name': 'c.jpg',
            'size': 300,
            'sha256': 'cc' * 32,
            'deviceId': 'dev-1',
            'mime': 'image/jpeg',
          });
        }
        req.response.write(jsonEncode({
          'files': files,
          'total': 3,
          'offset': offset,
          'limit': 2,
          'sources': [],
        }));
        await req.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('按 offset 翻页合并全部文件', () async {
      SharedPreferences.setMockInitialValues({
        'primary_url': 'http://127.0.0.1:${server.port}',
      });
      final store = await SettingsStore.load();
      await store.update(store.settings.copyWith(deviceToken: 'tok-1', deviceId: 'dev-1'));
      final repo = BackupRepository(store);
      final progress = <int>[];
      final files = await repo.fetchAllFiles(onProgress: (loaded, total) => progress.add(loaded));
      expect(files.map((f) => f.id), ['f1', 'f2', 'f3']);
      expect(offsets, [0, 2]);
      expect(progress, [2, 3]);
      repo.dispose();
    });
  });
}
