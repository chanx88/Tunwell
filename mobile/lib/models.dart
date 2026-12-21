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

/// 备份范围：all = 全部照片和视频；selected = 仅勾选的相册/文件
enum BackupScope {
  all('all'),
  selected('selected');

  const BackupScope(this.wire);

  /// 持久化到 SharedPreferences 的字符串值
  final String wire;

  static BackupScope parse(String? raw) => raw == 'selected' ? BackupScope.selected : BackupScope.all;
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
    this.serverName = '',
    this.chunkSize = 8 * 1024 * 1024,
    this.autoBackup = false,
    this.wifiOnly = true,
    this.chargingOnly = false,
    this.lastBackupAt = 0,
    this.backupScope = BackupScope.all,
    List<String>? selectedAlbumIds,
    List<String>? selectedAssetIds,
    Map<String, int>? backedUp,
  })  : selectedAlbumIds = selectedAlbumIds ?? <String>[],
        selectedAssetIds = selectedAssetIds ?? <String>[],
        backedUp = backedUp ?? <String, int>{};

  final String primaryUrl;
  final String fallbackUrl;
  final String deviceToken;
  final String deviceId;
  final String deviceName;

  /// 手机型号（配对或连接时从原生侧获取），上报给电脑端用于区分多台手机
  final String deviceModel;
  final String serverName;
  final int chunkSize;
  final bool autoBackup;
  final bool wifiOnly;
  final bool chargingOnly;
  final int lastBackupAt;

  /// 备份范围：全部 / 仅勾选
  final BackupScope backupScope;

  /// 勾选的相册 ID（整本相册备份，之后新增的文件也会自动备份）
  final List<String> selectedAlbumIds;

  /// 勾选的单个文件（assetId）
  final List<String> selectedAssetIds;

  /// 本地已备份记录：key = `${assetId}:${modifiedMillis}`，value = 备份完成时间
  final Map<String, int> backedUp;

  bool get paired => deviceToken.isNotEmpty && primaryUrl.isNotEmpty;

  bool get onlySelected => backupScope == BackupScope.selected;

  bool get hasSelection => selectedAlbumIds.isNotEmpty || selectedAssetIds.isNotEmpty;

  AppSettings copyWith({
    String? primaryUrl,
    String? fallbackUrl,
    String? deviceToken,
    String? deviceId,
    String? deviceName,
    String? deviceModel,
    String? serverName,
    int? chunkSize,
    bool? autoBackup,
    bool? wifiOnly,
    bool? chargingOnly,
    int? lastBackupAt,
    BackupScope? backupScope,
    List<String>? selectedAlbumIds,
    List<String>? selectedAssetIds,
    Map<String, int>? backedUp,
  }) {
    return AppSettings(
      primaryUrl: primaryUrl ?? this.primaryUrl,
      fallbackUrl: fallbackUrl ?? this.fallbackUrl,
      deviceToken: deviceToken ?? this.deviceToken,
      deviceId: deviceId ?? this.deviceId,
      deviceName: deviceName ?? this.deviceName,
      deviceModel: deviceModel ?? this.deviceModel,
      serverName: serverName ?? this.serverName,
      chunkSize: chunkSize ?? this.chunkSize,
      autoBackup: autoBackup ?? this.autoBackup,
      wifiOnly: wifiOnly ?? this.wifiOnly,
      chargingOnly: chargingOnly ?? this.chargingOnly,
      lastBackupAt: lastBackupAt ?? this.lastBackupAt,
      backupScope: backupScope ?? this.backupScope,
      selectedAlbumIds: selectedAlbumIds ?? this.selectedAlbumIds,
      selectedAssetIds: selectedAssetIds ?? this.selectedAssetIds,
      backedUp: backedUp ?? this.backedUp,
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
