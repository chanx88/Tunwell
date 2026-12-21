import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:photo_manager/photo_manager.dart';

import '../models.dart';
import '../services/backup_engine.dart';
import '../services/settings_store.dart';

/// 备份范围页：选择「备份全部」或「只备份勾选的内容」（按文件 / 按相册）
class SelectPage extends StatefulWidget {
  const SelectPage({super.key, required this.store});

  final SettingsStore store;

  @override
  State<SelectPage> createState() => _SelectPageState();
}

class _AlbumItem {
  _AlbumItem(this.album, this.count);

  final AssetPathEntity album;
  final int count;
}

class _SelectPageState extends State<SelectPage> {
  static const _pageSize = 90;

  late bool _onlySelected;
  late final Set<String> _albumIds;
  late final Set<String> _assetIds;

  int _tab = 0; // 0 按文件，1 按相册
  bool _initDone = false;
  String? _error;

  final List<_AlbumItem> _albums = [];
  String _filterAlbumId = ''; // '' 表示全部相册
  AssetPathEntity? _filterAlbum;

  final List<AssetEntity> _assets = [];
  int _page = 0;
  bool _loadingMore = false;
  bool _hasMore = true;
  bool _busySelectAll = false;

  SettingsStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    final s = store.settings;
    _onlySelected = s.onlySelected;
    _albumIds = s.selectedAlbumIds.toSet();
    _assetIds = s.selectedAssetIds.toSet();
    unawaited(_init());
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _init() async {
    try {
      final permission = await PhotoManager.requestPermissionExtend();
      if (!isPermissionGranted(permission)) {
        if (mounted) {
          setState(() {
            _error = '未授权访问相册：请在系统设置中允许 Tunwell 读取照片和视频';
            _initDone = true;
          });
        }
        return;
      }
      final paths = await PhotoManager.getAssetPathList(hasAll: false, type: RequestType.common);
      final items = <_AlbumItem>[];
      // 分批查询相册数量，过滤空相册
      const chunk = 6;
      for (var i = 0; i < paths.length; i += chunk) {
        final part = paths.skip(i).take(chunk);
        final counts = await Future.wait(part.map((a) async {
          try {
            return await a.assetCountAsync;
          } catch (_) {
            return 0;
          }
        }));
        final list = part.toList();
        for (var j = 0; j < list.length; j++) {
          if (counts[j] > 0) items.add(_AlbumItem(list[j], counts[j]));
        }
      }
      items.sort((a, b) => b.count.compareTo(a.count));
      if (!mounted) return;
      setState(() {
        _albums
          ..clear()
          ..addAll(items);
        _initDone = true;
      });
      await _reloadAssets();
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '读取相册失败：$e';
          _initDone = true;
        });
      }
    }
  }

  Future<List<AssetEntity>> _fetchPage(int page) async {
    final list = _filterAlbum != null
        ? await _filterAlbum!.getAssetListPaged(page: page, size: _pageSize)
        : await PhotoManager.getAssetListPaged(page: page, pageCount: _pageSize);
    return list.where((a) => a.type == AssetType.image || a.type == AssetType.video).toList();
  }

  Future<void> _reloadAssets() async {
    setState(() {
      _assets.clear();
      _page = 0;
      _hasMore = true;
      _loadingMore = false;
    });
    await _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loadingMore || !_hasMore) return;
    _loadingMore = true;
    try {
      final batch = await _fetchPage(_page);
      if (!mounted) return;
      setState(() {
        _assets.addAll(batch);
        _page += 1;
        _hasMore = batch.isNotEmpty;
        _loadingMore = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loadingMore = false;
        _hasMore = false;
      });
    }
  }

  Future<void> _onFilterChanged(String albumId) async {
    setState(() {
      _filterAlbumId = albumId;
      _filterAlbum = null;
    });
    if (albumId.isNotEmpty) {
      try {
        final album = await AssetPathEntity.fromId(albumId);
        if (!mounted || _filterAlbumId != albumId) return;
        _filterAlbum = album;
      } catch (_) {
        if (mounted) setState(() => _filterAlbumId = '');
        return;
      }
    }
    await _reloadAssets();
  }

  bool _isAssetSelected(AssetEntity asset) {
    if (_assetIds.contains(asset.id)) return true;
    if (_filterAlbumId.isNotEmpty && _albumIds.contains(_filterAlbumId)) return true;
    return false;
  }

  void _toggleAsset(AssetEntity asset) {
    if (_filterAlbumId.isNotEmpty && _albumIds.contains(_filterAlbumId)) {
      _snack('该相册已整本勾选，如需逐个调整请先点「清空」或到「按相册勾选」取消');
      return;
    }
    setState(() {
      if (_assetIds.contains(asset.id)) {
        _assetIds.remove(asset.id);
      } else {
        _assetIds.add(asset.id);
      }
    });
  }

  Future<void> _selectAllCurrent() async {
    if (_busySelectAll) return;
    if (_filterAlbumId.isNotEmpty) {
      final name = _albums.where((e) => e.album.id == _filterAlbumId).map((e) => e.album.name).firstOrNull ?? '相册';
      setState(() => _albumIds.add(_filterAlbumId));
      _snack('已勾选相册「$name」，相册里现有和以后新增的文件都会备份');
      return;
    }
    setState(() => _busySelectAll = true);
    try {
      final ids = <String>{..._assetIds};
      var page = 0;
      while (true) {
        final batch = await PhotoManager.getAssetListPaged(page: page, pageCount: 200);
        if (batch.isEmpty) break;
        for (final a in batch) {
          if (a.type == AssetType.image || a.type == AssetType.video) ids.add(a.id);
        }
        page += 1;
        if (page > 500) break; // 防御：极端数量上限
      }
      if (!mounted) return;
      setState(() {
        _assetIds
          ..clear()
          ..addAll(ids);
        _busySelectAll = false;
      });
      _snack('已勾选全部 ${ids.length} 个文件');
    } catch (_) {
      if (mounted) setState(() => _busySelectAll = false);
    }
  }

  void _clearCurrent() {
    setState(() {
      if (_filterAlbumId.isNotEmpty) {
        _albumIds.remove(_filterAlbumId);
        for (final a in _assets) {
          _assetIds.remove(a.id);
        }
      } else {
        _assetIds.clear();
        _albumIds.clear();
      }
    });
  }

  Future<void> _save() async {
    if (_onlySelected && _albumIds.isEmpty && _assetIds.isEmpty) {
      _snack('请先勾选至少一个相册或文件，或关闭「只备份勾选的内容」');
      return;
    }
    await store.update(store.settings.copyWith(
      backupScope: _onlySelected ? BackupScope.selected : BackupScope.all,
      selectedAlbumIds: _albumIds.toList(),
      selectedAssetIds: _assetIds.toList(),
    ));
    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('备份范围'),
        actions: [
          if (_onlySelected && _initDone && _error == null && _tab == 0)
            TextButton(
              onPressed: _busySelectAll ? null : _selectAllCurrent,
              child: const Text('全选当前'),
            ),
        ],
      ),
      body: Column(
        children: [
          if (_busySelectAll) const LinearProgressIndicator(minHeight: 2),
          SwitchListTile(
            title: const Text('只备份勾选的内容'),
            subtitle: Text(
              _onlySelected
                  ? '只备份下方勾选的相册和文件；未勾选的照片和视频不会上传'
                  : '关闭时备份手机里全部照片和视频（已备份的会自动跳过）',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            value: _onlySelected,
            onChanged: (v) => setState(() => _onlySelected = v),
          ),
          if (_onlySelected) ...[
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Row(
                children: [
                  ChoiceChip(
                    label: const Text('按文件勾选'),
                    selected: _tab == 0,
                    onSelected: (_) => setState(() => _tab = 0),
                  ),
                  const SizedBox(width: 8),
                  ChoiceChip(
                    label: const Text('按相册勾选'),
                    selected: _tab == 1,
                    onSelected: (_) => setState(() => _tab = 1),
                  ),
                ],
              ),
            ),
            if (_error != null)
              Expanded(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(_error!, textAlign: TextAlign.center),
                  ),
                ),
              )
            else if (!_initDone)
              const Expanded(child: Center(child: CircularProgressIndicator()))
            else if (_tab == 0)
              Expanded(child: _buildAssetTab(theme))
            else
              Expanded(child: _buildAlbumTab(theme)),
          ] else
            Expanded(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    '当前会备份手机里全部照片和视频。\n如需只备份部分内容，请打开上方开关后勾选。',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ),
              ),
            ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _onlySelected
                          ? '已勾选 ${_albumIds.length} 个相册 · ${_assetIds.length} 个文件'
                          : '将备份全部照片和视频',
                      style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    if (_onlySelected)
                      Text(
                        '勾选的相册以后新增的文件也会自动备份',
                        style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              FilledButton(
                onPressed: _busySelectAll ? null : _save,
                child: const Text('保存'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAssetTab(ThemeData theme) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
          child: Row(
            children: [
              Expanded(
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: _filterAlbumId,
                    items: [
                      const DropdownMenuItem(value: '', child: Text('全部相册')),
                      for (final item in _albums)
                        DropdownMenuItem(
                          value: item.album.id,
                          child: Text('${item.album.name}（${item.count}）', overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null && v != _filterAlbumId) unawaited(_onFilterChanged(v));
                    },
                  ),
                ),
              ),
              TextButton(onPressed: _busySelectAll ? null : _selectAllCurrent, child: const Text('全选')),
              TextButton(onPressed: _clearCurrent, child: const Text('清空')),
            ],
          ),
        ),
        if (_filterAlbumId.isNotEmpty && _albumIds.contains(_filterAlbumId))
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Row(
              children: [
                Icon(Icons.check_circle, size: 16, color: theme.colorScheme.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '该相册已整本勾选，相册内全部文件都会备份',
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.primary),
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n.metrics.pixels > n.metrics.maxScrollExtent - 400) unawaited(_loadMore());
              return false;
            },
            child: _assets.isEmpty && _loadingMore
                ? const Center(child: CircularProgressIndicator())
                : _assets.isEmpty
                    ? Center(
                        child: Text(
                          '没有可选择的照片或视频',
                          style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                        ),
                      )
                    : GridView.builder(
                        padding: const EdgeInsets.all(2),
                        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 3,
                          crossAxisSpacing: 2,
                          mainAxisSpacing: 2,
                        ),
                        itemCount: _assets.length + (_hasMore ? 1 : 0),
                        itemBuilder: (context, index) {
                          if (index >= _assets.length) {
                            unawaited(_loadMore());
                            return const Center(child: Padding(padding: EdgeInsets.all(8), child: CircularProgressIndicator(strokeWidth: 2)));
                          }
                          final asset = _assets[index];
                          return _AssetTile(
                            key: ValueKey(asset.id),
                            asset: asset,
                            selected: _isAssetSelected(asset),
                            onTap: () => _toggleAsset(asset),
                          );
                        },
                      ),
          ),
        ),
      ],
    );
  }

  Widget _buildAlbumTab(ThemeData theme) {
    if (_albums.isEmpty) {
      return Center(
        child: Text(
          '没有可选择的相册',
          style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
      );
    }
    return ListView.builder(
      itemCount: _albums.length,
      itemBuilder: (context, index) {
        final item = _albums[index];
        final checked = _albumIds.contains(item.album.id);
        return CheckboxListTile(
          value: checked,
          onChanged: (v) => setState(() {
            if (v == true) {
              _albumIds.add(item.album.id);
            } else {
              _albumIds.remove(item.album.id);
            }
          }),
          secondary: CircleAvatar(
            backgroundColor: theme.colorScheme.primaryContainer,
            child: Icon(Icons.photo_album_outlined, color: theme.colorScheme.onPrimaryContainer),
          ),
          title: Text(item.album.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text('${item.count} 个文件'),
        );
      },
    );
  }
}

class _AssetTile extends StatefulWidget {
  const _AssetTile({super.key, required this.asset, required this.selected, required this.onTap});

  final AssetEntity asset;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_AssetTile> createState() => _AssetTileState();
}

class _AssetTileState extends State<_AssetTile> {
  late final Future<Uint8List?> _thumb =
      widget.asset.thumbnailDataWithSize(const ThumbnailSize(300, 300), quality: 75);

  String _durationText(int seconds) {
    final m = seconds ~/ 60;
    final s = seconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isVideo = widget.asset.type == AssetType.video;
    return GestureDetector(
      onTap: widget.onTap,
      child: Stack(
        fit: StackFit.expand,
        children: [
          FutureBuilder<Uint8List?>(
            future: _thumb,
            builder: (context, snap) {
              if (snap.data == null) {
                return Container(
                  color: theme.colorScheme.surfaceContainerHighest,
                  child: Icon(Icons.image_outlined, color: theme.colorScheme.outline),
                );
              }
              return Image.memory(snap.data!, fit: BoxFit.cover, gaplessPlayback: true);
            },
          ),
          if (widget.selected)
            Container(color: theme.colorScheme.primary.withValues(alpha: 0.28)),
          Positioned(
            top: 4,
            right: 4,
            child: Container(
              width: 24,
              height: 24,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: widget.selected ? theme.colorScheme.primary : Colors.black.withValues(alpha: 0.25),
                border: Border.all(color: Colors.white, width: 1.6),
              ),
              child: widget.selected
                  ? const Icon(Icons.check, size: 16, color: Colors.white)
                  : null,
            ),
          ),
          if (isVideo)
            Positioned(
              left: 4,
              bottom: 4,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.play_arrow, size: 12, color: Colors.white),
                    Text(
                      _durationText(widget.asset.duration),
                      style: const TextStyle(color: Colors.white, fontSize: 10),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
