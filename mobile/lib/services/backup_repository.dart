import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import '../api/sync_api.dart';
import '../models.dart';
import 'device_identity.dart';
import 'settings_store.dart';
import 'thumb_codec.dart';

export 'thumb_codec.dart' show kThumbMaxBytes, encodeThumbJpeg;

/// 从电脑恢复文件到手机相册的结果
class RestoreOutcome {
  RestoreOutcome({required this.saved, required this.failures});

  final int saved;
  final List<String> failures;

  bool get ok => failures.isEmpty;
}

/// 从电脑删除备份文件的结果
class DeleteOutcome {
  DeleteOutcome({required this.deleted, required this.failures});

  final int deleted;
  final List<String> failures;

  bool get ok => failures.isEmpty;
}

/// 电脑端已备份文件的画廊仓库：
/// - 按手机型号 / 媒体类型（默认图片）分页拉取 `/api/files`
/// - 缩略图与原图磁盘缓存（按 fileId 存放临时目录）
/// - 自动在主/备地址间切换；Token 失效时用设备标识免配对重连
/// - 下载原文件并保存到手机相册（恢复）、删除电脑端备份与对应缓存
class BackupRepository extends ChangeNotifier {
  BackupRepository(this.store, {Future<Directory> Function()? temporaryDirectory})
      : _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory;

  final SettingsStore store;

  /// 测试可注入临时目录；生产环境使用系统缓存目录
  final Future<Directory> Function() _temporaryDirectory;

  static const int pageSize = 60;

  bool _loading = false;
  bool _loadingMore = false;
  bool _checking = false;
  String? _error;
  String? _serverError;
  bool _online = false;
  ServerInfo? _serverInfo;
  List<BackedUpFile> _files = [];
  int _total = 0;
  List<DeviceSource> _sources = [];
  String _mediaType = 'image';
  String? _modelFilter;
  String? _activeBase;
  bool _disposed = false;

  bool get loading => _loading;
  bool get loadingMore => _loadingMore;
  bool get checking => _checking;
  String? get error => _error;
  String? get serverError => _serverError;
  bool get online => _online;
  ServerInfo? get serverInfo => _serverInfo;
  List<BackedUpFile> get files => _files;
  int get total => _total;
  List<DeviceSource> get sources => _sources;
  List<ModelGroup> get models => groupSourcesByModel(_sources);
  String get mediaType => _mediaType;
  String? get modelFilter => _modelFilter;
  String get activeBaseUrl => _activeBase ?? store.settings.primaryUrl;
  bool get hasMore => _files.length < _total;

  Map<String, String> get mediaHeaders {
    final s = store.settings;
    return {
      if (s.deviceToken.isNotEmpty) 'Authorization': 'Bearer ${s.deviceToken}',
      if (s.deviceModel.isNotEmpty) 'X-Device-Model': s.deviceModel,
    };
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  List<String> _endpoints() {
    final s = store.settings;
    final list = <String>[
      if (_activeBase != null && _activeBase!.isNotEmpty) _activeBase!,
      if (s.primaryUrl.isNotEmpty) s.primaryUrl,
      if (s.fallbackUrl.isNotEmpty) s.fallbackUrl,
    ];
    final seen = <String>{};
    return list.where((e) => seen.add(e)).toList();
  }

  SyncApi _apiFor(String base) {
    final s = store.settings;
    return SyncApi(base, token: s.deviceToken, deviceModel: s.deviceModel);
  }

  /// 用设备标识向电脑端换取新 Token（同一台手机免配对重连）
  Future<bool> _tryReauth(String base) async {
    final uid = await ensureDeviceUid(store);
    if (uid.isEmpty) return false;
    final s = store.settings;
    final api = SyncApi(base);
    try {
      final pair = await api.reauth(
        deviceUid: uid,
        deviceName: s.deviceName,
        deviceModel: s.deviceModel,
      );
      await store.update(s.copyWith(
        deviceToken: pair.deviceToken,
        deviceId: pair.deviceId,
        serverName: pair.serverName,
        chunkSize: pair.chunkSize,
      ));
      return true;
    } catch (_) {
      return false;
    } finally {
      api.close();
    }
  }

  /// 在可用地址间依次尝试；Token 失效时自动免配对重连一次
  Future<T> _run<T>(Future<T> Function(SyncApi api, String base) fn, {bool allowReauth = true}) async {
    SyncException? last;
    var reauthTried = false;
    while (true) {
      final endpoints = _endpoints();
      var retryAfterReauth = false;
      for (final base in endpoints) {
        final api = _apiFor(base);
        try {
          final result = await fn(api, base);
          _activeBase = base;
          return result;
        } on UnauthorizedException catch (e) {
          last = e;
          if (!reauthTried && allowReauth) {
            reauthTried = true;
            if (await _tryReauth(base)) {
              retryAfterReauth = true;
              break;
            }
          }
          rethrow;
        } on SyncException catch (e) {
          last = e;
          if (e is NetworkException || e is EndpointChangedException) continue;
          rethrow;
        } catch (e) {
          last = SyncException('$e');
          continue;
        } finally {
          api.close();
        }
      }
      if (retryAfterReauth) continue;
      break;
    }
    throw last ?? NetworkException('无法连接到电脑，请检查电脑端相坞是否在线');
  }

  /// 检测电脑端连接状态（设置页「检测连接」/ 首页刷新使用）
  Future<void> checkConnection() async {
    if (!store.settings.paired) {
      _online = false;
      _serverInfo = null;
      _serverError = null;
      _safeNotify();
      return;
    }
    if (_checking) return;
    _checking = true;
    _safeNotify();
    try {
      final info = await _run((api, base) => api.me());
      _serverInfo = info;
      _online = true;
      _serverError = null;
    } catch (e) {
      _online = false;
      _serverInfo = null;
      _serverError = _describe(e);
    } finally {
      _checking = false;
      _safeNotify();
    }
  }

  /// 刷新当前筛选条件下的第一页文件与电脑端状态（清空缩略图失败冷却，重新尝试加载）
  Future<void> refresh() async {
    _thumbRetryAt.clear();
    if (!store.settings.paired) {
      _files = [];
      _total = 0;
      _sources = [];
      _error = null;
      _online = false;
      _serverInfo = null;
      _serverError = null;
      _safeNotify();
      return;
    }
    if (_loading) return;
    _loading = true;
    _error = null;
    _safeNotify();
    final type = _mediaType;
    final model = _modelFilter;
    try {
      final result = await _run((api, base) async {
        final info = await api.me();
        final page = await api.listFiles(limit: pageSize, offset: 0, type: type, model: model);
        return (info, page);
      });
      if (type != _mediaType || model != _modelFilter) return; // 期间切换了筛选条件
      _serverInfo = result.$1;
      _online = true;
      _serverError = null;
      _files = result.$2.items;
      _total = result.$2.total;
      _sources = result.$2.sources;
      _error = null;
    } catch (e) {
      _online = false;
      final msg = _describe(e);
      _error = msg;
      _serverError = msg;
    } finally {
      _loading = false;
      _safeNotify();
    }
  }

  /// 分页拉取电脑端全部已备份文件（清理手机原片前核对备份用）
  Future<List<BackedUpFile>> fetchAllFiles({void Function(int loaded, int total)? onProgress}) async {
    const limit = 100;
    final all = <BackedUpFile>[];
    var offset = 0;
    while (true) {
      final page = await _run((api, base) => api.listFiles(limit: limit, offset: offset));
      final seen = all.map((f) => f.id).toSet();
      all.addAll(page.items.where((f) => seen.add(f.id)));
      onProgress?.call(all.length, page.total);
      offset += page.items.length;
      if (page.items.isEmpty || all.length >= page.total) break;
    }
    return all;
  }

  /// 加载下一页
  Future<void> loadMore() async {
    if (_loading || _loadingMore || !hasMore) return;
    _loadingMore = true;
    _safeNotify();
    final type = _mediaType;
    final model = _modelFilter;
    final offset = _files.length;
    try {
      final page = await _run((api, base) => api.listFiles(
            limit: pageSize,
            offset: offset,
            type: type,
            model: model,
          ));
      if (type != _mediaType || model != _modelFilter) return;
      final seen = _files.map((f) => f.id).toSet();
      _files = [..._files, ...page.items.where((f) => seen.add(f.id))];
      _total = page.total;
      _sources = page.sources;
      _error = null;
    } catch (e) {
      _error = _describe(e);
    } finally {
      _loadingMore = false;
      _safeNotify();
    }
  }

  Future<void> setMediaType(String type) async {
    if (_mediaType == type) return;
    _mediaType = type;
    _modelFilter = null;
    _files = [];
    _total = 0;
    _sources = [];
    _error = null;
    _safeNotify();
    await refresh();
  }

  Future<void> setModelFilter(String? model) async {
    if (_modelFilter == model) return;
    _modelFilter = model;
    _files = [];
    _total = 0;
    _error = null;
    _safeNotify();
    await refresh();
  }

  void clearAll() {
    _thumbFutures.clear();
    _thumbRetryAt.clear();
    _files = [];
    _total = 0;
    _sources = [];
    _error = null;
    _serverError = null;
    _online = false;
    _serverInfo = null;
    _activeBase = null;
    _safeNotify();
  }

  /* ---------------- 缩略图 / 原图缓存 ---------------- */

  final Map<String, Future<File?>> _thumbFutures = {};
  final Map<String, DateTime> _thumbRetryAt = {};
  int _activeThumbLoads = 0;
  final List<Completer<void>> _thumbWaiters = [];
  Directory? _tempDir;

  /// 每次清空缓存时递增；在途的缩略图/原图请求据此丢弃结果，避免清空后又写回缓存。
  int _cacheGeneration = 0;

  /// 已成功从电脑端删除的文件 ID；在途加载不再为它们写缓存。
  final Set<String> _evictedFileIds = {};

  bool _cacheStillValid(String fileId, int generation) =>
      generation == _cacheGeneration && !_evictedFileIds.contains(fileId);

  Future<Directory> _cacheRoot() async {
    if (_tempDir != null) return _tempDir!;
    final base = await _temporaryDirectory();
    return Directory('${base.path}/tunwell_cache');
  }

  Future<Directory> _tempRoot() async {
    final cached = _tempDir;
    if (cached != null) return cached;
    final dir = await _cacheRoot();
    await dir.create(recursive: true);
    _tempDir = dir;
    return dir;
  }

  Future<T> _limited<T>(Future<T> Function() task) async {
    const maxConcurrent = 4;
    if (_activeThumbLoads >= maxConcurrent) {
      final c = Completer<void>();
      _thumbWaiters.add(c);
      await c.future;
    }
    _activeThumbLoads++;
    try {
      return await task();
    } finally {
      _activeThumbLoads--;
      if (_thumbWaiters.isNotEmpty) _thumbWaiters.removeAt(0).complete();
    }
  }

  /// 获取缩略图本地文件；视频没有缩略图时返回 null（界面显示占位图）。
  /// 加载失败不会永久缓存：稍后自动重试，手动刷新时立即重试。
  Future<File?> loadThumb(BackedUpFile f) {
    if (_evictedFileIds.contains(f.id)) return Future.value(null);
    final existing = _thumbFutures[f.id];
    if (existing != null) return existing;
    final retryAt = _thumbRetryAt[f.id];
    if (retryAt != null && DateTime.now().isBefore(retryAt)) return Future.value(null);
    final generation = _cacheGeneration;
    late final Future<File?> fut;
    fut = () async {
      try {
        final file = await _loadThumb(f, generation);
        if (!_cacheStillValid(f.id, generation)) return null;
        if (file == null) {
          _thumbRetryAt[f.id] = DateTime.now().add(const Duration(seconds: 4));
          if (identical(_thumbFutures[f.id], fut)) _thumbFutures.remove(f.id);
        }
        return file;
      } catch (_) {
        if (_cacheStillValid(f.id, generation)) {
          _thumbRetryAt[f.id] = DateTime.now().add(const Duration(seconds: 4));
        }
        if (identical(_thumbFutures[f.id], fut)) _thumbFutures.remove(f.id);
        return null;
      }
    }();
    _thumbFutures[f.id] = fut;
    return fut;
  }

  Future<File?> _loadThumb(BackedUpFile f, int generation) async {
    if (!_cacheStillValid(f.id, generation)) return null;
    final root = await _tempRoot();
    if (!_cacheStillValid(f.id, generation)) return null;
    final dir = Directory('${root.path}/thumbs');
    final cache = File('${dir.path}/${f.id}.jpg');
    if (await cache.exists()) {
      final len = await cache.length();
      // 缓存必须是合法图片且不超过 50KB（旧版本缓存的网页或超大缩略图会被丢弃重下）
      if (len > 0 && len <= kThumbMaxBytes && await _isValidCachedImage(cache)) {
        return _cacheStillValid(f.id, generation) ? cache : null;
      }
      try {
        await cache.delete();
      } catch (_) {}
    }
    if (!_cacheStillValid(f.id, generation)) return null;
    await dir.create(recursive: true);
    if (!_cacheStillValid(f.id, generation)) return null;
    return _limited(() async {
      if (!_cacheStillValid(f.id, generation)) return null;
      // 1) 优先取电脑端保存的缩略图（备份时手机上传，≤50KB）
      try {
        Uint8List? bytes =
            await _run((api, base) => api.fetchFileBytes(f.id, kind: 'thumb', maxBytes: 2 * 1024 * 1024));
        if (!_cacheStillValid(f.id, generation)) return null;
        if (bytes != null && bytes.isNotEmpty && looksLikeImageBytes(bytes)) {
          if (bytes.length > kThumbMaxBytes) {
            // 旧版本上传的缩略图超过 50KB：本地重新压缩到 50KB 以内并回传电脑端替换
            bytes = await _compressThumb(bytes);
          }
          if (bytes != null && bytes.isNotEmpty && bytes.length <= kThumbMaxBytes) {
            final saved = await _writeThumbCache(cache, bytes, fileId: f.id, generation: generation);
            return saved ? cache : null;
          }
        }
      } catch (_) {
        /* 回退原图 */
      }
      // 2) 旧备份没有缩略图：图片下载原图 → 本地生成 ≤50KB 缩略图缓存并传回电脑端，下次即可秒开
      if (f.isVideo) return null;
      try {
        final original = await ensureOriginal(f, generation: generation);
        final thumbBytes = await _buildThumbJpeg(original);
        if (thumbBytes != null && thumbBytes.isNotEmpty && thumbBytes.length <= kThumbMaxBytes) {
          final saved = await _writeThumbCache(cache, thumbBytes, fileId: f.id, generation: generation);
          if (!saved) return null;
          try {
            await _run((api, base) => api.uploadThumbnail(f.id, thumbBytes));
          } catch (_) {
            /* 回传失败不影响本地显示 */
          }
          return cache;
        }
        // 无法生成缩略图（如 HEIC）：直接用原图文件显示（显示时降采样）
        return _cacheStillValid(f.id, generation) ? original : null;
      } catch (_) {
        return null;
      }
    });
  }

  Future<bool> _writeThumbCache(
    File cache,
    Uint8List bytes, {
    required String fileId,
    required int generation,
  }) async {
    final tmp = File('${cache.path}.part');
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      if (!_cacheStillValid(fileId, generation)) {
        try {
          await tmp.delete();
        } catch (_) {}
        return false;
      }
      if (await cache.exists()) await cache.delete();
      await tmp.rename(cache.path);
      if (!_cacheStillValid(fileId, generation)) {
        try {
          await cache.delete();
        } catch (_) {}
        return false;
      }
      return true;
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      return false;
    }
  }

  /// 读取文件头校验缓存：不能是 HTML 网页，图片必须是合法图片头
  Future<bool> _isValidCachedImage(File file) async {
    try {
      final raf = await file.open();
      try {
        final head = await raf.read(16);
        if (head.isEmpty) return false;
        if (looksLikeHtmlBytes(head)) return false;
        return looksLikeImageBytes(head);
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  /// 原文件缓存校验：大小一致、不是网页；图片再校验文件头
  Future<bool> _isValidCachedOriginal(File file, BackedUpFile f) async {
    try {
      final raf = await file.open();
      try {
        final head = await raf.read(16);
        if (head.isEmpty) return false;
        if (looksLikeHtmlBytes(head)) return false;
        if (!f.isVideo) return looksLikeImageBytes(head);
        return true;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  Future<File> _originalFile(BackedUpFile f) async {
    final root = await _tempRoot();
    final dir = Directory('${root.path}/originals');
    await dir.create(recursive: true);
    final safeName = f.name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    return File('${dir.path}/${f.id}_$safeName');
  }

  /// 获取原图/原视频本地文件（已下载且大小一致时直接复用缓存）
  Future<File> ensureOriginal(
    BackedUpFile f, {
    void Function(int received, int total)? onProgress,
    int? generation,
  }) async {
    final gen = generation ?? _cacheGeneration;
    if (!_cacheStillValid(f.id, gen)) throw SyncException('文件已删除或缓存已清除，请重试');
    final dest = await _originalFile(f);
    if (!_cacheStillValid(f.id, gen)) throw SyncException('文件已删除或缓存已清除，请重试');
    if (await dest.exists()) {
      final len = await dest.length();
      if (len > 0 && (f.size <= 0 || len == f.size) && await _isValidCachedOriginal(dest, f)) return dest;
      try {
        await dest.delete();
      } catch (_) {}
    }
    await _run((api, base) => api.downloadFile(f.id, dest, onProgress: onProgress));
    if (!_cacheStillValid(f.id, gen)) {
      try {
        await dest.delete();
      } catch (_) {}
      throw SyncException('文件已删除或缓存已清除，请重试');
    }
    return dest;
  }

  /// 清空本机缓存（缩略图与缓存的原图/原视频）；不影响电脑端备份、配对和手机相册。
  Future<void> clearCache() async {
    _cacheGeneration += 1;
    _thumbFutures.clear();
    _thumbRetryAt.clear();
    final root = await _cacheRoot();
    _tempDir = null;
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {
      /* 缓存目录被占用或已删除时忽略；下次读取会重新创建 */
    }
    _safeNotify();
  }

  /// 删除单个文件的本机缓存（缩略图、原图/原视频及其 .part 临时文件）。
  Future<void> _evictCachedFile(BackedUpFile f) async {
    _evictedFileIds.add(f.id);
    _thumbFutures.remove(f.id);
    _thumbRetryAt.remove(f.id);
    try {
      final root = await _cacheRoot();
      final thumbsDir = Directory('${root.path}/thumbs');
      if (await thumbsDir.exists()) {
        await for (final entity in thumbsDir.list()) {
          if (entity is File) {
            final name = entity.uri.pathSegments.last;
            if (name == '${f.id}.jpg' || name == '${f.id}.jpg.part') {
              try {
                await entity.delete();
              } catch (_) {}
            }
          }
        }
      }
      final originalsDir = Directory('${root.path}/originals');
      if (await originalsDir.exists()) {
        await for (final entity in originalsDir.list()) {
          if (entity is File) {
            final name = entity.uri.pathSegments.last;
            if (name.startsWith('${f.id}_')) {
              try {
                await entity.delete();
              } catch (_) {}
            }
          }
        }
      }
    } catch (_) {
      /* 删除缓存失败不影响电脑端已删除的结果，可由「清除缓存数据」兜底 */
    }
  }

  void _removeFilesFromState(Set<String> removedIds) {
    final removed = _files.where((f) => removedIds.contains(f.id)).toList();
    if (removed.isEmpty) return;
    _files = _files.where((f) => !removedIds.contains(f.id)).toList();
    _total = _total > removed.length ? _total - removed.length : 0;
    final byDevice = <String, int>{};
    for (final f in removed) {
      byDevice[f.deviceId] = (byDevice[f.deviceId] ?? 0) + 1;
    }
    _sources = _sources
        .map((s) {
          final drop = byDevice[s.deviceId] ?? 0;
          if (drop == 0) return s;
          return DeviceSource(
            deviceId: s.deviceId,
            deviceName: s.deviceName,
            deviceModel: s.deviceModel,
            fileCount: s.fileCount > drop ? s.fileCount - drop : 0,
          );
        })
        .where((s) => s.fileCount > 0)
        .toList();
  }

  /// 删除电脑端备份文件并清理本机对应缓存；单个失败不影响其他文件。
  Future<DeleteOutcome> deleteFiles(
    List<BackedUpFile> targets, {
    void Function(int done, int total, String name)? onProgress,
  }) async {
    var deleted = 0;
    final failures = <String>[];
    final removedIds = <String>{};
    for (var i = 0; i < targets.length; i++) {
      final f = targets[i];
      onProgress?.call(i, targets.length, f.name);
      try {
        await _run((api, base) => api.deleteFile(f.id));
        await _evictCachedFile(f);
        removedIds.add(f.id);
        deleted++;
      } catch (e) {
        failures.add('${f.name}：${_describe(e)}');
      }
    }
    if (removedIds.isNotEmpty) _removeFilesFromState(removedIds);
    _safeNotify();
    return DeleteOutcome(deleted: deleted, failures: failures);
  }

  /// 下载并恢复到手机相册（图片存入相册，视频存入视频相册）
  Future<RestoreOutcome> restore(
    List<BackedUpFile> targets, {
    void Function(int done, int total, String name)? onProgress,
    void Function(int received, int total)? onDownloadProgress,
    bool Function()? isCancelled,
  }) async {
    var saved = 0;
    final failures = <String>[];
    for (var i = 0; i < targets.length; i++) {
      final f = targets[i];
      if (isCancelled?.call() == true) {
        failures.add('已取消');
        break;
      }
      onProgress?.call(i, targets.length, f.name);
      try {
        final file = await ensureOriginal(f, onProgress: onDownloadProgress);
        if (f.isVideo) {
          await PhotoManager.editor.saveVideo(file, title: f.name);
        } else {
          final bytes = await file.readAsBytes();
          await PhotoManager.editor.saveImage(bytes, filename: f.name, title: f.name);
        }
        saved++;
      } catch (e) {
        failures.add('${f.name}：${_describe(e)}');
      }
      onProgress?.call(i + 1, targets.length, f.name);
    }
    return RestoreOutcome(saved: saved, failures: failures);
  }

  /// 在后台 isolate 把原图压缩成 ≤50KB 的 JPEG 缩略图
  Future<Uint8List?> _buildThumbJpeg(File file) async {
    try {
      final bytes = await file.readAsBytes();
      return await Isolate.run(() => encodeThumbJpeg(bytes));
    } catch (_) {
      return null;
    }
  }

  /// 把已有图片字节（如旧版本上传的超大缩略图）在后台 isolate 重新压缩到 ≤50KB
  Future<Uint8List?> _compressThumb(Uint8List bytes) async {
    try {
      return await Isolate.run(() => encodeThumbJpeg(bytes));
    } catch (_) {
      return null;
    }
  }

  String _describe(Object e) {
    if (e is SyncException) return e.message;
    return e.toString();
  }
}
