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
    super.message = '连接失败：服务器地址可能已变化，或电脑端未启动备份服务',
  ]);
}

/// 电脑端版本过旧、不支持删除备份（旧版服务没有 `DELETE /api/files/:id`，返回 404 Not Found）
class DeleteUnsupportedException extends SyncException {
  DeleteUnsupportedException([
    super.message = '电脑端相坞版本过旧，不支持删除备份。请在电脑上更新并重启相坞后再试',
  ]) : super(code: 'DELETE_UNSUPPORTED', status: 404);
}

/// 当服务端返回的不是备份服务 JSON（网页 / 网关错误页 / 纯文本）时，结合状态码与响应体
/// 给出可操作的错误提示。纯函数，便于单测。
SyncException failureForNonJsonResponse({
  required int status,
  String? body,
  String? contentType,
  String? code,
}) {
  if (code == 'NOT_FOUND') {
    return EndpointChangedException(
      '连接失败：服务器地址路径不正确（HTTP 404）。请只填写域名根地址（例如 https://dockwell.example.com），App 会自动补全 /__tunwell/sync',
    );
  }
  final text = (body ?? '').toLowerCase();
  final isHtml = (contentType ?? '').toLowerCase().contains('text/html') ||
      text.contains('<html') ||
      text.contains('<!doctype');
  if (isHtml) {
    return EndpointChangedException(
      '连接失败：该地址返回的是网页而不是相坞备份服务。常见原因：'
      '1) 同一个固定域名隧道在其他电脑上还有 cloudflared 在线（Cloudflare 会把请求随机转到那台电脑）；'
      '2) 域名的 Public Hostname 没有指向本机代理端口；'
      '3) 电脑端相坞未启动隧道',
    );
  }
  if (status == 404) {
    return EndpointChangedException(
      '连接失败：服务器上找不到备份服务接口（HTTP 404）。请确认电脑端相坞已开启「手机备份」，且固定域名的 Public Hostname 指向本机代理端口',
    );
  }
  if (status == 502 || status == 503 || status == 504 || status == 530) {
    return EndpointChangedException(
      '连接失败：电脑端隧道当前不可用（HTTP $status），请确认电脑端相坞正在运行且隧道已启动',
    );
  }
  return EndpointChangedException(
    '连接失败：服务器地址可能已变化或电脑端未启动备份服务（HTTP $status）',
  );
}

/// Token 无效 / 设备已被移除，需要重新配对
class UnauthorizedException extends SyncException {
  UnauthorizedException([super.message = '设备未授权或已被移除，请在电脑端重新生成配对码后重新配对']);
}

/// 内部使用：收到非 JSON 响应（可能是被分流到其他服务的网页），需要重试
class _RetryableNonJson implements Exception {
  const _RetryableNonJson(this.status, this.body, this.contentType);

  final int status;
  final String body;
  final String? contentType;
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

/// 判断一段字节是否像 HTML 网页（固定域名隧道被其他机器分流时，接口可能返回网页）
bool looksLikeHtmlBytes(List<int> bytes) {
  var i = 0;
  // 跳过 UTF-8 BOM 与空白
  while (i < bytes.length) {
    final b = bytes[i];
    if (b == 0xef || b == 0xbb || b == 0xbf || b == 0x20 || b == 0x09 || b == 0x0a || b == 0x0d) {
      i++;
    } else {
      break;
    }
  }
  return i < bytes.length && bytes[i] == 0x3c; // '<'
}

/// 根据文件头魔数判断是否为常见图片格式（JPEG/PNG/GIF/WEBP/BMP/HEIC/AVIF）
bool looksLikeImageBytes(List<int> b) {
  bool at(int offset, List<int> sig) {
    if (b.length < offset + sig.length) return false;
    for (var i = 0; i < sig.length; i++) {
      if (b[offset + i] != sig[i]) return false;
    }
    return true;
  }

  if (at(0, [0xff, 0xd8, 0xff])) return true; // JPEG
  if (at(0, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) return true; // PNG
  if (at(0, [0x47, 0x49, 0x46, 0x38])) return true; // GIF8
  if (at(0, [0x52, 0x49, 0x46, 0x46]) && at(8, [0x57, 0x45, 0x42, 0x50])) return true; // RIFF....WEBP
  if (at(0, [0x42, 0x4d])) return true; // BMP
  if (at(4, [0x66, 0x74, 0x79, 0x70])) return true; // ....ftyp (HEIC/HEIF/AVIF)
  return false;
}

class SyncApi {
  SyncApi(this.baseUrl, {this.token, this.deviceModel});

  final String baseUrl;
  final String? token;

  /// 手机型号：随请求头 X-Device-Model 上报，电脑端据此补全/更新已配对设备的型号
  final String? deviceModel;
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

  Map<String, String> get _auth => {
        if (token != null && token!.isNotEmpty) 'Authorization': 'Bearer $token',
        if (deviceModel != null && deviceModel!.isNotEmpty) 'X-Device-Model': deviceModel!,
      };

  /// 媒体请求（视频播放 / 图片加载）需要的鉴权头
  Map<String, String> get authHeaders => _auth;

  String fileContentUrl(String fileId) => '$baseUrl/api/files/$fileId/content';

  String fileThumbUrl(String fileId) => '$baseUrl/api/files/$fileId/thumb';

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
    const maxAttempts = 5;
    for (var attempt = 1; ; attempt++) {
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
          /* 非 JSON（如 Cloudflare 错误页 / 代理 404 文本 / 其他服务的网页） */
        }
      }
      final status = res.statusCode ?? 0;
      if (status >= 200 && status < 300 && json != null) return json;

      final code = json?['code']?.toString();
      final msg = json?['error']?.toString();
      if (status == 401) {
        throw UnauthorizedException(msg ?? '设备未授权或已被移除，请在电脑端重新生成配对码后重新配对');
      }
      if (json != null && code != 'NOT_FOUND') {
        throw SyncException(msg ?? '服务器返回错误（HTTP $status）',
            code: code, status: status, received: (json['received'] as num?)?.toInt());
      }
      // 非 JSON 响应可能是隧道被其他机器分流（随机返回别的网页）或刚启动的网关错误页，多试几次
      if (json == null && attempt < maxAttempts) {
        await Future<void>.delayed(Duration(milliseconds: 250 * attempt));
        continue;
      }
      throw failureForNonJsonResponse(
        status: status,
        body: text,
        contentType: res.headers.value('content-type'),
        code: code,
      );
    }
  }

  SyncException _mapDioError(DioException e) {
    final res = e.response;
    if (res != null) {
      final data = res.data;
      String? text;
      Map<String, dynamic>? json;
      if (data is Map) {
        json = Map<String, dynamic>.from(data);
        text = jsonEncode(data);
      } else if (data is String) {
        text = data;
        if (data.isNotEmpty) {
          try {
            final d = jsonDecode(data);
            if (d is Map) json = Map<String, dynamic>.from(d);
          } catch (_) {}
        }
      }
      final status = res.statusCode ?? 0;
      final code = json?['code']?.toString();
      final msg = json?['error']?.toString();
      if (status == 401) {
        return UnauthorizedException(msg ?? '设备未授权或已被移除，请在电脑端重新生成配对码后重新配对');
      }
      if (json != null && code != 'NOT_FOUND') {
        return SyncException(msg ?? '服务器返回错误（HTTP $status）',
            code: code, status: status, received: (json['received'] as num?)?.toInt());
      }
      return failureForNonJsonResponse(
        status: status,
        body: text,
        contentType: res.headers.value('content-type'),
        code: code,
      );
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

  /// 用 6 位配对码换取设备 Token（一次性）；同时上报手机型号与设备标识
  Future<PairResult> pair(
    String code,
    String deviceName, {
    String deviceModel = '',
    String deviceUid = '',
  }) async {
    final json = await _request(
      'POST',
      '/api/pair',
      body: {
        'code': code,
        'deviceName': deviceName,
        if (deviceModel.isNotEmpty) 'deviceModel': deviceModel,
        if (deviceUid.isNotEmpty) 'deviceUid': deviceUid,
      },
      headers: {'Content-Type': Headers.jsonContentType},
    );
    return PairResult.fromJson(json);
  }

  /// 同一台手机免配对重连：电脑端还保留该设备记录时直接换发新 Token
  Future<PairResult> reauth({
    required String deviceUid,
    String deviceName = '',
    String deviceModel = '',
  }) async {
    final json = await _request(
      'POST',
      '/api/reauth',
      body: {
        'deviceUid': deviceUid,
        if (deviceName.isNotEmpty) 'deviceName': deviceName,
        if (deviceModel.isNotEmpty) 'deviceModel': deviceModel,
      },
      headers: {'Content-Type': Headers.jsonContentType},
    );
    return PairResult.fromJson(json);
  }

  /// 查询电脑端已备份文件（支持按手机型号 / 设备 / 媒体类型过滤与分页）
  Future<FilePage> listFiles({
    int limit = 60,
    int offset = 0,
    String? deviceId,
    String? model,
    String? type,
  }) async {
    final q = <String, String>{'limit': '$limit', 'offset': '$offset'};
    if (deviceId != null && deviceId.isNotEmpty) q['deviceId'] = deviceId;
    if (model != null) q['model'] = model;
    if (type != null && type.isNotEmpty) q['type'] = type;
    final qs = q.entries
        .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}')
        .join('&');
    final json = await _request('GET', '/api/files?$qs');
    return FilePage.fromJson(json);
  }

  /// 删除电脑端已备份文件（原文件 + 索引 + 缩略图）；电脑端已不存在时视为已删除。
  Future<void> deleteFile(String fileId) async {
    try {
      await _request('DELETE', '/api/files/$fileId');
    } on SyncException catch (e) {
      if (e.code == 'FILE_NOT_FOUND') return;
      // 旧版电脑端没有删除接口，会返回 404（JSON NOT_FOUND 或网关/纯文本 404）；
      // 此时给出「电脑端版本过旧」的明确提示，而不是误导性的「服务器地址路径不正确」。
      if (e is EndpointChangedException && e.message.contains('HTTP 404')) {
        throw DeleteUnsupportedException();
      }
      rethrow;
    }
  }

  /// 上传缩略图（JPEG）；失败返回 false，不影响备份本身。
  /// 固定域名隧道被分流返回网页 / 网关错误时自动重试。
  Future<bool> uploadThumbnail(String fileId, Uint8List data) async {
    const maxAttempts = 5;
    for (var attempt = 1; ; attempt++) {
      final outcome = await _uploadThumbnailOnce(fileId, data);
      if (outcome != null) return outcome;
      if (attempt >= maxAttempts) return false;
      await Future<void>.delayed(Duration(milliseconds: 200 * attempt));
    }
  }

  /// 返回 true=成功，false=明确失败（不重试），null=可重试（非 JSON / 网关错误）
  Future<bool?> _uploadThumbnailOnce(String fileId, Uint8List data) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final uri = Uri.parse('$baseUrl/api/files/$fileId/thumb');
      final req = await client.openUrl('PUT', uri).timeout(const Duration(seconds: 20));
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      req.headers.set(HttpHeaders.contentTypeHeader, 'image/jpeg');
      req.contentLength = data.length;
      req.add(data);
      final resp = await req.close().timeout(const Duration(seconds: 60));
      final text = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 30));
      if (resp.statusCode == 200) {
        final d = _tryDecodeMap(text);
        if (d != null && d['ok'] == true) return true;
        return null; // 返回了非预期内容（例如被分流到其他服务的网页）
      }
      final code = _jsonCode(text);
      if (resp.statusCode == 401 || resp.statusCode == 404 || resp.statusCode == 400 || resp.statusCode == 413) {
        return false;
      }
      if (code != null && resp.statusCode < 500 && resp.statusCode != 429) return false;
      return null;
    } on TimeoutException {
      return null;
    } on SocketException {
      return null;
    } on HttpException {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 下载指定文件/缩略图到内存；文件不存在（服务端明确返回 404）时返回 null。
  /// 固定域名隧道被分流返回网页 / 网关错误时自动重试，避免把网页当成图片缓存下来。
  Future<Uint8List?> fetchFileBytes(String fileId, {String kind = 'content', int maxBytes = 48 * 1024 * 1024}) async {
    const maxAttempts = 6;
    for (var attempt = 1; ; attempt++) {
      try {
        return await _fetchFileBytesOnce(fileId, kind: kind, maxBytes: maxBytes);
      } on _RetryableNonJson catch (e) {
        if (attempt >= maxAttempts) {
          throw failureForNonJsonResponse(status: e.status, body: e.body, contentType: e.contentType);
        }
        await Future<void>.delayed(Duration(milliseconds: 200 * attempt));
      }
    }
  }

  Future<Uint8List?> _fetchFileBytesOnce(
    String fileId, {
    required String kind,
    required int maxBytes,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final uri = Uri.parse('$baseUrl/api/files/$fileId/$kind');
      final req = await client.openUrl('GET', uri).timeout(const Duration(seconds: 20));
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      final resp = await req.close().timeout(const Duration(seconds: 60));
      final ct = (resp.headers.contentType?.mimeType ?? '').toLowerCase();
      if (resp.statusCode == 404) {
        final text = await resp.transform(utf8.decoder).join();
        final code = _jsonCode(text);
        if (code == 'THUMB_NOT_FOUND' || code == 'FILE_NOT_FOUND' || code == 'FILE_MISSING') return null;
        throw _RetryableNonJson(404, text, ct);
      }
      if (resp.statusCode == 401) {
        await resp.drain<void>();
        throw UnauthorizedException();
      }
      if (resp.statusCode != 200) {
        final text = await resp.transform(utf8.decoder).join();
        final code = _jsonCode(text);
        if (resp.statusCode >= 500 || resp.statusCode == 429 || code == null) {
          throw _RetryableNonJson(resp.statusCode, text, ct);
        }
        throw SyncException('下载失败（HTTP ${resp.statusCode}）', status: resp.statusCode, code: code);
      }
      if (ct.contains('text/html') || ct.contains('application/json') || ct.contains('text/plain')) {
        final text = await resp.transform(utf8.decoder).join();
        throw _RetryableNonJson(resp.statusCode, text, ct);
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp) {
        if (builder.length + chunk.length > maxBytes) {
          throw SyncException('文件过大，无法在内存中打开');
        }
        builder.add(chunk);
      }
      final bytes = builder.takeBytes();
      if (looksLikeHtmlBytes(bytes)) {
        throw _RetryableNonJson(200, String.fromCharCodes(bytes.take(200)), ct);
      }
      if (kind == 'thumb' && !looksLikeImageBytes(bytes)) {
        throw _RetryableNonJson(200, '缩略图内容不是有效图片', ct);
      }
      return bytes;
    } on SyncException {
      rethrow;
    } on TimeoutException {
      throw NetworkException('下载超时，请检查网络');
    } on SocketException catch (e) {
      throw NetworkException('网络中断：${e.message}');
    } on HttpException catch (e) {
      throw NetworkException('网络错误：${e.message}');
    } finally {
      client.close(force: true);
    }
  }

  /// 下载原文件到本地文件（流式写入临时文件后原子改名）。
  /// 固定域名隧道被分流返回网页 / 网关错误 / 传输不完整时自动重试。
  Future<void> downloadFile(
    String fileId,
    File dest, {
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    const maxAttempts = 6;
    for (var attempt = 1; ; attempt++) {
      try {
        await _downloadFileOnce(fileId, dest, onProgress: onProgress, isCancelled: isCancelled);
        return;
      } on _RetryableNonJson catch (e) {
        if (isCancelled?.call() == true) throw NetworkException('已取消');
        if (attempt >= maxAttempts) {
          throw failureForNonJsonResponse(status: e.status, body: e.body, contentType: e.contentType);
        }
        await Future<void>.delayed(Duration(milliseconds: 200 * attempt));
      }
    }
  }

  Future<void> _downloadFileOnce(
    String fileId,
    File dest, {
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    File? tmp;
    IOSink? sink;
    try {
      final uri = Uri.parse('$baseUrl/api/files/$fileId/content');
      final req = await client.openUrl('GET', uri).timeout(const Duration(seconds: 20));
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      final resp = await req.close().timeout(const Duration(seconds: 60));
      final ct = (resp.headers.contentType?.mimeType ?? '').toLowerCase();
      if (resp.statusCode == 401) {
        await resp.drain<void>();
        throw UnauthorizedException();
      }
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        final text = await resp.transform(utf8.decoder).join();
        final code = _jsonCode(text);
        if (resp.statusCode == 404 && (code == 'FILE_NOT_FOUND' || code == 'FILE_MISSING')) {
          throw SyncException(
            code == 'FILE_MISSING' ? '文件已不在电脑磁盘上（可能被移动或删除）' : '电脑端找不到该文件（索引可能已更新）',
            status: 404,
            code: code,
          );
        }
        if (resp.statusCode >= 500 || resp.statusCode == 429 || code == null) {
          throw _RetryableNonJson(resp.statusCode, text, ct);
        }
        throw SyncException('下载失败（HTTP ${resp.statusCode}）', status: resp.statusCode, code: code);
      }
      if (ct.contains('text/html') || ct.contains('application/json') || ct.contains('text/plain')) {
        final text = await resp.transform(utf8.decoder).join();
        throw _RetryableNonJson(resp.statusCode, text, ct);
      }
      final total = resp.contentLength > 0 ? resp.contentLength : 0;
      await dest.parent.create(recursive: true);
      tmp = File('${dest.path}.part');
      sink = tmp.openWrite();
      var received = 0;
      await for (final chunk in resp) {
        if (isCancelled?.call() == true) throw NetworkException('已取消');
        if (received == 0 && looksLikeHtmlBytes(chunk)) {
          throw _RetryableNonJson(200, '下载内容不是媒体文件（疑似隧道被分流返回了网页）', ct);
        }
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (total > 0 && received != total) {
        throw _RetryableNonJson(200, '下载内容不完整（$received/$total）', ct);
      }
      if (await dest.exists()) await dest.delete();
      await tmp.rename(dest.path);
    } on SyncException {
      rethrow;
    } on TimeoutException {
      throw NetworkException('下载超时，请检查网络');
    } on SocketException catch (e) {
      throw NetworkException('网络中断：${e.message}');
    } on HttpException catch (e) {
      throw NetworkException('网络错误：${e.message}');
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      if (tmp != null && await tmp.exists()) {
        try {
          await tmp.delete();
        } catch (_) {}
      }
      client.close(force: true);
    }
  }

  static Map<String, dynamic>? _tryDecodeMap(String text) {
    if (text.isEmpty) return null;
    try {
      final d = jsonDecode(text);
      if (d is Map) return Map<String, dynamic>.from(d);
    } catch (_) {}
    return null;
  }

  static String? _jsonCode(String text) => _tryDecodeMap(text)?['code']?.toString();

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
  ///
  /// 非 JSON 响应（例如固定域名隧道被其他机器分流、随机返回网页）会重试几次，
  /// 与 [_request] 保持一致的重试策略。
  Future<int> uploadChunk(String sessionId, int offset, Uint8List data) async {
    const maxAttempts = 5;
    for (var attempt = 1; ; attempt++) {
      try {
        return await _uploadChunkOnce(sessionId, offset, data);
      } on _RetryableNonJson catch (e) {
        if (attempt >= maxAttempts) {
          throw failureForNonJsonResponse(
            status: e.status,
            body: e.body,
            contentType: e.contentType,
          );
        }
        await Future<void>.delayed(Duration(milliseconds: 250 * attempt));
      }
    }
  }

  Future<int> _uploadChunkOnce(String sessionId, int offset, Uint8List data) async {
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
      if (status == 401) {
        throw UnauthorizedException(json?['error']?.toString() ?? '设备未授权或已被移除，请在电脑端重新生成配对码后重新配对');
      }
      if (json == null) {
        throw _RetryableNonJson(status, text, resp.headers.contentType?.mimeType);
      }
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
    for (var attempt = 1; ; attempt++) {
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
        // 同一文件有分片/完成请求正在处理，稍等重试（服务端会幂等返回）
        if (e.code == 'BUSY' && attempt < 6) {
          await Future<void>.delayed(Duration(milliseconds: 300 * attempt));
          continue;
        }
        rethrow;
      }
    }
  }

  /// 查询上传会话当前已接收偏移
  Future<int> getSessionOffset(String sessionId) async {
    final json = await _request('GET', '/api/upload/$sessionId');
    return (json['received'] as num?)?.toInt() ?? 0;
  }
}
