import 'package:flutter_test/flutter_test.dart';
import 'package:tunwell_mobile/api/sync_api.dart';

void main() {
  group('非 JSON 响应错误分类', () {
    test('返回网页时提示域名被其他服务/机器占用，而不是临时域名变化', () {
      final e = failureForNonJsonResponse(
        status: 200,
        body: '<!DOCTYPE html><html lang="en"><head><title>RAGFlow</title></head></html>',
        contentType: 'text/html; charset=utf-8',
      );
      expect(e, isA<EndpointChangedException>());
      expect(e.message, contains('返回的是网页'));
      expect(e.message, contains('cloudflared'));
      expect(e.message, isNot(contains('临时域名')));
    });

    test('仅靠响应体也能识别 HTML（没有 content-type 时）', () {
      final e = failureForNonJsonResponse(status: 200, body: '<html><body>hi</body></html>');
      expect(e.message, contains('返回的是网页'));
    });

    test('404 + NOT_FOUND 提示地址路径不正确', () {
      final e = failureForNonJsonResponse(status: 404, body: '{"code":"NOT_FOUND"}', code: 'NOT_FOUND');
      expect(e.message, contains('路径不正确'));
      expect(e.message, contains('/__tunwell/sync'));
    });

    test('404 纯文本提示找不到备份服务接口', () {
      final e = failureForNonJsonResponse(status: 404, body: 'Not Found', contentType: 'text/plain');
      expect(e.message, contains('找不到备份服务接口'));
    });

    test('502/530 等网关错误提示隧道不可用', () {
      for (final status in [502, 503, 504, 530]) {
        final e = failureForNonJsonResponse(status: status, body: 'Bad gateway', contentType: 'text/plain');
        expect(e.message, contains('隧道当前不可用'));
        expect(e.message, contains('HTTP $status'));
      }
    });

    test('其他非 JSON 响应兜底带上状态码', () {
      final e = failureForNonJsonResponse(status: 500, body: 'oops', contentType: 'text/plain');
      expect(e.message, contains('HTTP 500'));
      expect(e.message, isNot(contains('临时域名')));
    });

    test('默认地址变化提示不再提临时域名', () {
      expect(EndpointChangedException().message, isNot(contains('临时域名')));
    });
  });
}
