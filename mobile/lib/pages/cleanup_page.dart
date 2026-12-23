import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:photo_manager/photo_manager.dart';

import '../api/sync_api.dart';
import '../models.dart';
import '../services/backup_engine.dart';
import '../services/backup_repository.dart';
import '../services/cleanup_service.dart';
import '../services/settings_store.dart';

/// 清理已备份照片：列出「已经备份到电脑」的手机照片/视频，勾选后同时删除手机上的原片和电脑上的备份。
///
/// 安全规则：
/// - 只列出本地备份记录里有的文件，并且删除前会与电脑端备份列表逐一核对，核对不上的不允许删除；
/// - 删除时先经系统弹窗确认删除手机原片，成功后再删除电脑上对应的备份文件；
/// - 删除前二次确认，实际删除手机原片由系统弹窗确认；手机取消确认时电脑端不做任何删除。
class CleanupPage extends StatefulWidget {
  const CleanupPage({super.key, required this.store});

  final SettingsStore store;

  @override
  State<CleanupPage> createState() => _CleanupPageState();
}

class _CleanupPageState extends State<CleanupPage> {
  late final BackupRepository _repo;
  bool _loading = true;
  bool _deleting = false;
  String? _error;
  String _progress = '';
  List<CleanupItem> _items = [];
  int _unverified = 0;
  final Set<String> _selected = {};

  SettingsStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    _repo = BackupRepository(store);
    unawaited(_load());
  }

  @override
  void dispose() {
    _repo.dispose();
    super.dispose();
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  String _describe(Object e) {
    if (e is SyncException) return e.message;
    if (e is StateError) return e.message;
    return e.toString();
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
      _progress = '正在读取电脑端备份列表…';
      _items = [];
      _unverified = 0;
      _selected.clear();
    });
    try {
      final permission = await PhotoManager.requestPermissionExtend();
      if (!isPermissionGranted(permission)) {
        throw StateError('未授权访问相册：请在系统设置中允许相坞读取照片和视频');
      }
      final files = await _repo.fetchAllFiles(onProgress: (loaded, total) {
        if (!mounted) return;
        setState(() => _progress = '正在读取电脑端备份列表… $loaded/${total > loaded ? total : loaded}');
      });
      final remote = RemoteBackupIndex.fromFiles(files, deviceId: store.settings.deviceId);
      final s = store.settings;
      final scan = await scanBackedUpAssets(
        backedUp: s.backedUp,
        backedUpSha: s.backedUpSha,
        remote: remote,
        onScanProgress: (scanned, total) {
          if (!mounted) return;
          setState(() => _progress = '正在扫描手机相册… $scanned/$total');
        },
        onVerifyProgress: (done, total) {
          if (!mounted) return;
          setState(() => _progress = '正在核对电脑端备份… $done/$total');
        },
        isCancelled: () => !mounted,
      );
      if (scan.staleKeys.isNotEmpty) {
        await store.removeBackedUpEntries(scan.staleKeys);
      }
      if (!mounted) return;
      setState(() {
        _items = scan.items;
        _unverified = scan.unverifiedCount;
        _loading = false;
        _progress = '';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _progress = '';
        _error = _describe(e);
      });
    }
  }

  void _toggle(CleanupItem item) {
    setState(() {
      if (_selected.contains(item.key)) {
        _selected.remove(item.key);
      } else {
        _selected.add(item.key);
      }
    });
  }

  void _toggleAll() {
    setState(() {
      if (_selected.length == _items.length && _items.isNotEmpty) {
        _selected.clear();
      } else {
        _selected
          ..clear()
          ..addAll(_items.map((e) => e.key));
      }
    });
  }

  Future<void> _deleteSelected() async {
    if (_deleting) return;
    final targets = _items.where((e) => _selected.contains(e.key)).toList();
    if (targets.isEmpty) return;
    final totalBytes = targets.fold<int>(0, (n, e) => n + e.size);
    final images = targets.where((e) => !e.isVideo).length;
    final videos = targets.length - images;
    final parts = [
      if (images > 0) '$images 张照片',
      if (videos > 0) '$videos 个视频',
    ].join('、');
    final remoteCount = targets.expand((e) => e.remoteFiles).map((f) => f.id).toSet().length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('同时删除手机和电脑上的文件？'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('将从手机上永久删除 $parts（共 ${formatBytes(totalBytes)}），并同时删除电脑上对应的 $remoteCount 个备份文件。'),
            const SizedBox(height: 10),
            Text(
              '删除手机原片时会弹出系统确认；此操作不可恢复，不会进入系统回收站。',
              style: TextStyle(fontSize: 13, color: Theme.of(ctx).colorScheme.onSurfaceVariant),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _deleting = true);
    try {
      // 先删除手机原片（系统弹窗确认）；用户取消时电脑端不做任何删除
      final deletedIds = await deleteLocalAssets(targets);
      final deletedSet = deletedIds.toSet();
      final deleted = targets.where((t) => deletedSet.contains(t.assetId)).toList();
      if (deleted.isEmpty) {
        if (!mounted) return;
        setState(() => _deleting = false);
        _snack('未删除任何文件（可能已取消系统确认）');
        return;
      }
      // 再删除电脑端对应的备份文件（与手机实际删除的原片一一对应）
      final remoteById = <String, BackedUpFile>{};
      for (final item in deleted) {
        for (final f in item.remoteFiles) {
          remoteById[f.id] = f;
        }
      }
      var outcome = DeleteOutcome(deleted: 0, failures: const []);
      if (remoteById.isNotEmpty) {
        try {
          outcome = await _repo.deleteFiles(remoteById.values.toList());
        } catch (e) {
          outcome = DeleteOutcome(deleted: 0, failures: ['电脑端删除失败：${_describe(e)}']);
        }
      }
      final deletedKeys = deleted.map((e) => e.key).toSet();
      await store.removeBackedUpEntries(deletedKeys);
      if (!mounted) return;
      setState(() {
        _deleting = false;
        _items.removeWhere((e) => deletedSet.contains(e.assetId));
        _selected.removeAll(deletedKeys);
      });
      final freed = deleted.fold<int>(0, (n, e) => n + e.size);
      final remoteDeleted = outcome.deleted;
      final remoteFailed = outcome.failures.length;
      if (remoteFailed > 0) {
        _snack(
          '已删除手机 ${deleted.length} 个原片（释放约 ${formatBytes(freed)}）；'
          '电脑端删除成功 $remoteDeleted 个、失败 $remoteFailed 个：${outcome.failures.first}（可在「我的备份」里重试）',
        );
      } else if (deleted.length < targets.length) {
        _snack(
          '已删除手机 ${deleted.length} 个原片、电脑端 $remoteDeleted 个备份，另有 ${targets.length - deleted.length} 个未删除',
        );
      } else {
        _snack('已删除手机 ${deleted.length} 个原片（释放约 ${formatBytes(freed)}）和电脑端 $remoteDeleted 个备份');
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _deleting = false);
      _snack('删除失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final totalBytes = _items.fold<int>(0, (n, e) => n + e.size);
    final selectedItems = _items.where((e) => _selected.contains(e.key)).toList();
    final selectedBytes = selectedItems.fold<int>(0, (n, e) => n + e.size);
    final allSelected = _items.isNotEmpty && _selected.length == _items.length;
    return Scaffold(
      appBar: AppBar(
        title: const Text('清理已备份原片'),
        actions: [
          if (!_loading && _error == null && _items.isNotEmpty)
            TextButton(
              onPressed: _deleting ? null : _toggleAll,
              child: Text(allSelected ? '取消全选' : '全选'),
            ),
        ],
      ),
      body: Column(
        children: [
          if (_loading)
            Expanded(child: _buildLoading(theme))
          else if (_error != null)
            Expanded(child: _buildError(theme))
          else ...[
            _buildInfoCard(theme, totalBytes),
            Expanded(child: _buildGrid(theme)),
          ],
        ],
      ),
      bottomNavigationBar: _loading || _error != null
          ? null
          : SafeArea(
              child: Container(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  border: Border(top: BorderSide(color: theme.colorScheme.outlineVariant.withValues(alpha: 0.6))),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _selected.isEmpty ? '未勾选原片' : '已选 ${_selected.length} 个 · ${formatBytes(selectedBytes)}',
                            style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          Text(
                            '同时删除手机原片和电脑备份',
                            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: _deleting || _selected.isEmpty ? null : _deleteSelected,
                      style: FilledButton.styleFrom(
                        backgroundColor: theme.colorScheme.error,
                        foregroundColor: theme.colorScheme.onError,
                      ),
                      icon: _deleting
                          ? SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2, color: theme.colorScheme.onError),
                            )
                          : const Icon(Icons.delete_outline_rounded, size: 18),
                      label: Text(_deleting ? '删除中…' : '删除'),
                    ),
                  ],
                ),
              ),
            ),
    );
  }

  Widget _buildLoading(ThemeData theme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text(
              _progress.isEmpty ? '正在准备…' : _progress,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 6),
            Text(
              '删除前会先和电脑端备份逐一核对',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildError(ThemeData theme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_rounded, size: 44, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text('无法核对电脑端备份', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Text(
              _error ?? '未知错误',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.45),
            ),
            const SizedBox(height: 8),
            Text(
              '为了安全，连不上电脑确认备份时不会删除手机上的任何文件。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: _load,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInfoCard(ThemeData theme, int totalBytes) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 6, 16, 10),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: theme.colorScheme.primaryContainer.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.verified_user_outlined, size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _items.isEmpty ? '没有可清理的已备份原片' : '已备份到电脑 ${_items.length} 个 · 共 ${formatBytes(totalBytes)}',
                  style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '这里只列出已备份到电脑、并已和电脑端核对过的手机原片。删除时会同时删除手机上的原片和电脑上的备份，释放手机空间；操作不可恢复。',
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.4),
          ),
          if (_unverified > 0) ...[
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline_rounded, size: 16, color: theme.colorScheme.error),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '另有 $_unverified 个本地记录未在电脑端找到对应备份（或文件无法读取），已跳过；请重新备份后再清理。',
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error, height: 1.4),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildGrid(ThemeData theme) {
    if (_items.isEmpty) {
      return Center(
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
                child: Icon(Icons.delete_sweep_outlined, size: 38, color: theme.colorScheme.primary),
              ),
              const SizedBox(height: 16),
              Text('手机里没有已备份的原片', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 6),
              Text(
                '先备份照片和视频到电脑，备份完成后这里会列出手机上的原片，可以勾选同时删除手机原片和电脑备份。',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.45),
              ),
            ],
          ),
        ),
      );
    }
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        mainAxisSpacing: 5,
        crossAxisSpacing: 5,
      ),
      itemCount: _items.length,
      itemBuilder: (context, i) {
        final item = _items[i];
        return _CleanupTile(
          key: ValueKey(item.key),
          item: item,
          selected: _selected.contains(item.key),
          onTap: _deleting ? null : () => _toggle(item),
        );
      },
    );
  }
}

class _CleanupTile extends StatefulWidget {
  const _CleanupTile({super.key, required this.item, required this.selected, required this.onTap});

  final CleanupItem item;
  final bool selected;
  final VoidCallback? onTap;

  @override
  State<_CleanupTile> createState() => _CleanupTileState();
}

class _CleanupTileState extends State<_CleanupTile> {
  late final Future<Uint8List?> _thumb =
      widget.item.asset.thumbnailDataWithSize(const ThumbnailSize(300, 300), quality: 75);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final item = widget.item;
    return GestureDetector(
      onTap: widget.onTap,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Stack(
          fit: StackFit.expand,
          children: [
            Container(color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.6)),
            FutureBuilder<Uint8List?>(
              future: _thumb,
              builder: (context, snap) {
                final data = snap.data;
                if (data != null) {
                  return Image.memory(
                    data,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                    filterQuality: FilterQuality.low,
                    errorBuilder: (_, _, _) => _placeholder(theme),
                  );
                }
                if (snap.connectionState == ConnectionState.done) return _placeholder(theme);
                return const Center(
                  child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 1.8)),
                );
              },
            ),
            if (item.isVideo)
              Positioned(
                left: 6,
                bottom: 6,
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.55), shape: BoxShape.circle),
                  child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 15),
                ),
              ),
            Positioned(
              right: 6,
              bottom: 6,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.55), borderRadius: BorderRadius.circular(4)),
                child: Text(formatBytes(item.size), style: const TextStyle(color: Colors.white, fontSize: 10)),
              ),
            ),
            if (widget.selected) Container(color: theme.colorScheme.error.withValues(alpha: 0.2)),
            Positioned(
              top: 6,
              right: 6,
              child: Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  color: widget.selected ? theme.colorScheme.error : Colors.black.withValues(alpha: 0.28),
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 1.6),
                ),
                child: widget.selected ? const Icon(Icons.check_rounded, color: Colors.white, size: 16) : null,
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
        widget.item.isVideo ? Icons.videocam_outlined : Icons.image_outlined,
        color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
        size: 28,
      ),
    );
  }
}
