import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:photo_manager/photo_manager.dart';

import '../models.dart';
import '../services/backup_engine.dart';
import '../services/backup_repository.dart';
import '../services/cleanup_service.dart';
import '../services/device_identity.dart';
import '../services/native_bridge.dart';
import '../services/settings_store.dart';
import 'media_viewer_page.dart';
import 'select_page.dart';
import 'settings_page.dart';

/// 首页：已备份文件画廊（默认展示图片缩略图，按手机型号筛选，点击查看原图 / 恢复）
class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.store});

  final SettingsStore store;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  late final BackupEngine _engine;
  late final BackupRepository _repo;
  StreamSubscription<List<ConnectivityResult>>? _connSub;
  final ScrollController _scroll = ScrollController();
  bool _photoPermission = true;
  String? _autoHint;
  bool _autoChecking = false;
  bool _wasBusy = false;

  // 多选：恢复到手机 / 同时删除手机与电脑端文件
  bool _selecting = false;
  final Set<String> _selectedIds = {};
  bool _restoring = false;
  int _restoreDone = 0;
  int _restoreTotal = 0;
  bool _deleting = false;
  bool _matchingLocal = false;
  int _deleteDone = 0;
  int _deleteTotal = 0;

  SettingsStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    _engine = BackupEngine(store)..addListener(_onEngineChanged);
    _repo = BackupRepository(store)..addListener(_onRepoChanged);
    store.addListener(_onStoreChanged);
    WidgetsBinding.instance.addObserver(this);
    _scroll.addListener(_onScroll);
    unawaited(_init());
  }

  Future<void> _init() async {
    await _refreshPermission();
    unawaited(ensureDeviceModel(store));
    unawaited(ensureDeviceUid(store));
    if (store.settings.paired) await _repo.refresh();
    _connSub = Connectivity().onConnectivityChanged.listen((results) {
      if (!mounted) return;
      if (_isWifi(results)) unawaited(_maybeAutoStart());
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeAutoStart());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _connSub?.cancel();
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    _engine.removeListener(_onEngineChanged);
    _engine.dispose();
    _repo.removeListener(_onRepoChanged);
    _repo.dispose();
    store.removeListener(_onStoreChanged);
    super.dispose();
  }

  void _onEngineChanged() {
    if (!mounted) return;
    final busy = _engine.isBusy;
    // 备份结束（完成或中断）后刷新画廊
    if (_wasBusy && !busy) {
      unawaited(_repo.refresh());
    }
    _wasBusy = busy;
    setState(() {});
  }

  void _onRepoChanged() {
    if (mounted) setState(() {});
  }

  void _onStoreChanged() {
    if (!mounted) return;
    if (!store.settings.paired) {
      _repo.clearAll();
      _exitSelection();
    }
    setState(() {});
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    if (_scroll.position.pixels >= _scroll.position.maxScrollExtent - 600) {
      if (!_repo.loading && !_repo.loadingMore && _repo.hasMore) unawaited(_repo.loadMore());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshPermission());
        if (store.settings.paired) unawaited(_repo.refresh());
      unawaited(_maybeAutoStart());
    }
  }

  bool _isWifi(List<ConnectivityResult> results) =>
      results.contains(ConnectivityResult.wifi) || results.contains(ConnectivityResult.ethernet);

  Future<void> _refreshPermission() async {
    try {
      final state = await PhotoManager.getPermissionState(requestOption: const PermissionRequestOption());
      if (mounted) setState(() => _photoPermission = isPermissionGranted(state));
    } catch (_) {
      /* ignore */
    }
  }

  Future<void> _requestPermission() async {
    try {
      final state = await PhotoManager.requestPermissionExtend();
      if (!mounted) return;
      setState(() => _photoPermission = isPermissionGranted(state));
      if (_photoPermission) unawaited(_maybeAutoStart());
    } catch (_) {
      /* ignore */
    }
  }

  Future<void> _maybeAutoStart({bool force = false}) async {
    if (_autoChecking || _engine.isBusy) return;
    final s = store.settings;
    if (!s.paired) return;
    if (!force && !s.autoBackup) return;
    _autoChecking = true;
    try {
      if (s.wifiOnly) {
        final conn = await Connectivity().checkConnectivity();
        if (!_isWifi(conn)) {
          if (mounted) setState(() => _autoHint = '等待连接 Wi-Fi 后自动备份');
          return;
        }
      }
      if (s.chargingOnly) {
        final charging = await NativeBridge.isCharging();
        if (!charging) {
          if (mounted) setState(() => _autoHint = '等待连接充电器后自动备份');
          return;
        }
      }
      if (mounted) setState(() => _autoHint = null);
      await _engine.start(manual: false);
    } finally {
      _autoChecking = false;
    }
  }

  /// 手动备份：先让用户选择要备份的文件（或直接备份全部），再开始上传
  Future<void> _startManual() async {
    if (_engine.isBusy) return;
    if (!store.settings.paired) {
      await _openSettings();
      return;
    }
    if (!_photoPermission) {
      await _requestPermission();
      if (!mounted || !_photoPermission) return;
    }
    final pick = await Navigator.of(context).push<BackupPick>(
      MaterialPageRoute(builder: (_) => SelectPage(store: store)),
    );
    if (!mounted || pick == null) return;
    setState(() => _autoHint = null);
    await _engine.start(manual: true, pick: pick);
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _openSettings() async {
    final startBackup = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => SettingsPage(store: store, repo: _repo)),
    );
    if (!mounted) return;
    await _refreshPermission();
    if (store.settings.paired) await _repo.refresh();
    if (startBackup == true && mounted) {
      await _startManual();
      return;
    }
    unawaited(_maybeAutoStart());
  }

  /* ---------------- 选择与恢复 ---------------- */

  void _exitSelection() {
    _selecting = false;
    _selectedIds.clear();
  }

  void _toggleSelect(BackedUpFile f) {
    if (_restoring || _deleting || _matchingLocal) return;
    setState(() {
      if (_selectedIds.contains(f.id)) {
        _selectedIds.remove(f.id);
        if (_selectedIds.isEmpty) _selecting = false;
      } else {
        _selectedIds.add(f.id);
      }
    });
  }

  void _enterSelection(BackedUpFile f) {
    if (_restoring || _deleting || _matchingLocal) return;
    setState(() {
      _selecting = true;
      _selectedIds
        ..clear()
        ..add(f.id);
    });
  }

  void _selectAllLoaded() {
    setState(() {
      for (final f in _repo.files) {
        _selectedIds.add(f.id);
      }
    });
  }

  Future<void> _openViewer(int index) async {
    final list = List<BackedUpFile>.from(_repo.files);
    if (index < 0 || index >= list.length) return;
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => MediaViewerPage(repo: _repo, files: list, initialIndex: index)),
    );
  }

  Future<void> _restoreSelected() async {
    if (_restoring || _deleting || _matchingLocal) return;
    final targets = _repo.files.where((f) => _selectedIds.contains(f.id)).toList();
    if (targets.isEmpty) return;
    setState(() {
      _restoring = true;
      _restoreDone = 0;
      _restoreTotal = targets.length;
    });
    final outcome = await _repo.restore(
      targets,
      onProgress: (done, total, name) {
        if (mounted) setState(() => _restoreDone = done);
      },
    );
    if (!mounted) return;
    setState(() {
      _restoring = false;
      _selecting = false;
      _selectedIds.clear();
    });
    if (outcome.ok) {
      _snack('已恢复到手机相册：${outcome.saved} 个文件');
    } else if (outcome.saved > 0) {
      _snack('已恢复 ${outcome.saved} 个，失败 ${outcome.failures.length} 个：${outcome.failures.first}');
    } else {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('恢复失败'),
          content: Text(outcome.failures.join('\n')),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('知道了'))],
        ),
      );
    }
  }

  Future<void> _deleteSelected() async {
    if (_deleting || _restoring || _matchingLocal) return;
    final targets = _repo.files.where((f) => _selectedIds.contains(f.id)).toList();
    if (targets.isEmpty) return;
    // 未授权相册时先请求权限，授权后才能在删除电脑端备份的同时删除手机原片
    if (!_photoPermission) {
      await _requestPermission();
      if (!mounted) return;
    }
    setState(() {
      _matchingLocal = true;
      _deleteDone = 0;
      _deleteTotal = targets.length;
    });
    var localMatches = const <LocalBackupMatch>[];
    if (_photoPermission) {
      try {
        final s = store.settings;
        localMatches = await matchLocalAssets(
          remoteFiles: targets,
          backedUp: s.backedUp,
          backedUpSha: s.backedUpSha,
          isCancelled: () => !mounted,
        );
      } catch (_) {
        localMatches = const <LocalBackupMatch>[];
      }
    }
    if (!mounted) return;
    setState(() => _matchingLocal = false);
    final localCount = localMatches.length;
    final theme = Theme.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('同时删除手机和电脑上的文件？'),
        content: Text(
          localCount > 0
              ? '将从电脑端删除选中的 ${targets.length} 个备份文件，并同时删除手机上对应的 $localCount 个原片。\n\n'
                  '删除手机原片时会弹出系统确认；此操作不可恢复，不会进入系统回收站。'
              : '将从电脑端删除选中的 ${targets.length} 个备份文件，并清除手机上的缩略图和原图缓存。\n\n'
                  '${_photoPermission ? '手机上未找到对应的原片（可能已删除或不在本机）' : '未授权访问相册，无法同时删除手机原片'}，'
                  '本次只删除电脑端备份。此操作不可恢复。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(
              backgroundColor: theme.colorScheme.error,
              foregroundColor: theme.colorScheme.onError,
            ),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _deleting = true;
      _deleteDone = 0;
      _deleteTotal = targets.length;
    });
    // 先删除手机上的对应原片（系统弹窗确认）；用户在系统弹窗取消时整体中止，不删电脑端
    final localDeletedKeys = <String>{};
    if (localMatches.isNotEmpty) {
      try {
        final deletedIds = (await deleteLocalAssetIds(localMatches.map((m) => m.assetId))).toSet();
        if (deletedIds.isEmpty) {
          if (!mounted) return;
          setState(() => _deleting = false);
          _snack('未删除任何文件（可能已取消系统确认）');
          return;
        }
        for (final m in localMatches) {
          if (deletedIds.contains(m.assetId)) localDeletedKeys.add(m.key);
        }
      } catch (e) {
        if (!mounted) return;
        setState(() => _deleting = false);
        _snack('删除手机原片失败：$e');
        return;
      }
    }
    late final DeleteOutcome outcome;
    try {
      outcome = await _repo.deleteFiles(
        targets,
        onProgress: (done, total, name) {
          if (mounted) setState(() => _deleteDone = done);
        },
      );
    } catch (e) {
      if (mounted) {
        setState(() => _deleting = false);
        _snack('删除失败：$e');
      }
      return;
    }
    if (localDeletedKeys.isNotEmpty) {
      await store.removeBackedUpEntries(localDeletedKeys);
    }
    if (!mounted) return;
    setState(() {
      _deleting = false;
      _selecting = false;
      _selectedIds.clear();
    });
    final localDeleted = localDeletedKeys.length;
    final localPart = localDeleted > 0 ? '、手机 $localDeleted 个原片' : '';
    if (outcome.ok) {
      _snack('已删除电脑端 ${outcome.deleted} 个备份$localPart');
    } else if (outcome.deleted > 0) {
      _snack('已删除电脑端 ${outcome.deleted} 个$localPart，失败 ${outcome.failures.length} 个：${outcome.failures.first}');
    } else {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(localDeleted > 0 ? '电脑端删除失败' : '删除失败'),
          content: Text(
            localDeleted > 0
                ? '手机上的 $localDeleted 个原片已删除，但电脑端备份删除失败：\n${outcome.failures.join('\n')}'
                : outcome.failures.join('\n'),
          ),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('知道了'))],
        ),
      );
    }
  }

  Future<void> _switchType(String type) async {
    if (_restoring || _deleting || _matchingLocal) return;
    if (_repo.mediaType == type) return;
    _exitSelection();
    setState(() {});
    await _repo.setMediaType(type);
  }

  Future<void> _switchModel(String? model) async {
    if (_restoring || _deleting || _matchingLocal) return;
    if (_repo.modelFilter == model) return;
    _exitSelection();
    setState(() {});
    await _repo.setModelFilter(model);
  }

  /* ---------------- 界面 ---------------- */

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = store.settings;
    final banner = _buildBanner(theme);
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            _selecting ? _buildSelectionHeader(theme) : _buildHeader(theme),
            ?banner,
            Expanded(
              child: s.paired
                  ? Column(
                      children: [
                        _buildTypeTabs(theme),
                        _buildModelChips(theme),
                        Expanded(child: _buildGallery(theme)),
                      ],
                    )
                  : _buildNotConnected(theme),
            ),
            if (_selecting) _buildSelectionBar(theme),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(ThemeData theme) {
    final s = store.settings;
    final serverName = (s.serverName.isNotEmpty ? s.serverName : (_repo.serverInfo?.serverName ?? '未连接'));
    Color dot;
    String status;
    if (!s.paired) {
      dot = theme.colorScheme.outline;
      status = '未连接电脑';
    } else if (_repo.checking || (_repo.loading && _repo.files.isEmpty && _repo.serverInfo == null)) {
      dot = theme.colorScheme.primary;
      status = '检测中…';
    } else if (_repo.online) {
      dot = const Color(0xFF12A150);
      status = '在线';
    } else {
      dot = theme.colorScheme.error;
      status = _repo.serverError != null ? '连接异常' : '未连接';
    }
    final subtitle = s.paired
        ? '$serverName · $status${_repo.serverInfo != null ? ' · 已备份 ${_repo.serverInfo!.fileCount} 个文件' : ''}'
        : '把手机照片视频备份到家里电脑';
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 10, 8, 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('我的备份', style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -0.3)),
                const SizedBox(height: 3),
                Row(
                  children: [
                    Container(width: 7, height: 7, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        subtitle,
                        style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '刷新',
            onPressed: s.paired && !_repo.loading ? () => _repo.refresh() : null,
            icon: _repo.loading
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh_rounded),
          ),
          IconButton(
            tooltip: '开始备份',
            onPressed: _engine.isBusy ? null : _startManual,
            icon: _engine.isBusy
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.cloud_upload_outlined),
          ),
          IconButton(
            tooltip: '设置',
            onPressed: _openSettings,
            icon: const Icon(Icons.settings_outlined),
          ),
        ],
      ),
    );
  }

  Widget _buildSelectionHeader(ThemeData theme) {
    final allSelected = _repo.files.isNotEmpty && _repo.files.every((f) => _selectedIds.contains(f.id));
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 6, 12, 6),
      child: Row(
        children: [
          IconButton(
            tooltip: '取消选择',
            onPressed: _restoring || _deleting || _matchingLocal ? null : () => setState(_exitSelection),
            icon: const Icon(Icons.close_rounded),
          ),
          Expanded(
            child: Text(
              '已选 ${_selectedIds.length} 项',
              style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          TextButton(
            onPressed: _restoring || _deleting || _matchingLocal
                ? null
                : () => setState(() => allSelected ? _selectedIds.clear() : _selectAllLoaded()),
            child: Text(allSelected ? '取消全选' : '全选'),
          ),
        ],
      ),
    );
  }

  Widget? _buildBanner(ThemeData theme) {
    if (_engine.isBusy) {
      final scanning = _engine.phase == BackupPhase.scanning;
      final progress = _engine.totalCount > 0 ? _engine.overallProgress : null;
      return Container(
        margin: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
        decoration: BoxDecoration(
          color: theme.colorScheme.primaryContainer.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(value: progress, strokeWidth: 2.2),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    scanning
                        ? '正在扫描相册…'
                        : '${_engine.stage.isEmpty ? '正在备份' : _engine.stage} · ${_engine.doneCount}/${_engine.totalCount}',
                    style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  if (!scanning && _engine.currentName.isNotEmpty)
                    Text(
                      '${_engine.currentName}  ${formatBytes(_engine.currentFileSize)}',
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
            IconButton(
              tooltip: '停止备份',
              onPressed: _engine.cancel,
              icon: const Icon(Icons.stop_circle_outlined),
            ),
          ],
        ),
      );
    }
    if (_engine.fatalError != null) {
      return _BannerBox(
        icon: Icons.error_outline_rounded,
        color: theme.colorScheme.error,
        text: _engine.fatalError!,
        actionLabel: '去设置',
        onAction: _openSettings,
      );
    }
    if (_engine.notice != null) {
      return _BannerBox(
        icon: Icons.check_circle_outline_rounded,
        color: theme.colorScheme.primary,
        text: _engine.notice!,
        actionLabel: '知道了',
        onAction: _engine.resetNotice,
      );
    }
    if (_autoHint != null) {
      return _BannerBox(
        icon: Icons.hourglass_bottom_rounded,
        color: theme.colorScheme.onSurfaceVariant,
        text: _autoHint!,
      );
    }
    return null;
  }

  Widget _buildTypeTabs(ThemeData theme) {
    final isImage = _repo.mediaType == 'image';
    Widget tab(String label, IconData icon, bool active, VoidCallback onTap) {
      return Expanded(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            height: 38,
            decoration: BoxDecoration(
              color: active ? theme.colorScheme.surface : Colors.transparent,
              borderRadius: BorderRadius.circular(11),
              boxShadow: active
                  ? [BoxShadow(color: Colors.black.withValues(alpha: 0.06), blurRadius: 8, offset: const Offset(0, 2))]
                  : null,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 17, color: active ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                    color: active ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          tab('图片', Icons.photo_outlined, isImage, () => _switchType('image')),
          tab('视频', Icons.videocam_outlined, !isImage, () => _switchType('video')),
        ],
      ),
    );
  }

  Widget _buildModelChips(ThemeData theme) {
    final models = _repo.models;
    if (models.isEmpty) return const SizedBox.shrink();
    final totalCount = models.fold<int>(0, (n, m) => n + m.fileCount);
    final current = _repo.modelFilter;
    Widget chip(String label, bool selected, VoidCallback onTap) {
      return Padding(
        padding: const EdgeInsets.only(right: 8),
        child: GestureDetector(
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
            decoration: BoxDecoration(
              color: selected ? theme.colorScheme.primary : theme.colorScheme.surface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: selected ? theme.colorScheme.primary : theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.phone_android_rounded,
                  size: 14,
                  color: selected ? theme.colorScheme.onPrimary : theme.colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 5),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: selected ? theme.colorScheme.onPrimary : theme.colorScheme.onSurface,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return SizedBox(
      height: 42,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          chip('全部型号 $totalCount', current == null, () => _switchModel(null)),
          for (final m in models) chip('${m.label} ${m.fileCount}', current == m.model, () => _switchModel(m.model)),
        ],
      ),
    );
  }

  Widget _buildGallery(ThemeData theme) {
    if (_repo.loading && _repo.files.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_repo.files.isEmpty) {
      final hasError = _repo.error != null;
      final isImage = _repo.mediaType == 'image';
      final title = hasError
          ? '加载失败'
          : _repo.modelFilter != null
              ? '这个型号下还没有${isImage ? '图片' : '视频'}'
              : isImage
                  ? '电脑上还没有备份的照片'
                  : '电脑上还没有备份的视频';
      final desc = hasError
          ? _repo.error!
          : _repo.modelFilter != null
              ? '换一个型号看看，或在设置里开始一次备份'
              : '连接电脑后，点右上角云朵按钮开始备份，照片和视频会显示在这里';
      return RefreshIndicator(
        onRefresh: _repo.refresh,
        child: _FillScroll(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 84,
                  height: 84,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primaryContainer.withValues(alpha: 0.5),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    hasError ? Icons.cloud_off_rounded : (isImage ? Icons.photo_library_outlined : Icons.video_library_outlined),
                    size: 38,
                    color: theme.colorScheme.primary,
                  ),
                ),
                const SizedBox(height: 16),
                Text(title, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                const SizedBox(height: 6),
                Text(
                  desc,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.45),
                ),
                const SizedBox(height: 18),
                FilledButton.icon(
                  onPressed: hasError ? () => _repo.refresh() : _startManual,
                  icon: Icon(hasError ? Icons.refresh_rounded : Icons.cloud_upload_outlined, size: 18),
                  label: Text(hasError ? '重试' : '立即备份'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _repo.refresh,
      child: CustomScrollView(
        controller: _scroll,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
            sliver: SliverGrid(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                mainAxisSpacing: 5,
                crossAxisSpacing: 5,
              ),
              delegate: SliverChildBuilderDelegate(
                (context, i) {
                  final f = _repo.files[i];
                  return _GalleryTile(
                    repo: _repo,
                    file: f,
                    selecting: _selecting,
                    selected: _selectedIds.contains(f.id),
                    onTap: () {
                      if (_selecting) {
                        _toggleSelect(f);
                      } else {
                        unawaited(_openViewer(i));
                      }
                    },
                    onLongPress: () {
                      if (_selecting) {
                        _toggleSelect(f);
                      } else {
                        _enterSelection(f);
                      }
                    },
                  );
                },
                childCount: _repo.files.length,
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 20),
              child: Column(
                children: [
                  if (_repo.loadingMore)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 8),
                      child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
                    )
                  else if (_repo.hasMore)
                    TextButton(
                      onPressed: () => _repo.loadMore(),
                      child: Text('加载更多（还有 ${_repo.total - _repo.files.length} 个）'),
                    )
                  else
                    Text(
                      '已显示全部 ${_repo.total} 个文件',
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                  if (_repo.error != null && _repo.files.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(_repo.error!, style: TextStyle(color: theme.colorScheme.error, fontSize: 12)),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSelectionBar(ThemeData theme) {
    final busy = _restoring || _deleting || _matchingLocal;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        border: Border(top: BorderSide(color: theme.colorScheme.outlineVariant.withValues(alpha: 0.6))),
      ),
      child: busy
          ? Row(
              children: [
                Expanded(
                  child: Text(
                    _restoring
                        ? '正在恢复到手机 $_restoreDone/$_restoreTotal…'
                        : _matchingLocal
                            ? '正在核对手机原片…'
                            : '正在删除 $_deleteDone/$_deleteTotal…',
                    style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            )
          : Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _selectedIds.isEmpty ? null : _deleteSelected,
                    icon: const Icon(Icons.delete_outline_rounded, size: 18),
                    label: const Text('删除'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: theme.colorScheme.error,
                      side: BorderSide(color: theme.colorScheme.error.withValues(alpha: 0.5)),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _selectedIds.isEmpty ? null : _restoreSelected,
                    icon: const Icon(Icons.download_done_rounded, size: 18),
                    label: const Text('恢复到手机'),
                    style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8)),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _buildNotConnected(ThemeData theme) {
    return RefreshIndicator(
      onRefresh: _openSettings,
      child: _FillScroll(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 92,
                height: 92,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    colors: [Color(0xFF5B7CFA), Color(0xFF3F5FE8)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(28),
                  boxShadow: [
                    BoxShadow(color: const Color(0xFF3F5FE8).withValues(alpha: 0.28), blurRadius: 22, offset: const Offset(0, 10)),
                  ],
                ),
                child: const Icon(Icons.cloud_done_rounded, color: Colors.white, size: 46),
              ),
              const SizedBox(height: 20),
              Text('还没有连接电脑', style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800)),
              const SizedBox(height: 8),
              Text(
                '在设置里填入电脑端相坞的地址，首次输入一次配对码，之后打开 App 自动连接。备份好的照片和视频会按手机型号显示在这里。',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.5),
              ),
              const SizedBox(height: 22),
              FilledButton.icon(
                onPressed: _openSettings,
                icon: const Icon(Icons.link_rounded),
                label: const Text('去设置连接电脑'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 可下拉刷新的居中占位（内容不足一屏时也能滚动）
class _FillScroll extends StatelessWidget {
  const _FillScroll({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: Center(child: child),
        ),
      ),
    );
  }
}

class _BannerBox extends StatelessWidget {
  const _BannerBox({
    required this.icon,
    required this.color,
    required this.text,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final Color color;
  final String text;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(color: color, fontWeight: FontWeight.w500, height: 1.35),
            ),
          ),
          if (actionLabel != null)
            TextButton(
              onPressed: onAction,
              style: TextButton.styleFrom(foregroundColor: color, padding: const EdgeInsets.symmetric(horizontal: 10)),
              child: Text(actionLabel!),
            ),
        ],
      ),
    );
  }
}

/// 缩略图方格：先显示缩略图（电脑端保存的缩略图 / 图片原图缓存），视频显示占位图标
class _GalleryTile extends StatelessWidget {
  const _GalleryTile({
    required this.repo,
    required this.file,
    required this.selecting,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
  });

  final BackupRepository repo;
  final BackedUpFile file;
  final bool selecting;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Stack(
          fit: StackFit.expand,
          children: [
            Container(color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.6)),
            FutureBuilder<File?>(
              future: repo.loadThumb(file),
              builder: (context, snap) {
                final f = snap.data;
                if (f != null) {
                  return Image.file(
                    f,
                    fit: BoxFit.cover,
                    cacheWidth: 480,
                    gaplessPlayback: true,
                    filterQuality: FilterQuality.low,
                    errorBuilder: (_, _, _) => _placeholder(theme),
                  );
                }
                if (snap.connectionState == ConnectionState.done) return _placeholder(theme);
                return Center(
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.45),
                    ),
                  ),
                );
              },
            ),
            if (file.isVideo)
              Positioned(
                left: 6,
                bottom: 6,
                child: Container(
                  padding: const EdgeInsets.all(5),
                  decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.55), shape: BoxShape.circle),
                  child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 16),
                ),
              ),
            if (file.isVideo && !file.hasThumb)
              Positioned(
                right: 6,
                bottom: 6,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.55), borderRadius: BorderRadius.circular(6)),
                  child: const Text('视频', style: TextStyle(color: Colors.white, fontSize: 10)),
                ),
              ),
            if (selected)
              Container(color: theme.colorScheme.primary.withValues(alpha: 0.22)),
            if (selecting)
              Positioned(
                top: 6,
                right: 6,
                child: Container(
                  width: 24,
                  height: 24,
                  decoration: BoxDecoration(
                    color: selected ? theme.colorScheme.primary : Colors.black.withValues(alpha: 0.28),
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 1.6),
                  ),
                  child: selected ? const Icon(Icons.check_rounded, color: Colors.white, size: 16) : null,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _placeholder(ThemeData theme) {
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.85),
            theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Icon(
        file.isVideo ? Icons.videocam_outlined : Icons.image_outlined,
        color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
        size: 28,
      ),
    );
  }
}
