import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:material_ui/material_ui.dart';
import 'package:photo_manager/photo_manager.dart';

import '../api/sync_api.dart';
import '../models.dart';
import '../services/backup_engine.dart';
import '../services/native_bridge.dart';
import '../services/settings_store.dart';
import 'connect_page.dart';
import 'select_page.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.store});

  final SettingsStore store;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  late final BackupEngine _engine;
  StreamSubscription<List<ConnectivityResult>>? _connSub;
  ServerInfo? _serverInfo;
  String? _serverError;
  bool _refreshing = false;
  bool _photoPermission = true;
  String? _autoHint;
  bool _autoChecking = false;
  bool _ignoringBattery = true;

  SettingsStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    _engine = BackupEngine(store)..addListener(_onChanged);
    store.addListener(_onChanged);
    WidgetsBinding.instance.addObserver(this);
    unawaited(_init());
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _init() async {
    await _refreshPermission();
    unawaited(_checkBattery());
    unawaited(_refreshDeviceModel());
    await _refreshServer();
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
    _engine.removeListener(_onChanged);
    _engine.dispose();
    store.removeListener(_onChanged);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshPermission());
      unawaited(_checkBattery());
      unawaited(_refreshServer());
      unawaited(_maybeAutoStart());
    }
  }

  bool _isWifi(List<ConnectivityResult> results) =>
      results.contains(ConnectivityResult.wifi) || results.contains(ConnectivityResult.ethernet);

  /// 是否已忽略电池优化（未忽略时系统可能在后台冻结上传）
  Future<void> _checkBattery() async {
    try {
      final ok = await FlutterForegroundTask.isIgnoringBatteryOptimizations;
      if (mounted) setState(() => _ignoringBattery = ok);
    } catch (_) {
      /* ignore */
    }
  }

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

  /// 获取手机型号并保存；连接电脑时随请求头一起上报（老设备无需重新配对即可补全型号）
  Future<void> _refreshDeviceModel() async {
    final model = await NativeBridge.deviceModel();
    if (!mounted || model.isEmpty || model == store.settings.deviceModel) return;
    await store.update(store.settings.copyWith(deviceModel: model));
  }

  Future<void> _refreshServer() async {
    final s = store.settings;
    if (!s.paired) return;
    if (mounted) {
      setState(() {
        _refreshing = true;
        _serverError = null;
      });
    }
    final endpoints = <String>[
      s.primaryUrl,
      if (s.fallbackUrl.isNotEmpty && s.fallbackUrl != s.primaryUrl) s.fallbackUrl,
    ];
    String? lastError;
    for (final base in endpoints) {
      final api = SyncApi(base, token: s.deviceToken, deviceModel: s.deviceModel);
      try {
        final info = await api.me();
        api.close();
        if (!mounted) return;
        setState(() {
          _serverInfo = info;
          _serverError = null;
          _refreshing = false;
        });
        return;
      } on UnauthorizedException catch (e) {
        api.close();
        lastError = e.message;
        break;
      } on SyncException catch (e) {
        api.close();
        lastError = e.message;
      } catch (e) {
        api.close();
        lastError = '连接电脑失败：$e';
      }
    }
    if (!mounted) return;
    setState(() {
      _refreshing = false;
      _serverInfo = null;
      _serverError = lastError ?? '连接电脑失败';
    });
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
      if (s.onlySelected && !s.hasSelection) {
        if (mounted) setState(() => _autoHint = '请先在「备份范围」里勾选要备份的文件');
        return;
      }
      if (mounted) setState(() => _autoHint = null);
      await _engine.start(manual: false);
    } finally {
      _autoChecking = false;
    }
  }

  Future<void> _startManual() async {
    if (!store.settings.paired) {
      await _openConnect();
      return;
    }
    if (!_photoPermission) {
      await _requestPermission();
      if (!_photoPermission) return;
    }
    final s = store.settings;
    if (s.onlySelected && !s.hasSelection) {
      _snack('请先勾选要备份的文件');
      await _openSelect();
      return;
    }
    setState(() => _autoHint = null);
    await _engine.start(manual: true);
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _openSelect() async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => SelectPage(store: store)));
    if (!mounted) return;
    setState(() => _autoHint = null);
    unawaited(_maybeAutoStart());
  }

  Future<void> _openConnect() async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ConnectPage(store: store)));
    if (!mounted) return;
    await _refreshPermission();
    await _refreshServer();
    unawaited(_maybeAutoStart());
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = store.settings;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Tunwell 备份'),
        actions: [
          IconButton(
            tooltip: '刷新电脑端状态',
            onPressed: _refreshing ? null : _refreshServer,
            icon: const Icon(Icons.refresh),
          ),
          IconButton(
            tooltip: '连接设置',
            onPressed: _openConnect,
            icon: const Icon(Icons.settings_outlined),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _refreshServer,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            _buildConnectionCard(theme, s),
            const SizedBox(height: 12),
            if (!_photoPermission) ...[
              _buildPermissionCard(theme),
              const SizedBox(height: 12),
            ],
            _buildStatsRow(theme, s),
            const SizedBox(height: 12),
            _buildBackupCard(theme, s),
            const SizedBox(height: 12),
            _buildAutoCard(theme, s),
            if (_engine.failures.isNotEmpty) ...[
              const SizedBox(height: 12),
              _buildFailuresCard(theme),
            ],
            const SizedBox(height: 16),
            Text(
              '首版仅备份：不会删除或修改手机里的照片和视频。备份期间通知栏会显示「Tunwell 正在备份」并保持运行，请不要从最近任务里划掉 App；如果中断，下次开始会自动从断点续传。',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildConnectionCard(ThemeData theme, AppSettings s) {
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final activeUrl = _engine.activeBaseUrl.isNotEmpty ? _engine.activeBaseUrl : s.primaryUrl;
    Widget chip;
    if (_serverError != null) {
      chip = _StatusChip(label: '连接异常', color: theme.colorScheme.error);
    } else if (_serverInfo != null) {
      chip = _StatusChip(label: '在线', color: Colors.green.shade600);
    } else {
      chip = _StatusChip(label: _refreshing ? '检测中…' : '未检测', color: theme.colorScheme.outline);
    }

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.computer, size: 22, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    s.serverName.isNotEmpty ? s.serverName : (s.paired ? '已连接电脑' : '尚未连接电脑'),
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                chip,
              ],
            ),
            const SizedBox(height: 8),
            if (s.paired) ...[
              Text('服务器地址：$activeUrl', style: muted),
              if (s.fallbackUrl.isNotEmpty) Text('备用地址：${s.fallbackUrl}', style: muted),
              const SizedBox(height: 4),
              if (_serverInfo != null)
                Text(
                  '电脑端已备份 ${_serverInfo!.fileCount} 个文件 · ${formatBytes(_serverInfo!.totalBytes)}'
                  '${_serverInfo!.freeBytes != null ? ' · 电脑磁盘剩余 ${formatBytes(_serverInfo!.freeBytes!)}' : ''}',
                  style: theme.textTheme.bodyMedium,
                ),
              if (_serverError != null) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.errorContainer.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_serverError!, style: TextStyle(color: theme.colorScheme.onErrorContainer)),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        children: [
                          FilledButton.tonalIcon(
                            onPressed: _openConnect,
                            icon: const Icon(Icons.edit_location_alt_outlined, size: 18),
                            label: const Text('更新服务器地址'),
                          ),
                          OutlinedButton.icon(
                            onPressed: _openConnect,
                            icon: const Icon(Icons.link, size: 18),
                            label: const Text('重新配对'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
              if (_refreshing) ...[
                const SizedBox(height: 8),
                const LinearProgressIndicator(minHeight: 2),
              ],
            ] else
              Text('请先连接电脑：点击右上角设置，填入电脑端地址并输入配对码。', style: muted),
          ],
        ),
      ),
    );
  }

  Widget _buildPermissionCard(ThemeData theme) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            Icon(Icons.photo_library_outlined, color: theme.colorScheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('需要相册访问权限', style: theme.textTheme.titleSmall),
                  const SizedBox(height: 2),
                  Text(
                    '用于读取照片和视频并备份到电脑，不会删除或修改原文件',
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(onPressed: _requestPermission, child: const Text('授权')),
          ],
        ),
      ),
    );
  }

  Widget _buildStatsRow(ThemeData theme, AppSettings s) {
    return Row(
      children: [
        Expanded(
          child: _StatCard(
            icon: Icons.cloud_done_outlined,
            value: '${s.backedUp.length}',
            label: '已备份文件',
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _StatCard(
            icon: Icons.schedule,
            value: formatTime(s.lastBackupAt),
            label: '上次备份',
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _StatCard(
            icon: Icons.error_outline,
            value: '${_engine.failedCount}',
            label: '本次失败',
            danger: _engine.failedCount > 0,
          ),
        ),
      ],
    );
  }

  Widget _buildBackupCard(ThemeData theme, AppSettings s) {
    final muted = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final busy = _engine.isBusy;
    final showProgress = busy || _engine.phase == BackupPhase.done || _engine.phase == BackupPhase.error;
    final remaining = (_engine.totalCount - _engine.doneCount).clamp(0, _engine.totalCount);

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.filter_list, size: 20, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('备份范围', style: theme.textTheme.titleSmall),
                      const SizedBox(height: 2),
                      Text(
                        s.onlySelected
                            ? (s.hasSelection
                                ? '仅勾选的内容：${s.selectedAlbumIds.length} 个相册 · ${s.selectedAssetIds.length} 个文件'
                                : '仅勾选的内容：尚未勾选')
                            : '全部照片和视频（已备份的自动跳过）',
                        style: muted,
                      ),
                    ],
                  ),
                ),
                TextButton(
                  onPressed: busy ? null : _openSelect,
                  child: Text(s.onlySelected ? '修改' : '选择'),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (!busy)
              SizedBox(
                height: 48,
                child: FilledButton.icon(
                  onPressed: s.paired ? _startManual : _openConnect,
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: Text(s.paired ? '开始备份' : '先连接电脑'),
                ),
              )
            else
              SizedBox(
                height: 48,
                child: OutlinedButton.icon(
                  onPressed: _engine.cancel,
                  icon: const Icon(Icons.stop_rounded),
                  label: Text(_engine.phase == BackupPhase.scanning ? '取消扫描' : '停止备份'),
                ),
              ),
            if (showProgress) ...[
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _engine.phase == BackupPhase.scanning
                          ? '正在扫描相册…'
                          : _engine.phase == BackupPhase.done
                              ? '本次备份已结束'
                              : _engine.phase == BackupPhase.error
                                  ? '备份中断'
                                  : _engine.stage.isEmpty
                                      ? '正在备份…'
                                      : '${_engine.stage} · ${_engine.doneCount}/${_engine.totalCount}',
                      style: theme.textTheme.titleSmall,
                    ),
                  ),
                  if (_engine.totalCount > 0)
                    Text('${(_engine.overallProgress * 100).toStringAsFixed(0)}%', style: theme.textTheme.labelLarge),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: LinearProgressIndicator(
                  value: _engine.totalCount == 0 ? null : _engine.overallProgress,
                  minHeight: 8,
                ),
              ),
              if (busy && _engine.currentName.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  '${_engine.currentName}  ${formatBytes(_engine.currentFileSize)}',
                  style: theme.textTheme.bodySmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 4),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: _engine.stage == '上传中' ? _engine.currentFileProgress : null,
                    minHeight: 4,
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                children: [
                  Text('新上传 ${_engine.uploadedCount}', style: muted),
                  Text('电脑端已存在 ${_engine.dedupedCount}', style: muted),
                  Text('本地已备份跳过 ${_engine.skippedLocalCount}', style: muted),
                  Text('失败 ${_engine.failedCount}', style: muted),
                  if (remaining > 0 && _engine.totalCount > 0) Text('剩余 $remaining', style: muted),
                ],
              ),
              if (_engine.uploadedBytes > 0) ...[
                const SizedBox(height: 6),
                Text(
                  '已上传 ${formatBytes(_engine.uploadedBytes)}'
                  '${_engine.speedBps > 0 ? ' · ${formatBytes(_engine.speedBps)}/s' : ''}',
                  style: muted,
                ),
              ],
              if (_engine.notice != null) ...[
                const SizedBox(height: 8),
                Text(_engine.notice!, style: theme.textTheme.bodyMedium),
              ],
              if (_engine.fatalError != null) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.errorContainer.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_engine.fatalError!, style: TextStyle(color: theme.colorScheme.onErrorContainer)),
                      const SizedBox(height: 6),
                      FilledButton.tonalIcon(
                        onPressed: _openConnect,
                        icon: const Icon(Icons.edit_location_alt_outlined, size: 18),
                        label: const Text('更新服务器地址 / 重新配对'),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildAutoCard(ThemeData theme, AppSettings s) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          SwitchListTile(
            secondary: const Icon(Icons.autorenew),
            title: const Text('自动备份'),
            subtitle: const Text('打开 App 或切回前台时，满足下方条件就自动开始'),
            value: s.autoBackup,
            onChanged: (v) {
              store.update(store.settings.copyWith(autoBackup: v));
              if (v) unawaited(_maybeAutoStart());
            },
          ),
          const Divider(height: 1),
          SwitchListTile(
            title: const Text('仅 Wi-Fi'),
            subtitle: const Text('移动网络下不自动备份，避免消耗流量'),
            value: s.wifiOnly,
            onChanged: (v) => store.update(store.settings.copyWith(wifiOnly: v)),
          ),
          const Divider(height: 1),
          SwitchListTile(
            title: const Text('仅充电时'),
            subtitle: const Text('连接充电器后才自动开始'),
            value: s.chargingOnly,
            onChanged: (v) => store.update(store.settings.copyWith(chargingOnly: v)),
          ),
          if (!_ignoringBattery) ...[
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.battery_alert_outlined),
              title: const Text('允许后台稳定运行'),
              subtitle: const Text('系统可能限制后台耗电，导致切到后台后上传被暂停；建议关闭对 Tunwell 的电池优化'),
              trailing: TextButton(
                onPressed: () async {
                  try {
                    await FlutterForegroundTask.requestIgnoreBatteryOptimization();
                  } catch (_) {
                    /* 部分系统不支持该弹窗，忽略 */
                  }
                },
                child: const Text('去设置'),
              ),
            ),
          ],
          if (_autoHint != null)
            Container(
              width: double.infinity,
              color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
              child: Row(
                children: [
                  Icon(Icons.hourglass_bottom, size: 16, color: theme.colorScheme.onSurfaceVariant),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _autoHint!,
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildFailuresCard(ThemeData theme) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('失败的文件（${_engine.failures.length}）', style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            Text(
              '再次点击「开始备份」会自动重试这些文件，已成功的不会重复上传。',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            for (final f in _engine.failures)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.error_outline, size: 18, color: theme.colorScheme.error),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.bodyMedium),
                          Text(
                            f.error,
                            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 7, height: 7, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
          const SizedBox(width: 5),
          Text(label, style: TextStyle(color: color, fontSize: 12, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  const _StatCard({required this.icon, required this.value, required this.label, this.danger = false});

  final IconData icon;
  final String value;
  final String label;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = danger ? theme.colorScheme.error : theme.colorScheme.primary;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 18, color: color),
            const SizedBox(height: 6),
            Text(value, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700), maxLines: 1, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 2),
            Text(label, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          ],
        ),
      ),
    );
  }
}
