import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tunwell_mobile/models.dart';
import 'package:tunwell_mobile/services/backup_repository.dart';
import 'package:tunwell_mobile/services/settings_store.dart';

Map<String, dynamic> _remoteFile(String id, String name) => {
  'fileId': id,
  'name': name,
  'relPath': '2025/05/$name',
  'size': 1000,
  'sha256': 'a' * 64,
  'mime': 'image/jpeg',
  'mtime': 1700000000000,
  'deviceId': 'dev-1',
  'deviceName': '我的手机',
  'deviceModel': 'Xiaomi 14',
  'backedUpAt': 1700000001000,
  'hasThumb': true,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late Map<String, Map<String, dynamic>> remoteFiles;
  late Set<String> failDeletes;
  late List<String> deleteAttempts;
  late int thumbFetches;
  late Directory tmpRoot;
  final thumbBytes = Uint8List.fromList([0xff, 0xd8, 0xff, 0xd9]);

  Future<void> handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method;
    await req.drain<void>();
    final res = req.response;

    Future<void> json(int status, Object body) async {
      res.statusCode = status;
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode(body));
      await res.close();
    }

    if (path == '/api/me' && method == 'GET') {
      await json(200, {
        'serverName': 'TestPC',
        'version': '1.0.0',
        'chunkSize': 8 * 1024 * 1024,
        'fileCount': remoteFiles.length,
        'totalBytes': 1000 * remoteFiles.length,
        'freeBytes': 1000000,
      });
      return;
    }
    if (path == '/api/files' && method == 'GET') {
      final files = remoteFiles.values.toList();
      await json(200, {
        'files': files,
        'total': files.length,
        'offset': 0,
        'limit': 60,
        'sources': [
          {
            'deviceId': 'dev-1',
            'deviceName': '我的手机',
            'deviceModel': 'Xiaomi 14',
            'fileCount': files.length,
          },
        ],
      });
      return;
    }
    final thumb = RegExp(r'^/api/files/(f\d+)/thumb$').firstMatch(path);
    if (thumb != null && method == 'GET') {
      thumbFetches++;
      res.headers.contentType = ContentType('image', 'jpeg');
      res.add(thumbBytes);
      await res.close();
      return;
    }
    final del = RegExp(r'^/api/files/(f\d+)$').firstMatch(path);
    if (del != null && method == 'DELETE') {
      final id = del.group(1)!;
      deleteAttempts.add(id);
      if (failDeletes.contains(id)) {
        await json(500, {'error': '删除电脑端文件失败', 'code': 'DELETE_FAILED'});
      } else if (remoteFiles.remove(id) != null) {
        await json(200, {'ok': true, 'fileId': id});
      } else {
        await json(404, {'error': '文件不存在或已删除', 'code': 'FILE_NOT_FOUND'});
      }
      return;
    }
    await json(404, {'error': 'Not Found', 'code': 'NOT_FOUND'});
  }

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (call) async => null,
        );
  });

  setUp(() async {
    HttpOverrides.global = null;
    remoteFiles = {
      'f1': _remoteFile('f1', 'IMG_0001.jpg'),
      'f2': _remoteFile('f2', 'IMG_0002.jpg'),
    };
    failDeletes = {};
    deleteAttempts = [];
    thumbFetches = 0;
    tmpRoot = await Directory.systemTemp.createTemp('tunwell-cache-test-');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) {
      handle(req).catchError((_) {});
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await tmpRoot.delete(recursive: true);
  });

  Future<BackupRepository> newRepo() async {
    SharedPreferences.setMockInitialValues({});
    final store = await SettingsStore.load();
    await store.savePairing(
      primaryUrl: 'http://127.0.0.1:${server.port}',
      fallbackUrl: '',
      pair: PairResult(
        deviceId: 'dev-1',
        deviceToken: 'tok-1',
        serverName: 'TestPC',
        version: '1.0.0',
        chunkSize: 8 * 1024 * 1024,
      ),
      deviceName: '我的手机',
      deviceModel: 'Xiaomi 14',
      deviceUid: 'uid-1',
    );
    return BackupRepository(store, temporaryDirectory: () async => tmpRoot);
  }

  Directory cacheDir() => Directory('${tmpRoot.path}/tunwell_cache');

  Future<void> seedCaches() async {
    final thumbs = Directory('${cacheDir().path}/thumbs')
      ..createSync(recursive: true);
    final originals = Directory('${cacheDir().path}/originals')
      ..createSync(recursive: true);
    await File('${thumbs.path}/f1.jpg').writeAsBytes(thumbBytes);
    await File('${thumbs.path}/f1.jpg.part').writeAsBytes([1]);
    await File('${originals.path}/f1_IMG_0001.jpg').writeAsBytes([1, 2, 3]);
    await File('${originals.path}/f1_IMG_0001.jpg.part').writeAsBytes([1]);
    await File('${thumbs.path}/f2.jpg').writeAsBytes(thumbBytes);
    await File('${originals.path}/f2_IMG_0002.jpg').writeAsBytes([4, 5]);
  }

  test('删除电脑端文件后，对应缩略图与原图缓存一起移除，列表和来源统计同步更新', () async {
    final repo = await newRepo();
    addTearDown(repo.dispose);
    await repo.refresh();
    expect(repo.files.map((f) => f.id), containsAll(['f1', 'f2']));
    await seedCaches();

    final f1 = repo.files.firstWhere((f) => f.id == 'f1');
    final outcome = await repo.deleteFiles([f1]);

    expect(outcome.ok, isTrue);
    expect(outcome.deleted, 1);
    expect(deleteAttempts, ['f1']);
    expect(remoteFiles.containsKey('f1'), isFalse);
    expect(await File('${cacheDir().path}/thumbs/f1.jpg').exists(), isFalse);
    expect(
      await File('${cacheDir().path}/thumbs/f1.jpg.part').exists(),
      isFalse,
    );
    expect(
      await File('${cacheDir().path}/originals/f1_IMG_0001.jpg').exists(),
      isFalse,
    );
    expect(
      await File('${cacheDir().path}/originals/f1_IMG_0001.jpg.part').exists(),
      isFalse,
    );
    // 未选中的文件缓存不受影响
    expect(await File('${cacheDir().path}/thumbs/f2.jpg').exists(), isTrue);
    expect(
      await File('${cacheDir().path}/originals/f2_IMG_0002.jpg').exists(),
      isTrue,
    );
    expect(repo.files.map((f) => f.id), ['f2']);
    expect(repo.total, 1);
    expect(repo.sources.single.fileCount, 1);
    // 已删除文件不再触发缩略图加载
    expect(await repo.loadThumb(f1), isNull);
    expect(thumbFetches, 0);
  });

  test('删除电脑端失败时保留本机缓存与列表条目', () async {
    final repo = await newRepo();
    addTearDown(repo.dispose);
    await repo.refresh();
    await seedCaches();
    failDeletes.add('f2');

    final f2 = repo.files.firstWhere((f) => f.id == 'f2');
    final outcome = await repo.deleteFiles([f2]);

    expect(outcome.ok, isFalse);
    expect(outcome.deleted, 0);
    expect(outcome.failures.single, contains('删除电脑端文件失败'));
    expect(deleteAttempts, ['f2']);
    expect(remoteFiles.containsKey('f2'), isTrue);
    expect(await File('${cacheDir().path}/thumbs/f2.jpg').exists(), isTrue);
    expect(
      await File('${cacheDir().path}/originals/f2_IMG_0002.jpg').exists(),
      isTrue,
    );
    expect(repo.files.map((f) => f.id), contains('f2'));
  });

  test('清除缓存数据删除缩略图和原图，之后再次加载会重新从电脑下载', () async {
    final repo = await newRepo();
    addTearDown(repo.dispose);
    await repo.refresh();
    final f1 = repo.files.firstWhere((f) => f.id == 'f1');

    final first = await repo.loadThumb(f1);
    expect(first, isNotNull);
    expect(thumbFetches, 1);
    expect(await File('${cacheDir().path}/thumbs/f1.jpg').exists(), isTrue);
    await File('${cacheDir().path}/originals/f1_IMG_0001.jpg').parent
        .create(recursive: true);
    await File('${cacheDir().path}/originals/f1_IMG_0001.jpg')
        .writeAsBytes([1, 2, 3]);
    expect(await cacheDir().exists(), isTrue);

    await repo.clearCache();
    expect(await cacheDir().exists(), isFalse);

    final second = await repo.loadThumb(f1);
    expect(second, isNotNull);
    expect(thumbFetches, 2);
    expect(await File('${cacheDir().path}/thumbs/f1.jpg').exists(), isTrue);
  });
}
