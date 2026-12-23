import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tunwell_mobile/api/sync_api.dart';
import 'package:tunwell_mobile/models.dart';
import 'package:tunwell_mobile/services/backup_repository.dart';
import 'package:tunwell_mobile/services/settings_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('本次备份选择（不持久化）', () {
    test('BackupPick.all 表示备份全部，selected 保留勾选的文件', () {
      const all = BackupPick.all();
      expect(all.all, isTrue);
      expect(all.assetIds, isNull);

      final picked = BackupPick.selected({'a1', 'a2'});
      expect(picked.all, isFalse);
      expect(picked.assetIds, {'a1', 'a2'});
    });

    test('设置不再保存备份范围字段', () async {
      SharedPreferences.setMockInitialValues({});
      final store = await SettingsStore.load();
      await store.update(store.settings.copyWith(autoBackup: true, wifiOnly: false));

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('backup_scope'), isNull);
      expect(prefs.getString('selected_album_ids'), isNull);
      expect(prefs.getString('selected_asset_ids'), isNull);

      final reloaded = await SettingsStore.load();
      expect(reloaded.settings.autoBackup, isTrue);
      expect(reloaded.settings.wifiOnly, isFalse);
    });

    test('旧版本残留的备份范围字段不影响加载', () async {
      SharedPreferences.setMockInitialValues({
        'backup_scope': 'selected',
        'selected_album_ids': '{bad json',
        'selected_asset_ids': '["a1"]',
        'primary_url': 'http://192.168.1.5:9527',
        'auto_backup': true,
      });
      final store = await SettingsStore.load();
      expect(store.settings.primaryUrl, 'http://192.168.1.5:9527');
      expect(store.settings.autoBackup, isTrue);
    });
  });

  group('二进制响应校验', () {
    test('识别 HTML 网页（含 BOM 与空白）', () {
      expect(looksLikeHtmlBytes(utf8.encode('<!DOCTYPE html><html></html>')), isTrue);
      expect(looksLikeHtmlBytes([0xef, 0xbb, 0xbf, 0x20, 0x0a, 0x3c, 0x68, 0x74, 0x6d, 0x6c, 0x3e]), isTrue);
      expect(looksLikeHtmlBytes(utf8.encode('{"error":"x"}')), isFalse);
    });

    test('识别常见图片文件头', () {
      expect(looksLikeImageBytes([0xff, 0xd8, 0xff, 0xe0]), isTrue); // JPEG
      expect(looksLikeImageBytes([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), isTrue); // PNG
      expect(looksLikeImageBytes(utf8.encode('GIF89a')), isTrue);
      expect(looksLikeImageBytes(utf8.encode('RIFF0000WEBP')), isTrue);
      expect(looksLikeImageBytes([0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70]), isTrue); // HEIC/AVIF
      expect(looksLikeImageBytes(utf8.encode('<html>')), isFalse);
      expect(looksLikeImageBytes(utf8.encode('{"ok":true}')), isFalse);
    });
  });

  group('旧备份无缩略图时本地生成', () {
    test('大图缩放为最长边 480 的 JPEG 缩略图', () {
      final source = img.Image(width: 800, height: 400);
      img.fill(source, color: img.ColorRgb8(120, 160, 220));
      final png = Uint8List.fromList(img.encodePng(source));
      final thumb = encodeThumbJpeg(png);
      expect(thumb, isNotNull);
      expect(looksLikeImageBytes(thumb!), isTrue);
      final decoded = img.decodeImage(thumb)!;
      expect(decoded.width, 480);
      expect(decoded.height, 240);
    });

    test('竖图按高度缩放，无法解码时返回 null', () {
      final source = img.Image(width: 300, height: 600);
      final png = Uint8List.fromList(img.encodePng(source));
      final thumb = encodeThumbJpeg(png)!;
      final decoded = img.decodeImage(thumb)!;
      expect(decoded.width, 240);
      expect(decoded.height, 480);
      expect(encodeThumbJpeg(Uint8List.fromList([1, 2, 3])), isNull);
    });

    test('大图自动压缩到 50KB 以内（逐档降质量/缩小尺寸）', () {
      // 随机噪点图在 480px 高质量 JPEG 下会明显超过 50KB
      final source = img.Image(width: 640, height: 480);
      var seed = 12345;
      for (var y = 0; y < source.height; y++) {
        for (var x = 0; x < source.width; x++) {
          seed = (seed * 1103515245 + 12345) & 0x7fffffff;
          source.setPixelRgb(x, y, seed & 0xff, (seed >> 8) & 0xff, (seed >> 16) & 0xff);
        }
      }
      final png = Uint8List.fromList(img.encodePng(source));
      final resized = img.copyResize(img.decodeImage(png)!, width: 480, interpolation: img.Interpolation.average);
      expect(img.encodeJpg(resized, quality: 72).length, greaterThan(kThumbMaxBytes));

      final thumb = encodeThumbJpeg(png);
      expect(thumb, isNotNull);
      expect(thumb!.length, lessThanOrEqualTo(kThumbMaxBytes));
      expect(looksLikeImageBytes(thumb), isTrue);
      final decoded = img.decodeImage(thumb);
      expect(decoded, isNotNull);
      expect(decoded!.width, lessThanOrEqualTo(480));
    });

    test('支持自定义 maxBytes 上限', () {
      final source = img.Image(width: 800, height: 400);
      img.fill(source, color: img.ColorRgb8(120, 160, 220));
      final png = Uint8List.fromList(img.encodePng(source));
      final thumb = encodeThumbJpeg(png, maxBytes: 4 * 1024)!;
      expect(thumb.length, lessThanOrEqualTo(4 * 1024));
      expect(looksLikeImageBytes(thumb), isTrue);
    });
  });

  group('固定域名隧道被分流返回网页时自动重试', () {
    late HttpServer server;
    late Map<String, int> hits;
    final jpeg = Uint8List.fromList([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 4, 0xff, 0xd9]);
    final png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 9, 8, 7, 6]);

    setUpAll(() async {
      HttpOverrides.global = null;
      hits = {};
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final key = '${req.method} ${req.uri.path}';
        hits[key] = (hits[key] ?? 0) + 1;
        final n = hits[key]!;
        final res = req.response;
        await req.drain<void>();

        if (req.uri.path == '/api/files/f1/thumb') {
          // 前两次被分流到其他机器，返回 200 的网页
          if (n <= 2) {
            res.headers.contentType = ContentType.html;
            res.write('<!DOCTYPE html><html><body>RAGFlow</body></html>');
          } else {
            res.headers.contentType = ContentType('image', 'jpeg');
            res.add(jpeg);
          }
        } else if (req.uri.path == '/api/files/f2/content') {
          if (n == 1) {
            res.headers.contentType = ContentType.html;
            res.write('<html>not tunwell</html>');
          } else {
            res.headers.contentType = ContentType('image', 'png');
            res.contentLength = png.length;
            res.add(png);
          }
        } else if (req.uri.path == '/api/files/f3/content') {
          res.statusCode = 404;
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'error': '文件不存在', 'code': 'FILE_NOT_FOUND'}));
        } else if (req.uri.path == '/api/files/f4/thumb') {
          res.statusCode = 404;
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'error': '该文件还没有缩略图', 'code': 'THUMB_NOT_FOUND'}));
        } else if (req.uri.path == '/api/files/f5/thumb' && req.method == 'PUT') {
          if (n == 1) {
            res.headers.contentType = ContentType.html;
            res.write('<html>challenge</html>');
          } else {
            res.headers.contentType = ContentType.json;
            res.write(jsonEncode({'ok': true}));
          }
        } else if (req.uri.path == '/api/files/f7' && req.method == 'DELETE') {
          res.statusCode = 404;
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'error': '文件不存在或已删除', 'code': 'FILE_NOT_FOUND'}));
        } else if (req.uri.path == '/api/files/f8' && req.method == 'DELETE') {
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'ok': true, 'fileId': 'f8'}));
        } else if (req.uri.path == '/api/files/f9' && req.method == 'DELETE') {
          res.statusCode = 500;
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'error': '删除电脑端文件失败', 'code': 'DELETE_FAILED'}));
        } else if (req.uri.path == '/api/files/f6/thumb') {
          // 状态码 200 但内容不是图片（例如纯文本/JSON 错误页）
          res.headers.contentType = ContentType.text;
          res.write('upstream error');
        } else {
          res.statusCode = 404;
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'error': 'Not Found', 'code': 'NOT_FOUND'}));
        }
        await res.close();
      });
    });

    tearDownAll(() async {
      await server.close(force: true);
    });

    setUp(() {
      hits.clear();
    });

    SyncApi api() => SyncApi('http://127.0.0.1:${server.port}', token: 'tok-1');

    test('缩略图前两次返回网页，自动重试后拿到真实 JPEG', () async {
      final a = api();
      final bytes = await a.fetchFileBytes('f1', kind: 'thumb', maxBytes: 1024 * 1024);
      expect(bytes, jpeg);
      expect(hits['GET /api/files/f1/thumb'], 3);
      a.close();
    });

    test('下载原文件遇到网页响应时重试并写入正确内容', () async {
      final a = api();
      final dir = await Directory.systemTemp.createTemp('tunwell-dl-');
      final dest = File('${dir.path}/out.png');
      await a.downloadFile('f2', dest);
      expect(await dest.readAsBytes(), png);
      expect(hits['GET /api/files/f2/content'], 2);
      await dir.delete(recursive: true);
      a.close();
    });

    test('服务端明确 404 不重试：原文件报错、缩略图返回 null', () async {
      final a = api();
      await expectLater(
        a.downloadFile('f3', File('${Directory.systemTemp.path}/tunwell-never.bin')),
        throwsA(isA<SyncException>().having((e) => e.code, 'code', 'FILE_NOT_FOUND')),
      );
      expect(hits['GET /api/files/f3/content'], 1);

      final thumb = await a.fetchFileBytes('f4', kind: 'thumb');
      expect(thumb, isNull);
      expect(hits['GET /api/files/f4/thumb'], 1);
      a.close();
    });

    test('上传缩略图遇到网页响应时重试成功', () async {
      final a = api();
      final ok = await a.uploadThumbnail('f5', jpeg);
      expect(ok, isTrue);
      expect(hits['PUT /api/files/f5/thumb'], 2);
      a.close();
    });

    test('删除文件：成功或电脑端已不存在都视为成功，服务端错误抛出', () async {
      final a = api();
      await a.deleteFile('f8');
      expect(hits['DELETE /api/files/f8'], 1);
      await a.deleteFile('f7');
      expect(hits['DELETE /api/files/f7'], 1);
      await expectLater(
        a.deleteFile('f9'),
        throwsA(isA<SyncException>().having((e) => e.code, 'code', 'DELETE_FAILED')),
      );
      expect(hits['DELETE /api/files/f9'], 1);
      a.close();
    });

    test('删除文件：电脑端版本过旧不支持删除时给出明确提示', () async {
      final a = api();
      await expectLater(
        a.deleteFile('f-old'),
        throwsA(isA<DeleteUnsupportedException>()
            .having((e) => e.code, 'code', 'DELETE_UNSUPPORTED')
            .having((e) => e.message, 'message', contains('电脑端相坞版本过旧'))),
      );
      expect(hits['DELETE /api/files/f-old'], 1);
      a.close();
    });

    test('缩略图接口始终返回非图片内容时重试后报错，而不是当成图片返回', () async {
      final a = api();
      await expectLater(
        a.fetchFileBytes('f6', kind: 'thumb'),
        throwsA(isA<EndpointChangedException>()),
      );
      expect(hits['GET /api/files/f6/thumb'], 6);
      a.close();
    });
  });
}
