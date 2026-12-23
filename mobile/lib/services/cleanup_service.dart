import 'package:photo_manager/photo_manager.dart';

import '../models.dart';
import 'backup_engine.dart';

/// 清理手机原片前的备份核对索引（来自电脑端 `GET /api/files` 的全部条目）
///
/// 只有能在电脑端备份里找到对应文件的手机原片才允许删除：
/// - 新备份记录保存了 SHA-256，按 SHA-256 精确匹配（电脑端重名改名也能匹配上）；
/// - 旧备份记录没有 SHA-256，按「去掉重名后缀的文件名 + 文件大小」匹配。
///
/// 同时记录每个匹配键对应的电脑端文件，清理时可一并删除电脑端备份。
class RemoteBackupIndex {
  RemoteBackupIndex._(this._bySha, this._byNameSize);

  final Map<String, List<BackedUpFile>> _bySha;
  final Map<String, List<BackedUpFile>> _byNameSize;

  /// [deviceId] 非空时只认可该设备上传的备份，避免误把其他手机的备份当成自己的
  factory RemoteBackupIndex.fromFiles(Iterable<BackedUpFile> files, {String? deviceId}) {
    final bySha = <String, List<BackedUpFile>>{};
    final byNameSize = <String, List<BackedUpFile>>{};
    final filterDevice = deviceId != null && deviceId.isNotEmpty;
    for (final f in files) {
      if (filterDevice && f.deviceId.isNotEmpty && f.deviceId != deviceId) continue;
      final sha = f.sha256.trim().toLowerCase();
      if (sha.isNotEmpty) bySha.putIfAbsent(sha, () => []).add(f);
      if (f.name.trim().isNotEmpty) {
        byNameSize.putIfAbsent('${normalizeBackupName(f.name)}|${f.size}', () => []).add(f);
      }
    }
    return RemoteBackupIndex._(bySha, byNameSize);
  }

  int get length => _bySha.length;

  /// 返回与该手机原片匹配的电脑端备份文件（未匹配到时为空列表）
  List<BackedUpFile> matchFiles({required String name, required int size, String? sha256}) {
    final sha = (sha256 ?? '').trim().toLowerCase();
    if (sha.isNotEmpty) return List.unmodifiable(_bySha[sha] ?? const <BackedUpFile>[]);
    return List.unmodifiable(_byNameSize['${normalizeBackupName(name)}|$size'] ?? const <BackedUpFile>[]);
  }

  bool matches({required String name, required int size, String? sha256}) =>
      matchFiles(name: name, size: size, sha256: sha256).isNotEmpty;
}

/// 去掉电脑端为重名文件自动追加的 ` (1)` / ` (2)` 后缀（保留扩展名）
String normalizeBackupName(String name) {
  final trimmed = name.trim();
  final dot = trimmed.lastIndexOf('.');
  final base = dot > 0 ? trimmed.substring(0, dot) : trimmed;
  final ext = dot > 0 ? trimmed.substring(dot) : '';
  return base.replaceFirst(RegExp(r' \(\d+\)$'), '') + ext;
}

/// 解析本地备份记录 key：`${assetId}:${modifiedMillis}`
({String assetId, int modifiedMillis})? parseAssetKey(String key) {
  final idx = key.lastIndexOf(':');
  if (idx <= 0 || idx == key.length - 1) return null;
  final id = key.substring(0, idx);
  final ms = int.tryParse(key.substring(idx + 1));
  if (ms == null) return null;
  return (assetId: id, modifiedMillis: ms);
}

/// 本地可清理的已备份原片
class CleanupItem {
  CleanupItem({
    required this.asset,
    required this.key,
    required this.name,
    required this.size,
    required this.verified,
    this.remoteFiles = const [],
  });

  final AssetEntity asset;

  /// 本地备份记录 key：`${assetId}:${modifiedMillis}`
  final String key;
  final String name;
  final int size;

  /// 是否已在电脑端备份中找到对应文件
  final bool verified;

  /// 与本地原片匹配的电脑端备份文件（删除原片时一并删除）
  final List<BackedUpFile> remoteFiles;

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
        final matched = remote.matchFiles(name: name, size: stat.size, sha256: backedUpSha[k]);
        return CleanupItem(
          asset: a,
          key: k,
          name: name,
          size: stat.size,
          verified: matched.isNotEmpty,
          remoteFiles: matched,
        );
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

/// 根据本地备份记录为电脑端备份文件找到对应的手机原片（不访问相册，便于单测）
///
/// - 本地记录有 SHA-256 时，只按 SHA-256 精确匹配；哈希对不上不回退到文件名，避免误删；
/// - 本地旧记录没有 SHA-256 时，按「规范化文件名 + 大小」匹配（[localFiles] 提供旧记录的
///   当前文件名与大小，由调用方从相册读取）；
/// - 一条本地记录只匹配一个电脑端文件，同一个手机原片不会被重复选中。
List<LocalRecordMatch> matchLocalRecords({
  required List<BackedUpFile> remoteFiles,
  required Map<String, int> backedUp,
  required Map<String, String> backedUpSha,
  Map<String, ({String name, int size})> localFiles = const {},
}) {
  if (remoteFiles.isEmpty || backedUp.isEmpty) return const [];

  final keyInfo = <String, ({String assetId, String sha})>{};
  for (final key in backedUp.keys) {
    final parsed = parseAssetKey(key);
    if (parsed == null) continue;
    keyInfo[key] = (assetId: parsed.assetId, sha: (backedUpSha[key] ?? '').trim().toLowerCase());
  }

  final shaToKeys = <String, List<String>>{};
  keyInfo.forEach((key, info) {
    if (info.sha.isNotEmpty) shaToKeys.putIfAbsent(info.sha, () => []).add(key);
  });

  final nameSizeToKeys = <String, List<String>>{};
  localFiles.forEach((key, file) {
    final info = keyInfo[key];
    if (info == null || info.sha.isNotEmpty) return;
    if (file.name.trim().isEmpty || file.size <= 0) return;
    nameSizeToKeys
        .putIfAbsent('${normalizeBackupName(file.name)}|${file.size}', () => [])
        .add(key);
  });

  final usedKeys = <String>{};
  final usedAssetIds = <String>{};
  final out = <LocalRecordMatch>[];
  for (final f in remoteFiles) {
    final sha = f.sha256.trim().toLowerCase();
    var candidates = sha.isNotEmpty ? (shaToKeys[sha] ?? const <String>[]) : const <String>[];
    if (candidates.isEmpty && f.name.trim().isNotEmpty) {
      candidates = nameSizeToKeys['${normalizeBackupName(f.name)}|${f.size}'] ?? const <String>[];
    }
    for (final key in candidates) {
      if (usedKeys.contains(key)) continue;
      final info = keyInfo[key]!;
      if (usedAssetIds.contains(info.assetId)) continue;
      usedKeys.add(key);
      usedAssetIds.add(info.assetId);
      out.add(LocalRecordMatch(remote: f, key: key, assetId: info.assetId));
      break;
    }
  }
  return out;
}

/// 电脑端文件与本地备份记录的匹配结果（尚未读取相册）
class LocalRecordMatch {
  LocalRecordMatch({required this.remote, required this.key, required this.assetId});

  final BackedUpFile remote;
  final String key;
  final String assetId;
}

/// 电脑端备份在手机相册里对应的原片
class LocalBackupMatch {
  LocalBackupMatch({required this.remote, required this.asset, required this.key});

  final BackedUpFile remote;
  final AssetEntity asset;
  final String key;

  String get assetId => asset.id;
}

/// 在手机相册里找出与电脑端备份对应的原片（用于删除电脑端备份时一并删除手机原片）。
///
/// 只读取相册信息，不会修改或删除任何文件；相册原片已被修改（key 对不上）或已不存在时跳过。
Future<List<LocalBackupMatch>> matchLocalAssets({
  required List<BackedUpFile> remoteFiles,
  required Map<String, int> backedUp,
  required Map<String, String> backedUpSha,
  Future<AssetEntity?> Function(String assetId)? loadAsset,
  Future<String?> Function(AssetEntity asset)? loadName,
  Future<int?> Function(AssetEntity asset)? loadSize,
  bool Function()? isCancelled,
}) async {
  if (remoteFiles.isEmpty || backedUp.isEmpty) return const [];

  final getAsset = loadAsset ?? _loadAssetById;
  final getName = loadName ?? resolveAssetName;
  final getSize = loadSize ?? _loadAssetSize;

  final assetCache = <String, AssetEntity?>{};
  Future<AssetEntity?> cachedAsset(String id) async {
    if (assetCache.containsKey(id)) return assetCache[id];
    final asset = await getAsset(id);
    assetCache[id] = asset;
    return asset;
  }

  // 先看选中文件里是否有「本地没有 SHA 记录」的旧备份，只有这种情况才需要读取旧记录的文件名与大小
  final shaMatched = <String>{};
  for (final entry in backedUpSha.entries) {
    if (!backedUp.containsKey(entry.key)) continue;
    final sha = entry.value.trim().toLowerCase();
    if (sha.isNotEmpty) shaMatched.add(sha);
  }
  final hasOldRecords = backedUp.keys.any((k) => (backedUpSha[k] ?? '').trim().isEmpty);
  final needOldScan = hasOldRecords &&
      remoteFiles.any((f) {
        final sha = f.sha256.trim().toLowerCase();
        return sha.isEmpty || !shaMatched.contains(sha);
      });

  final localFiles = <String, ({String name, int size})>{};
  if (needOldScan) {
    for (final key in backedUp.keys) {
      if (isCancelled?.call() == true) return const [];
      if ((backedUpSha[key] ?? '').trim().isNotEmpty) continue;
      final parsed = parseAssetKey(key);
      if (parsed == null) continue;
      final asset = await cachedAsset(parsed.assetId);
      if (asset == null || assetKey(asset) != key) continue;
      try {
        final name = await getName(asset);
        final size = await getSize(asset);
        if (name == null || name.trim().isEmpty || size == null || size <= 0) continue;
        localFiles[key] = (name: name, size: size);
      } catch (_) {
        /* 读不到文件信息的旧记录不参与匹配 */
      }
    }
  }

  final records = matchLocalRecords(
    remoteFiles: remoteFiles,
    backedUp: backedUp,
    backedUpSha: backedUpSha,
    localFiles: localFiles,
  );
  final out = <LocalBackupMatch>[];
  for (final r in records) {
    if (isCancelled?.call() == true) return const [];
    final asset = await cachedAsset(r.assetId);
    // 相册里已不存在，或原片在备份后被修改过（key 不一致）：不删手机上的当前文件
    if (asset == null || assetKey(asset) != r.key) continue;
    out.add(LocalBackupMatch(remote: r.remote, asset: asset, key: r.key));
  }
  return out;
}

Future<AssetEntity?> _loadAssetById(String assetId) async {
  try {
    return await AssetEntity.fromId(assetId);
  } catch (_) {
    return null;
  }
}

Future<int?> _loadAssetSize(AssetEntity asset) async {
  try {
    final file = await asset.originFile ?? await asset.file;
    if (file == null) return null;
    final stat = await file.stat();
    return stat.size;
  } catch (_) {
    return null;
  }
}

/// 调用系统删除接口删除手机上的原片（Android 11+ 会弹出系统确认框）。
///
/// 返回实际被删除的 assetId 列表；用户在系统弹窗点取消时返回空列表。
Future<List<String>> deleteLocalAssets(List<CleanupItem> targets) =>
    deleteLocalAssetIds(targets.map((t) => t.assetId));

/// 按 assetId 调用系统删除接口删除手机原片（Android 11+ 会弹出系统确认框）。
Future<List<String>> deleteLocalAssetIds(Iterable<String> assetIds) async {
  final ids = assetIds.toList();
  if (ids.isEmpty) return const [];
  final deleted = await PhotoManager.editor.deleteWithIds(ids);
  return deleted.whereType<String>().toList();
}
