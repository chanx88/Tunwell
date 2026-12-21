import 'package:flutter_test/flutter_test.dart';
import 'package:tunwell_mobile/core/server_url.dart';
import 'package:tunwell_mobile/models.dart';
import 'package:tunwell_mobile/services/backup_engine.dart';

void main() {
  group('服务器地址归一化', () {
    test('公网临时域名自动补内部同步前缀', () {
      expect(
        tryNormalizeServerUrl('https://abc-def.trycloudflare.com'),
        'https://abc-def.trycloudflare.com/__tunwell/sync',
      );
    });

    test('公网域名去掉末尾斜杠后再补前缀', () {
      expect(
        tryNormalizeServerUrl('https://abc-def.trycloudflare.com/'),
        'https://abc-def.trycloudflare.com/__tunwell/sync',
      );
    });

    test('已带内部前缀时不重复拼接', () {
      expect(
        tryNormalizeServerUrl('https://abc-def.trycloudflare.com/__tunwell/sync/'),
        'https://abc-def.trycloudflare.com/__tunwell/sync',
      );
    });

    test('固定域名（自备域名）同样自动补前缀', () {
      expect(
        tryNormalizeServerUrl('tunwell.example.com'),
        'https://tunwell.example.com/__tunwell/sync',
      );
      expect(
        tryNormalizeServerUrl('https://tunwell.example.com'),
        'https://tunwell.example.com/__tunwell/sync',
      );
    });

    test('局域网地址保持根路径，缺少协议时补 http', () {
      expect(tryNormalizeServerUrl('http://192.168.1.5:9527'), 'http://192.168.1.5:9527');
      expect(tryNormalizeServerUrl('192.168.1.5:9527'), 'http://192.168.1.5:9527');
      expect(tryNormalizeServerUrl('192.168.1.5:9527/'), 'http://192.168.1.5:9527');
      expect(tryNormalizeServerUrl('http://127.0.0.1:9527'), 'http://127.0.0.1:9527');
      expect(tryNormalizeServerUrl('http://10.0.0.8:9527'), 'http://10.0.0.8:9527');
      expect(tryNormalizeServerUrl('http://172.20.1.2:9527'), 'http://172.20.1.2:9527');
      expect(tryNormalizeServerUrl('http://oldpc.local:9527'), 'http://oldpc.local:9527');
    });

    test('非法输入返回 null', () {
      expect(tryNormalizeServerUrl(''), isNull);
      expect(tryNormalizeServerUrl('   '), isNull);
      expect(tryNormalizeServerUrl('ftp://example.com'), isNull);
      expect(tryNormalizeServerUrl('https://'), isNull);
    });

    test('从飞书 / 微信推送文案中提取地址', () {
      const msg = '【Tunwell 手机备份】临时地址已更新\n电脑：OldPC\n公网地址：https://abc-def.trycloudflare.com\n局域网地址：http://192.168.1.5:9527\n\n在手机 Tunwell App 粘贴即可';
      final url = extractServerUrlFromText(msg);
      expect(url, 'https://abc-def.trycloudflare.com');
      expect(tryNormalizeServerUrl(url!), 'https://abc-def.trycloudflare.com/__tunwell/sync');
    });

    test('纯文本地址也可提取', () {
      expect(extractServerUrlFromText('  http://192.168.1.5:9527  '), 'http://192.168.1.5:9527');
      expect(extractServerUrlFromText('   '), isNull);
    });
  });

  group('文件类型与模型', () {
    test('按扩展名推断 MIME', () {
      expect(guessMime('IMG_0001.JPG', false), 'image/jpeg');
      expect(guessMime('photo.heic', false), 'image/heic');
      expect(guessMime('clip.mp4', true), 'video/mp4');
      expect(guessMime('noext', true), 'video/mp4');
      expect(guessMime('noext', false), 'image/jpeg');
    });

    test('字节格式化', () {
      expect(formatBytes(0), '0 B');
      expect(formatBytes(1024), '1.0 KB');
      expect(formatBytes(1024 * 1024), '1.0 MB');
      expect(formatBytes(1024 * 1024 * 1024), '1.00 GB');
    });

    test('配对响应解析默认分片大小', () {
      final p = PairResult.fromJson({'deviceId': 'd1', 'deviceToken': 't', 'serverName': 'PC'});
      expect(p.chunkSize, 8 * 1024 * 1024);
      expect(p.serverName, 'PC');
    });

    test('上传初始化响应：秒传与新建会话', () {
      final existed = UploadInitResult.fromJson({
        'existed': true,
        'file': {'fileId': 'f1', 'relPath': '2026/12/a.jpg', 'name': 'a.jpg'},
      });
      expect(existed.existed, isTrue);
      expect(existed.relPath, '2026/12/a.jpg');
      final created = UploadInitResult.fromJson({'existed': false, 'sessionId': 's1', 'offset': 4096, 'chunkSize': 1024});
      expect(created.existed, isFalse);
      expect(created.sessionId, 's1');
      expect(created.offset, 4096);
      expect(created.chunkSize, 1024);
    });
  });
}
