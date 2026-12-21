import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:photo_manager/photo_manager.dart';

import '../api/sync_api.dart';
import '../models.dart';
import 'foreground_service.dart';
import 'settings_store.dart';

enum BackupPhase { idle, scanning, running, stopping, done, error }

class FailedItem {
  FailedItem(this.name, this.error);

  final String name;
  final String error;
}

bool isPermissionGranted(PermissionState state) =>
    state == PermissionState.authorized || state == PermissionState.limited;

String assetKey(AssetEntity asset) => '${asset.id}:${asset.modifiedDateTime.millisecondsSinceEpoch}';

/// 解析文件名：优先相册标题；没有扩展名时按类型补全；去掉路径分隔符
Future<String> resolveAssetName(AssetEntity asset) async {
  String? title = asset.title;
  if (title == null || title.trim().isEmpty) {
    try {
      title = await asset.titleAsync;
    } catch (_) {
      title = null;
    }
  }
  final isVideo = asset.type == AssetType.video;
  var name = (title ?? '').trim().replaceAll(RegExp(r'[\\/]'), '_');
  if (name.isEmpty) {
    return '${isVideo ? 'VID' : 'IMG'}_${asset.id}.${isVideo ? 'mp4' : 'jpg'}';
  }
  if (!name.contains('.')) name = '$name.${isVideo ? 'mp4' : 'jpg'}';
  return name;
}

String guessMime(String name, bool isVideo) {
  final dot = name.lastIndexOf('.');
  final ext = dot >= 0 ? name.substring(dot + 1).toLowerCase() : '';
  switch (ext) {
    case 'jpg':
    case 'jpeg':
      return 'image/jpeg';
    case 'png':
      return 'image/png';
    case 'gif':
      return 'image/gif';
    case 'webp':
      return 'image/webp';
    case 'heic':
    case 'heif':
      return 'image/heic';
    case 'bmp':
      return 'image/bmp';
    case 'mp4':
    case 'm4v':
      return 'video/mp4';
    case 'mov':
      return 'video/quicktime';
    case 'mkv':
      return 'video/x-matroska';
    case 'webm':
      return 'video/webm';
    case '3gp':
      return 'video/3gpp';
    case 'avi':
      return 'video/x-msvideo';
    default:
      return isVideo ? 'video/mp4' : 'image/jpeg';
  }
}

/// 备份引擎：扫描相册 → 跳过本地已备份 → 逐个计算 SHA-256 → 分片上传（断点续传）→ 校验完成
///
/// 首版只做备份：不会删除或修改手机上的任何照片/视频。
class BackupEngine extends ChangeNotifier {
  BackupEngine(this.store);

  final SettingsStore store;

  BackupPhase _phase = BackupPhase.idle;
  int _totalCount = 0;
  int _doneCount = 0;
  int _uploadedCount = 0;
  int _dedupedCount = 0;
  int _skippedLocalCount = 0;
  int _failedCount = 0;
  int _uploadedBytes = 0;
  int _currentFileSent = 0;
  int _currentFileSize = 0;
  double _speedBps = 0;
  String _currentName = '';
  String _stage = '';
  String? _fatalError;
  String? _notice;
  bool _cancelled = false;
  String _activeBaseUrl = '';
  final List<FailedItem> _failures = [];
  DateTime _lastSpeedAt = DateTime.now();
  int _bytesSinceSpeed = 0;

  BackupPhase get phase => _phase;
  bool get isBusy => _phase == BackupPhase.scanning || _phase == BackupPhase.running || _phase == BackupPhase.stopping;
  bool get isRunning => _phase == BackupPhase.scanning || _phase == BackupPhase.running;
  int get totalCount => _totalCount;
  int get doneCount => _doneCount;
  int get uploadedCount => _uploadedCount;
  int get dedupedCount => _dedupedCount;
  int get skippedLocalCount => _skippedLocalCount;
  int get failedCount => _failedCount;
  int get uploadedBytes => _uploadedBytes;
  double get speedBps => _speedBps;
  String get currentName => _currentName;
  String get stage => _stage;
  String? get fatalError => _fatalError;
  String? get notice => _notice;
  String get activeBaseUrl => _activeBaseUrl;
  List<FailedItem> get failures => List.unmodifiable(_failures);

  double get overallProgress => _totalCount == 0 ? 0 : (_doneCount / _totalCount).clamp(0.0, 1.0);
  int get currentFileSize => _currentFileSize;
  double get currentFileProgress => _currentFileSize <= 0 ? 0 : (_currentFileSent / _currentFileSize).clamp(0.0, 1.0);

  void cancel() {
    if (!isBusy) return;
    _cancelled = true;
    if (_phase == BackupPhase.running) {
      _phase = BackupPhase.stopping;
      notifyListeners();
    }
  }

  void resetNotice() {
    _notice = null;
    notifyListeners();
  }

  Future<void> start({bool manual = false}) async {
    if (isBusy) return;
    final settings = store.settings;
    if (!settings.paired) {
      _fatalError = '尚未连接电脑，请先在「设置」中连接电脑';
      _phase = BackupPhase.error;
      notifyListeners();
      return;
    }

    _cancelled = false;
    _fatalError = null;
    _notice = null;
    _failures.clear();
    _totalCount = 0;
    _doneCount = 0;
    _uploadedCount = 0;
    _dedupedCount = 0;
    _skippedLocalCount = 0;
    _failedCount = 0;
    _uploadedBytes = 0;
    _currentName = '';
    _currentFileSent = 0;
    _currentFileSize = 0;
    _speedBps = 0;
    _bytesSinceSpeed = 0;
    _stage = settings.onlySelected ? '读取勾选的文件' : '扫描相册';
    _lastSpeedAt = DateTime.now();
    _phase = BackupPhase.scanning;
    notifyListeners();

    var serviceStarted = false;
    try {
      final permission = await PhotoManager.requestPermissionExtend();
      if (!isPermissionGranted(permission)) {
        _fatalError = '未授权访问相册：请在系统设置中允许 Tunwell 读取照片和视频';
        _phase = BackupPhase.error;
        return;
      }

      final pending = <AssetEntity>[];
      if (settings.onlySelected) {
        if (!settings.hasSelection) {
          _notice = '还没有勾选要备份的内容：请点击「备份范围」勾选文件后再开始';
          _phase = BackupPhase.done;
          return;
        }
        final selected = await _collectSelectedAssets(settings);
        if (_cancelled) {
          _phase = BackupPhase.idle;
          _notice = '已停止备份';
          return;
        }
        for (final asset in selected) {
          _totalCount++;
          if (settings.backedUp.containsKey(assetKey(asset))) {
            _skippedLocalCount++;
            _doneCount++;
          } else {
            pending.add(asset);
          }
        }
        notifyListeners();
      } else {
        final paths = await PhotoManager.getAssetPathList(onlyAll: true, type: RequestType.common);
        if (paths.isEmpty) {
          _notice = '相册里还没有照片或视频';
          _phase = BackupPhase.done;
          return;
        }
        final all = paths.first;
        final assetTotal = await all.assetCountAsync;
        const pageSize = 200;
        for (var page = 0; page * pageSize < assetTotal; page++) {
          if (_cancelled) break;
          final batch = await all.getAssetListPaged(page: page, size: pageSize);
          if (batch.isEmpty) break;
          for (final asset in batch) {
            if (asset.type != AssetType.image && asset.type != AssetType.video) continue;
            _totalCount++;
            if (settings.backedUp.containsKey(assetKey(asset))) {
              _skippedLocalCount++;
              _doneCount++;
            } else {
              pending.add(asset);
            }
          }
          notifyListeners();
        }
      }

      if (_cancelled) {
        _phase = BackupPhase.idle;
        _notice = '已停止备份';
        return;
      }
      if (pending.isEmpty) {
        _notice = settings.onlySelected ? '勾选的内容都已备份，无需上传' : '所有照片和视频都已备份，无需上传';
        await store.update(store.settings.copyWith(lastBackupAt: DateTime.now().millisecondsSinceEpoch));
        _phase = BackupPhase.done;
        return;
      }

      _phase = BackupPhase.running;
      _activeBaseUrl = settings.primaryUrl;
      notifyListeners();

      await ForegroundService.start('正在备份 ${pending.length} 个文件…');
      serviceStarted = true;

      var next = 0;
      Future<void> worker() async {
        while (!_cancelled && _fatalError == null) {
          if (next >= pending.length) return;
          final asset = pending[next++];
          await _processAsset(asset);
        }
      }

      await Future.wait(List.generate(2, (_) => worker()));

      if (_fatalError != null) {
        _phase = BackupPhase.error;
      } else {
        if (_uploadedCount > 0 || _dedupedCount > 0) {
          await store.update(store.settings.copyWith(lastBackupAt: DateTime.now().millisecondsSinceEpoch));
        }
        _phase = BackupPhase.done;
        if (_cancelled) {
          _notice = '已停止备份，下次开始会从断点继续';
        } else if (_failedCount > 0) {
          _notice = '备份完成：新上传 $_uploadedCount 个，失败 $_failedCount 个（再次开始会自动重试失败项）';
        } else {
          final dedupe = _dedupedCount > 0 ? '，电脑端已存在 $_dedupedCount 个' : '';
          _notice = '备份完成：新上传 $_uploadedCount 个$dedupe';
        }
      }
    } catch (e) {
      _fatalError = '备份中断：${_describeError(e)}';
      _phase = BackupPhase.error;
    } finally {
      if (serviceStarted) await ForegroundService.stop();
      _currentName = '';
      _currentFileSent = 0;
      _currentFileSize = 0;
      _speedBps = 0;
      _stage = '';
      notifyListeners();
    }
  }

  /// 汇总勾选的相册与单个文件（按 assetId 去重，按修改时间倒序）
  Future<List<AssetEntity>> _collectSelectedAssets(AppSettings settings) async {
    final byId = <String, AssetEntity>{};

    // 1) 勾选的单个文件：分批并发查询，已删除的文件会被跳过
    const batchSize = 20;
    for (var i = 0; i < settings.selectedAssetIds.length; i += batchSize) {
      if (_cancelled) break;
      final ids = settings.selectedAssetIds.skip(i).take(batchSize);
      final batch = await Future.wait(ids.map((id) async {
        try {
          return await AssetEntity.fromId(id);
        } catch (_) {
          return null;
        }
      }));
      for (final a in batch) {
        if (a != null) byId[a.id] = a;
      }
      notifyListeners();
    }

    // 2) 勾选的相册：整本相册（包括之后新增的文件）
    for (final albumId in settings.selectedAlbumIds) {
      if (_cancelled) break;
      try {
        final album = await AssetPathEntity.fromId(albumId);
        final count = await album.assetCountAsync;
        const pageSize = 200;
        for (var page = 0; page * pageSize < count; page++) {
          if (_cancelled) break;
          final batch = await album.getAssetListPaged(page: page, size: pageSize);
          if (batch.isEmpty) break;
          for (final a in batch) {
            byId[a.id] = a;
          }
        }
      } catch (_) {
        /* 相册可能已被删除，忽略 */
      }
      notifyListeners();
    }

    final list = byId.values
        .where((a) => a.type == AssetType.image || a.type == AssetType.video)
        .toList()
      ..sort((a, b) => b.modifiedDateTime.compareTo(a.modifiedDateTime));
    return list;
  }

  Future<void> _processAsset(AssetEntity asset) async {
    final settings = store.settings;
    final name = await resolveAssetName(asset);
    _currentName = name;
    _currentFileSent = 0;
    _currentFileSize = 0;
    _stage = '校验文件';
    notifyListeners();

    final endpoints = <String>[_activeBaseUrl];
    if (settings.fallbackUrl.isNotEmpty && settings.fallbackUrl != _activeBaseUrl) {
      endpoints.add(settings.fallbackUrl);
    }

    SyncException? lastError;
    for (final base in endpoints) {
      if (_cancelled || _fatalError != null) break;
      try {
        await _uploadAsset(asset, name, base);
        if (_activeBaseUrl != base) _activeBaseUrl = base;
        return;
      } on UnauthorizedException catch (e) {
        _fatalError = e.message;
        notifyListeners();
        return;
      } on SyncException catch (e) {
        lastError = e;
        // 地址不通 / 隧道地址已变化：尝试备用地址（如家里的局域网地址）
        if (e is NetworkException || e is EndpointChangedException) continue;
        break;
      } catch (e) {
        lastError = SyncException(_describeError(e));
        break;
      }
    }

    if (_cancelled || _fatalError != null) return;
    _failedCount++;
    _doneCount++;
    _failures.add(FailedItem(name, lastError?.message ?? '未知错误'));
    notifyListeners();
  }

  Future<void> _uploadAsset(AssetEntity asset, String name, String baseUrl) async {
    final settings = store.settings;
    final file = await asset.originFile ?? await asset.file;
    if (file == null) throw SyncException('无法读取手机上的文件');
    final stat = await file.stat();
    if (stat.size <= 0) throw SyncException('文件内容为空');

    _currentFileSize = stat.size;
    _currentFileSent = 0;
    _stage = '校验文件';
    notifyListeners();

    final mime = guessMime(name, asset.type == AssetType.video);
    final sha = await _sha256(file);
    if (_cancelled) return;

    final api = SyncApi(baseUrl, token: settings.deviceToken, deviceModel: settings.deviceModel);
    try {
      final init = await _retry(() => api.initUpload(
            sha256: sha,
            size: stat.size,
            name: name,
            mtime: asset.modifiedDateTime.millisecondsSinceEpoch,
            mime: mime,
          ));
      if (init.existed) {
        if (init.fileId != null && init.fileId!.isNotEmpty) {
          await _uploadThumb(api, asset, init.fileId!);
        }
        await _markDone(asset, deduped: true);
        return;
      }
      final sid = init.sessionId;
      if (sid == null) throw SyncException('服务器未返回上传会话');

      var offset = init.offset;
      _currentFileSent = offset;
      final chunkSize = math.max(64 * 1024, init.chunkSize ?? settings.chunkSize);
      _stage = '上传中';
      notifyListeners();

      var completeAttempts = 0;
      while (true) {
        await _sendChunks(api, sid, file, offset, stat.size, chunkSize);
        try {
          final done = await _retry(() => api.complete(sid, sha));
          if (!done.verified) throw SyncException('电脑端校验未通过');
          if (done.fileId != null && done.fileId!.isNotEmpty) {
            await _uploadThumb(api, asset, done.fileId!);
          }
          await _markDone(asset, deduped: done.existed);
          return;
        } on IncompleteException catch (e) {
          completeAttempts++;
          if (completeAttempts >= 3) rethrow;
          offset = e.received ?? 0;
          if (offset >= stat.size) {
            await Future<void>.delayed(const Duration(seconds: 1));
          }
        }
      }
    } finally {
      api.close();
    }
  }

  /// 上传缩略图（首页画廊用）：失败不影响备份结果
  Future<void> _uploadThumb(SyncApi api, AssetEntity asset, String fileId) async {
    try {
      final bytes = await asset.thumbnailDataWithSize(const ThumbnailSize(480, 480), quality: 72);
      if (bytes == null || bytes.isEmpty || bytes.length > 2 * 1024 * 1024) return;
      await api.uploadThumbnail(fileId, bytes);
    } catch (_) {
      /* 缩略图上传失败忽略，画廊会回退到原图或占位图 */
    }
  }

  Future<void> _sendChunks(SyncApi api, String sid, File file, int offset, int size, int chunkSize) async {
    if (offset >= size) return;
    final raf = await file.open();
    try {
      while (offset < size) {
        if (_cancelled) throw NetworkException('已取消');
        final len = math.min(chunkSize, size - offset);
        await raf.setPosition(offset);
        final bytes = await raf.read(len);
        if (bytes.isEmpty) throw SyncException('读取文件失败（文件可能已被移动或删除）');
        try {
          final received = await _retry(() => api.uploadChunk(sid, offset, bytes));
          if (received > offset) _onBytesSent(received - offset);
          offset = received;
        } on OffsetMismatchException catch (e) {
          offset = e.received ?? offset;
        }
        _currentFileSent = offset;
        _updateSpeed();
        ForegroundService.update(
            '已完成 $_doneCount/$_totalCount · $_currentName ${(currentFileProgress * 100).toStringAsFixed(0)}%');
        notifyListeners();
      }
    } finally {
      await raf.close();
    }
  }

  Future<String> _sha256(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  Future<T> _retry<T>(Future<T> Function() fn, {int attempts = 3}) async {
    for (var i = 0; ; i++) {
      try {
        return await fn();
      } on NetworkException {
        if (_cancelled || i >= attempts - 1) rethrow;
        await Future<void>.delayed(Duration(seconds: 2 << i));
      }
    }
  }

  Future<void> _markDone(AssetEntity asset, {required bool deduped}) async {
    if (deduped) {
      _dedupedCount++;
    } else {
      _uploadedCount++;
    }
    _doneCount++;
    _currentFileSent = _currentFileSize;
    await store.markBackedUp({assetKey(asset): DateTime.now().millisecondsSinceEpoch});
    notifyListeners();
  }

  void _onBytesSent(int n) {
    _uploadedBytes += n;
    _bytesSinceSpeed += n;
  }

  void _updateSpeed() {
    final now = DateTime.now();
    final elapsed = now.difference(_lastSpeedAt).inMilliseconds;
    if (elapsed < 1000) return;
    final instant = _bytesSinceSpeed * 1000 / elapsed;
    _speedBps = _speedBps == 0 ? instant : _speedBps * 0.6 + instant * 0.4;
    _bytesSinceSpeed = 0;
    _lastSpeedAt = now;
  }

  String _describeError(Object e) {
    if (e is SyncException) return e.message;
    if (e is FileSystemException) return '读写文件失败：${e.message}';
    return e.toString();
  }
}
