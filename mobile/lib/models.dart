/// 数据模型：与桌面端 sync-service 协议对应
library;

class PairResult {
  PairResult({
    required this.deviceId,
    required this.deviceToken,
    required this.serverName,
    required this.version,
    required this.chunkSize,
  });

  final String deviceId;
  final String deviceToken;
  final String serverName;
  final String version;
  final int chunkSize;

  factory PairResult.fromJson(Map<String, dynamic> json) => PairResult(
        deviceId: (json['deviceId'] ?? '').toString(),
        deviceToken: (json['deviceToken'] ?? '').toString(),
        serverName: (json['serverName'] ?? 'Tunwell 电脑').toString(),
        version: (json['version'] ?? '').toString(),
        chunkSize: (json['chunkSize'] as num?)?.toInt() ?? 8 * 1024 * 1024,
      );
}

class ServerInfo {
  ServerInfo({
    required this.serverName,
    required this.version,
    required this.chunkSize,
    required this.fileCount,
    required this.totalBytes,
    required this.freeBytes,
  });

  final String serverName;
  final String version;
  final int chunkSize;
  final int fileCount;
  final int totalBytes;
  final int? freeBytes;

  factory ServerInfo.fromJson(Map<String, dynamic> json) => ServerInfo(
        serverName: (json['serverName'] ?? '').toString(),
        version: (json['version'] ?? '').toString(),
        chunkSize: (json['chunkSize'] as num?)?.toInt() ?? 8 * 1024 * 1024,
        fileCount: (json['fileCount'] as num?)?.toInt() ?? 0,
        totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
        freeBytes: (json['freeBytes'] as num?)?.toInt(),
      );
}

class UploadInitResult {
  UploadInitResult({
    required this.existed,
    this.sessionId,
    this.offset = 0,
    this.chunkSize,
    this.fileId,
    this.relPath,
    this.name,
  });

  final bool existed;
  final String? sessionId;
  final int offset;
  final int? chunkSize;
  final String? fileId;
  final String? relPath;
  final String? name;

  factory UploadInitResult.fromJson(Map<String, dynamic> json) {
    final file = json['file'];
    return UploadInitResult(
      existed: json['existed'] == true,
      sessionId: json['sessionId']?.toString(),
      offset: (json['offset'] as num?)?.toInt() ?? 0,
      chunkSize: (json['chunkSize'] as num?)?.toInt(),
      fileId: file is Map ? file['fileId']?.toString() : json['fileId']?.toString(),
      relPath: file is Map ? file['relPath']?.toString() : json['relPath']?.toString(),
      name: file is Map ? file['name']?.toString() : json['name']?.toString(),
    );
  }
}

class CompleteResult {
  CompleteResult({
    required this.verified,
    required this.existed,
    this.fileId,
    this.relPath,
    this.size,
  });

  final bool verified;
  final bool existed;
  final String? fileId;
  final String? relPath;
  final int? size;

  factory CompleteResult.fromJson(Map<String, dynamic> json) => CompleteResult(
        verified: json['verified'] == true,
        existed: json['existed'] == true,
        fileId: json['fileId']?.toString(),
        relPath: json['relPath']?.toString(),
        size: (json['size'] as num?)?.toInt(),
      );
}

/// 电脑端已备份的文件条目（GET /api/files）
class BackedUpFile {
  BackedUpFile({
    required this.id,
    required this.name,
    required this.relPath,
    required this.size,
    required this.sha256,
    required this.mime,
    required this.mtime,
    required this.deviceId,
    required this.deviceName,
    required this.deviceModel,
    required this.backedUpAt,
    required this.hasThumb,
  });

  final String id;
  final String name;
  final String relPath;
  final int size;
  final String sha256;
  final String mime;
  final int mtime;
  final String deviceId;
  final String deviceName;
  final String deviceModel;
  final int backedUpAt;
  final bool hasThumb;

  bool get isVideo => mime.toLowerCase().startsWith('video/');

  String get modelLabel => deviceModel.trim().isEmpty ? '未知型号' : deviceModel.trim();

  factory BackedUpFile.fromJson(Map<String, dynamic> json) => BackedUpFile(
        id: (json['fileId'] ?? json['id'] ?? '').toString(),
        name: (json['name'] ?? '').toString(),
        relPath: (json['relPath'] ?? '').toString(),
        size: (json['size'] as num?)?.toInt() ?? 0,
        sha256: (json['sha256'] ?? '').toString(),
        mime: (json['mime'] ?? '').toString(),
        mtime: (json['mtime'] as num?)?.toInt() ?? 0,
        deviceId: (json['deviceId'] ?? '').toString(),
        deviceName: (json['deviceName'] ?? '').toString(),
        deviceModel: (json['deviceModel'] ?? '').toString(),
        backedUpAt: (json['backedUpAt'] as num?)?.toInt() ?? 0,
        hasThumb: json['hasThumb'] == true,
      );
}

/// 来源设备统计（GET /api/files 响应里的 sources）
class DeviceSource {
  DeviceSource({
    required this.deviceId,
    required this.deviceName,
    required this.deviceModel,
    required this.fileCount,
  });

  final String deviceId;
  final String deviceName;
  final String deviceModel;
  final int fileCount;

  factory DeviceSource.fromJson(Map<String, dynamic> json) => DeviceSource(
        deviceId: (json['deviceId'] ?? '').toString(),
        deviceName: (json['deviceName'] ?? '').toString(),
        deviceModel: (json['deviceModel'] ?? '').toString(),
        fileCount: (json['fileCount'] as num?)?.toInt() ?? 0,
      );
}

/// 已备份文件分页结果
class FilePage {
  FilePage({
    required this.items,
    required this.total,
    required this.offset,
    required this.limit,
    required this.sources,
  });

  final List<BackedUpFile> items;
  final int total;
  final int offset;
  final int limit;
  final List<DeviceSource> sources;

  factory FilePage.fromJson(Map<String, dynamic> json) {
    final rawFiles = json['files'];
    final rawSources = json['sources'];
    return FilePage(
      items: rawFiles is List
          ? rawFiles.whereType<Map>().map((e) => BackedUpFile.fromJson(Map<String, dynamic>.from(e))).toList()
          : <BackedUpFile>[],
      total: (json['total'] as num?)?.toInt() ?? 0,
      offset: (json['offset'] as num?)?.toInt() ?? 0,
      limit: (json['limit'] as num?)?.toInt() ?? 0,
      sources: rawSources is List
          ? rawSources.whereType<Map>().map((e) => DeviceSource.fromJson(Map<String, dynamic>.from(e))).toList()
          : <DeviceSource>[],
    );
  }
}

/// 按手机型号汇总的来源（首页筛选 chips 用）
class ModelGroup {
  ModelGroup({required this.model, required this.fileCount, required this.deviceNames});

  /// 手机型号；空串表示未上报型号
  final String model;
  int fileCount;
  final List<String> deviceNames;

  String get label => model.trim().isEmpty ? '未知型号' : model.trim();
}

/// 把来源设备按手机型号合并（多台同型号手机合并为一个筛选）
List<ModelGroup> groupSourcesByModel(List<DeviceSource> sources) {
  final map = <String, ModelGroup>{};
  for (final src in sources) {
    final key = src.deviceModel.trim();
    final cur = map[key];
    if (cur != null) {
      cur.fileCount += src.fileCount;
      if (src.deviceName.isNotEmpty && !cur.deviceNames.contains(src.deviceName)) {
        cur.deviceNames.add(src.deviceName);
      }
    } else {
      map[key] = ModelGroup(
        model: key,
        fileCount: src.fileCount,
        deviceNames: [if (src.deviceName.isNotEmpty) src.deviceName],
      );
    }
  }
  final list = map.values.toList()..sort((a, b) => b.fileCount.compareTo(a.fileCount));
  return list;
}

/// 本次手动备份的选择结果（不持久化）：all = 备份手机里全部照片和视频；selected = 只备份勾选的文件
class BackupPick {
  const BackupPick.all() : assetIds = null;
  const BackupPick.selected(Set<String> ids) : assetIds = ids;

  /// null 表示全部；非 null 为勾选的文件 assetId 集合
  final Set<String>? assetIds;

  bool get all => assetIds == null;
}

/// 应用设置（非密钥部分存 SharedPreferences，Token 存系统安全存储）
class AppSettings {
  AppSettings({
    this.primaryUrl = '',
    this.fallbackUrl = '',
    this.deviceToken = '',
    this.deviceId = '',
    this.deviceName = '我的 Android 手机',
    this.deviceModel = '',
    this.deviceUid = '',
    this.serverName = '',
    this.chunkSize = 8 * 1024 * 1024,
    this.autoBackup = false,
    this.wifiOnly = true,
    this.chargingOnly = false,
    this.lastBackupAt = 0,
    Map<String, int>? backedUp,
    Map<String, String>? backedUpSha,
  })  : backedUp = backedUp ?? <String, int>{},
        backedUpSha = backedUpSha ?? <String, String>{};

  final String primaryUrl;
  final String fallbackUrl;
  final String deviceToken;
  final String deviceId;
  final String deviceName;

  /// 手机型号（配对或连接时从原生侧获取），上报给电脑端用于区分多台手机
  final String deviceModel;

  /// 设备稳定标识（Android ID）：首次配对后，同一台手机重装/换地址可免配对码自动重连
  final String deviceUid;
  final String serverName;
  final int chunkSize;
  final bool autoBackup;
  final bool wifiOnly;
  final bool chargingOnly;
  final int lastBackupAt;

  /// 本地已备份记录：key = `${assetId}:${modifiedMillis}`，value = 备份完成时间
  final Map<String, int> backedUp;

  /// 本地已备份文件的 SHA-256（key 同上）：删除手机原片前用它与电脑端备份精确核对
  final Map<String, String> backedUpSha;

  bool get paired => deviceToken.isNotEmpty && primaryUrl.isNotEmpty;

  AppSettings copyWith({
    String? primaryUrl,
    String? fallbackUrl,
    String? deviceToken,
    String? deviceId,
    String? deviceName,
    String? deviceModel,
    String? deviceUid,
    String? serverName,
    int? chunkSize,
    bool? autoBackup,
    bool? wifiOnly,
    bool? chargingOnly,
    int? lastBackupAt,
    Map<String, int>? backedUp,
    Map<String, String>? backedUpSha,
  }) {
    return AppSettings(
      primaryUrl: primaryUrl ?? this.primaryUrl,
      fallbackUrl: fallbackUrl ?? this.fallbackUrl,
      deviceToken: deviceToken ?? this.deviceToken,
      deviceId: deviceId ?? this.deviceId,
      deviceName: deviceName ?? this.deviceName,
      deviceModel: deviceModel ?? this.deviceModel,
      deviceUid: deviceUid ?? this.deviceUid,
      serverName: serverName ?? this.serverName,
      chunkSize: chunkSize ?? this.chunkSize,
      autoBackup: autoBackup ?? this.autoBackup,
      wifiOnly: wifiOnly ?? this.wifiOnly,
      chargingOnly: chargingOnly ?? this.chargingOnly,
      lastBackupAt: lastBackupAt ?? this.lastBackupAt,
      backedUp: backedUp ?? this.backedUp,
      backedUpSha: backedUpSha ?? this.backedUpSha,
    );
  }
}

String formatBytes(num n) {
  if (n <= 0) return '0 B';
  if (n < 1024) return '${n.toStringAsFixed(0)} B';
  if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(1)} KB';
  if (n < 1024 * 1024 * 1024) return '${(n / 1024 / 1024).toStringAsFixed(1)} MB';
  return '${(n / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}

String formatTime(int ms) {
  if (ms <= 0) return '—';
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  String p(int v) => v.toString().padLeft(2, '0');
  return '${d.month}-${p(d.day)} ${p(d.hour)}:${p(d.minute)}';
}
