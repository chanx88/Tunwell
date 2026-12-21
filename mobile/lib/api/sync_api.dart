/// 与桌面端 sync-service 通信的客户端
///
/// - JSON 接口用 dio（配对 / 设备信息 / 上传会话 / 完成校验）
/// - 分片 PUT 用 dart:io HttpClient（8MB 二进制体，完全控制 Content-Length 与超时）
/// - 所有异常统一映射为 [SyncException] 子类，便于界面与引擎区分处理
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../models.dart';

class SyncException implements Exception {
  SyncException(this.message, {this.code, this.status, this.received});

  final String message;
  final String? code;
  final int? status;

  /// 服务端在 409 响应里附带的已接收偏移（INCOMPLETE / OFFSET_MISMATCH）
  final int? received;

  @override
  String toString() => message;
}

/// 连不上服务器（断网、超时、拒绝连接等），可重试
class NetworkException extends SyncException {
  NetworkException(super.message);
}

/// 地址不可用：隧道重启后临时域名已变化、地址填错、电脑端未启动等
class EndpointChangedException extends SyncException {
  EndpointChangedException([
    super.message = '连接失败：服务器地址可能已变化（隧道重启后临时域名会改变），或电脑端未启动备份服务',
  ]);
}

/// Token 无效 / 设备已被移除，需要重新配对
class UnauthorizedException extends SyncException {
  UnauthorizedException([super.message = '设备未授权或已被移除，请在电脑端重新生成配对码后重新配对']);
}

/// 分片偏移与服务端不一致，需要按服务端返回的 received 续传
class OffsetMismatchException extends SyncException {
  OffsetMismatchException(int received, [String? message])
      : super(message ?? '分片偏移不一致', received: received);
}

/// complete 时服务端告知文件尚未传完
class IncompleteException extends SyncException {
  IncompleteException(int received, [String? message])
      : super(message ?? '文件尚未上传完整', received: received);
}

class SyncApi {
  SyncApi(this.baseUrl, {this.token});

  final String baseUrl;
  final String? token;
  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 10),
    receiveTimeout: const Duration(seconds: 30),
    sendTimeout: const Duration(seconds: 30),
    // 由我们自己解析非 2xx 的响应体
    validateStatus: (_) => true,
    responseType: ResponseType.plain,
  ));
  HttpClient? _http;

  HttpClient get _httpClient => _http ??= HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..idleTimeout = const Duration(seconds: 30);

  Map<String, String> get _auth => {if (token != null && token!.isNotEmpty) 'Authorization': 'Bearer $token'};

  void close() {
    _dio.close();
    _http?.close(force: true);
    _http = null;
  }

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Object? body,
    Map<String, String>? headers,
  }) async {
    Response<String> res;
    try {
      res = await _dio.request<String>(
        '$baseUrl$path',
        data: body,
        options: Options(method: method, headers: {..._auth, ...?headers}),
      );
    } on DioException catch (e) {
      throw _mapDioError(e);
    }
    Map<String, dynamic>? json;
    final text = res.data ?? '';
    if (text.isNotEmpty) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) json = Map<String, dynamic>.from(decoded);
      } catch (_) {
        /* 非 JSON（如 Cloudflare 错误页 / 代理 404 文本） */
      }
    }
    final status = res.statusCode ?? 0;
    if (status >= 200 && status < 300 && json != null) return json;

    final code = json?['code']?.toString();
    final msg = json?['error']?.toString();
    if (status == 401) throw UnauthorizedException(msg ?? '设备未授权或已被移除，请在电脑端重新生成配对码后重新配对');
    if (json == null || code == 'NOT_FOUND') throw EndpointChangedException();
    throw SyncException(msg ?? '服务器返回错误（HTTP $status）',
        code: code, status: status, received: (json['received'] as num?)?.toInt());
  }

  SyncException _mapDioError(DioException e) {
    final res = e.response;
    if (res != null) {
      Map<String, dynamic>? json;
      final data = res.data;
      if (data is Map) {
        json = Map<String, dynamic>.from(data);
      } else if (data is String && data.isNotEmpty) {
        try {
          final d = jsonDecode(data);
          if (d is Map) json = Map<String, dynamic>.from(d);
        } catch (_) {}
      }
      final status = res.statusCode ?? 0;
      final code = json?['code']?.toString();
      final msg = json?['error']?.toString();
      if (status == 401) return UnauthorizedException(msg ?? '设备未授权或已被移除，请在电脑端重新生成配对码后重新配对');
      if (json == null || code == 'NOT_FOUND') return EndpointChangedException();
      return SyncException(msg ?? '服务器返回错误（HTTP $status）',
          code: code, status: status, received: (json['received'] as num?)?.toInt());
    }
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        return NetworkException('连接服务器超时，请检查网络或服务器地址');
      case DioExceptionType.connectionError:
        return NetworkException('无法连接到服务器，请检查网络或电脑端是否在线');
      default:
        return NetworkException('网络错误：${e.message ?? e.type.name}');
    }
  }

  /// 用 6 位配对码换取设备 Token（一次性）
  Future<PairResult> pair(String code, String deviceName) async {
    final json = await _request(
      'POST',
      '/api/pair',
      body: {'code': code, 'deviceName': deviceName},
      headers: {'Content-Type': Headers.jsonContentType},
    );
    return PairResult.fromJson(json);
  }

  Future<ServerInfo> me() async {
    final json = await _request('GET', '/api/me');
    return ServerInfo.fromJson(json);
  }

  Future<UploadInitResult> initUpload({
    required String sha256,
    required int size,
    required String name,
    required int mtime,
    required String mime,
  }) async {
    final json = await _request(
      'POST',
      '/api/upload/init',
      body: {'sha256': sha256, 'size': size, 'name': name, 'mtime': mtime, 'mime': mime},
      headers: {'Content-Type': Headers.jsonContentType},
    );
    return UploadInitResult.fromJson(json);
  }

  /// 上传一个分片；偏移不连续时抛 [OffsetMismatchException]（带服务端 received）
  Future<int> uploadChunk(String sessionId, int offset, Uint8List data) async {
    final uri = Uri.parse('$baseUrl/api/upload/$sessionId/chunk?offset=$offset');
    try {
      final req = await _httpClient.openUrl('PUT', uri).timeout(const Duration(seconds: 20));
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      req.headers.set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
      req.contentLength = data.length;
      req.add(data);
      final resp = await req.close().timeout(const Duration(minutes: 10));
      final text = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 30));
      Map<String, dynamic>? json;
      if (text.isNotEmpty) {
        try {
          final d = jsonDecode(text);
          if (d is Map) json = Map<String, dynamic>.from(d);
        } catch (_) {}
      }
      final status = resp.statusCode;
      final received = (json?['received'] as num?)?.toInt();
      if (status == 200 && received != null) return received;
      if (status == 409 && received != null) {
        throw OffsetMismatchException(received, json?['error']?.toString());
      }
      if (status == 401) throw UnauthorizedException(json?['error']?.toString() ?? '设备未授权或已被移除，请在电脑端重新生成配对码后重新配对');
      if (json == null) throw EndpointChangedException();
      throw SyncException(json['error']?.toString() ?? '上传分片失败（HTTP $status）',
          code: json['code']?.toString(), status: status);
    } on SyncException {
      rethrow;
    } on TimeoutException {
      throw NetworkException('上传分片超时，请检查网络');
    } on SocketException catch (e) {
      throw NetworkException('网络中断：${e.message}');
    } on HttpException catch (e) {
      throw NetworkException('网络错误：${e.message}');
    } on IOException catch (e) {
      throw NetworkException('网络错误：$e');
    }
  }

  Future<CompleteResult> complete(String sessionId, String sha256) async {
    try {
      final json = await _request(
        'POST',
        '/api/upload/$sessionId/complete',
        body: {'sha256': sha256},
        headers: {'Content-Type': Headers.jsonContentType},
      );
      return CompleteResult.fromJson(json);
    } on SyncException catch (e) {
      if (e.code == 'INCOMPLETE' && e.status == 409) {
        throw IncompleteException(e.received ?? 0, e.message);
      }
      rethrow;
    }
  }

  /// 查询上传会话当前已接收偏移
  Future<int> getSessionOffset(String sessionId) async {
    final json = await _request('GET', '/api/upload/$sessionId');
    return (json['received'] as num?)?.toInt() ?? 0;
  }
}
