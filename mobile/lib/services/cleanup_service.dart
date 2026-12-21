import 'package:photo_manager/photo_manager.dart';

import '../models.dart';
import 'backup_engine.dart';

/// 清理手机原片前的备份核对索引（来自电脑端 `GET /api/files` 的全部条目）
///
/// 只有能在电脑端备份里找到对应文件的手机原片才允许删除：
/// - 新备份记录保存了 SHA-256，按 SHA-256 精确匹配（电脑端重名改名也能匹配上）；
/// - 旧备份记录没有 SHA-256，按「去掉重名后缀的文件名 + 文件大小」匹配。
class RemoteBackupIndex {
  RemoteBackupIndex._(this._sha256, this._nameSize);

  final Set<String> _sha256;
  final Set<String> _nameSize;

  /// [deviceId] 非空时只认可该设备上传的备份，避免误把其他手机的备份当成自己的
  factory RemoteBackupIndex.fromFiles(Iterable<BackedUpFile> files, {String? deviceId}) {
    final shaSet = <String>{};
    final nameSizeSet = <String>{};
    final filterDevice = deviceId != null && deviceId.isNotEmpty;
    for (final f in files) {
      if (filterDevice && f.deviceId.isNotEmpty && f.deviceId != deviceId) continue;
      final sha = f.sha256.trim().toLowerCase();
      if (sha.isNotEmpty) shaSet.add(sha);
      if (f.name.trim().isNotEmpty) {
        nameSizeSet.add('${normalizeBackupName(f.name)}|${f.size}');
      }
    }
    return RemoteBackupIndex._(shaSet, nameSizeSet);
  }

  int get length => _sha256.length;

  bool matches({required String name, required int size, String? sha256}) {
    final sha = (sha256 ?? '').trim().toLowerCase();
    if (sha.isNotEmpty) return _sha256.contains(sha);
    return _nameSize.contains('${normalizeBackupName(name)}|$size');
  }
}

/// 去掉电脑端为重名文件自动追加的 ` (1)` / ` (2)` 后缀（保留扩展名）
String normalizeBackupName(String name) {
  final trimmed = name.trim();
  final dot = trimmed.lastIndexOf('.');
  final base = dot > 0 ? trimmed.substring(0, dot) : trimmed;
  final ext = dot > 0 ? trimmed.substring(dot) : '';
  return base.replaceFirst(RegExp(r' \(\d+\)$'), '') + ext;
}

/// 本地可清理的已备份原片
class CleanupItem {
  CleanupItem({
    required this.asset,
    required this.key,
    required this.name,
    required this.size,
    required this.verified,
  });

  final AssetEntity asset;

  /// 本地备份记录 key：`${assetId}:${modifiedMillis}`
  final String key;
  final String name;
  final int size;

  /// 是否已在电脑端备份中找到对应文件
  final bool verified;

  String get assetId => asset.id;
  bool get isVideo => asset.type == AssetType.video;
}

class CleanupScan {
  CleanupScan({
    required this.items,
    required this.unverifiedCount,
    required this.staleKeys,
  });

  /// 已核对电脑端确有备份、可以安全删除的原片
  final List<CleanupItem> items;

  /// 本地有已备份记录但未在电脑端找到对应备份（或文件读不到）的数量，不参与删除
  final int unverifiedCount;

  /// 本地有已备份记录但相册里已不存在的 key（可清理掉残留记录）
  final List<String> staleKeys;
}

/// 扫描手机相册，找出「本地记录已备份」且「电脑端备份里确实存在」的原片。
///
/// 只读取相册信息，不会修改或删除任何文件。
Future<CleanupScan> scanBackedUpAssets({
  required Map<String, int> backedUp,
  required Map<String, String> backedUpSha,
  required RemoteBackupIndex remote,
  void Function(int scanned, int total)? onScanProgress,
  void Function(int verified, int total)? onVerifyProgress,
  bool Function()? isCancelled,
}) async {
  if (backedUp.isEmpty) {
    return CleanupScan(items: [], unverifiedCount: 0, staleKeys: const []);
  }
  final paths = await PhotoManager.getAssetPathList(onlyAll: true, type: RequestType.common);
  if (paths.isEmpty) {
    return CleanupScan(items: [], unverifiedCount: 0, staleKeys: backedUp.keys.toList());
  }
  final all = paths.first;
  final total = await all.assetCountAsync;
  const pageSize = 200;
  final candidates = <AssetEntity>[];
  final existingKeys = <String>{};
  for (var page = 0; page * pageSize < total; page++) {
    if (isCancelled?.call() == true) {
      return CleanupScan(items: [], unverifiedCount: 0, staleKeys: const []);
    }
    final batch = await all.getAssetListPaged(page: page, size: pageSize);
    if (batch.isEmpty) break;
    for (final a in batch) {
      if (a.type != AssetType.image && a.type != AssetType.video) continue;
      final k = assetKey(a);
      existingKeys.add(k);
      if (backedUp.containsKey(k)) candidates.add(a);
    }
    onScanProgress?.call(((page + 1) * pageSize).clamp(0, total), total);
  }
  final staleKeys = backedUp.keys.where((k) => !existingKeys.contains(k)).toList();

  final items = <CleanupItem>[];
  var unverified = 0;
  var done = 0;
  const batchSize = 8;
  for (var i = 0; i < candidates.length; i += batchSize) {
    if (isCancelled?.call() == true) break;
    final part = candidates.skip(i).take(batchSize).toList();
    final results = await Future.wait(part.map((a) async {
      final k = assetKey(a);
      try {
        final name = await resolveAssetName(a);
        final file = await a.originFile ?? await a.file;
        if (file == null) return null;
        final stat = await file.stat();
        if (stat.size <= 0) return null;
        final ok = remote.matches(name: name, size: stat.size, sha256: backedUpSha[k]);
        return CleanupItem(asset: a, key: k, name: name, size: stat.size, verified: ok);
      } catch (_) {
        return null;
      }
    }));
    for (final r in results) {
      if (r == null) {
        unverified++;
      } else if (r.verified) {
        items.add(r);
      } else {
        unverified++;
      }
    }
    done += part.length;
    onVerifyProgress?.call(done, candidates.length);
  }
  items.sort((a, b) => b.asset.modifiedDateTime.compareTo(a.asset.modifiedDateTime));
  return CleanupScan(items: items, unverifiedCount: unverified, staleKeys: staleKeys);
}

/// 调用系统删除接口删除手机上的原片（Android 11+ 会弹出系统确认框）。
///
/// 返回实际被删除的 assetId 列表；用户在系统弹窗点取消时返回空列表。
Future<List<String>> deleteLocalAssets(List<CleanupItem> targets) async {
  if (targets.isEmpty) return const [];
  final ids = targets.map((t) => t.assetId).toList();
  final deleted = await PhotoManager.editor.deleteWithIds(ids);
  return deleted.whereType<String>().toList();
}
