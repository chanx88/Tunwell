import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:material_ui/material_ui.dart';

import '../api/sync_api.dart';
import '../core/server_url.dart';
import '../models.dart';
import '../services/backup_repository.dart';
import '../services/device_identity.dart';
import '../services/settings_store.dart';
import 'cleanup_page.dart';
import 'home_page.dart';

/// 设置页：连接电脑（首次配对 / 同一台手机免配对重连）、检测连接、自动备份开关、立即备份
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.store, this.repo, this.firstRun = false});

  final SettingsStore store;

  /// 从首页进入时复用同一个画廊仓库，检测结果与首页状态保持一致
  final BackupRepository? repo;
  final bool firstRun;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _primary;
  late final TextEditingController _fallback;
  late final TextEditingController _name;
  final _code = TextEditingController();
  late final BackupRepository _repo;
  late final bool _ownsRepo;
  bool _busy = false;
  String? _error;
  String? _pairError;
  bool _ignoringBattery = true;
  bool _showRepair = false;
  bool _clearingCache = false;

  SettingsStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    _ownsRepo = widget.repo == null;
    _repo = widget.repo ?? BackupRepository(store);
    _repo.addListener(_onRepoChanged);
    final s = store.settings;
    _primary = TextEditingController(text: s.primaryUrl);
    _fallback = TextEditingController(text: s.fallbackUrl);
    _name = TextEditingController(text: s.deviceName);
    _code.addListener(_onCodeChanged);
    unawaited(ensureDeviceModel(store));
    unawaited(ensureDeviceUid(store));
    unawaited(_checkBattery());
    if (s.paired) unawaited(_repo.checkConnection());
  }

  void _onRepoChanged() {
    if (mounted) setState(() {});
  }

  void _onCodeChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _code.removeListener(_onCodeChanged);
    _repo.removeListener(_onRepoChanged);
    if (_ownsRepo) _repo.dispose();
    _primary.dispose();
    _fallback.dispose();
    _name.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _checkBattery() async {
    try {
      final ok = await FlutterForegroundTask.isIgnoringBatteryOptimizations;
      if (mounted) setState(() => _ignoringBattery = ok);
    } catch (_) {
      /* ignore */
    }
  }

  Future<void> _clearCache() async {
    if (_clearingCache) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清除缓存数据？'),
        content: const Text('将删除手机上缓存的缩略图和原图，之后会重新从电脑加载。电脑端备份和手机相册里的照片不受影响。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('清除')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _clearingCache = true);
    try {
      await _repo.clearCache();
      // 清掉 Flutter 内存里的图片缓存，确保返回首页后重新从电脑加载，而不是显示旧解码结果。
      PaintingBinding.instance.imageCache
        ..clear()
        ..clearLiveImages();
      if (!mounted) return;
      _snack('已清除缓存数据');
    } catch (e) {
      if (mounted) _snack('清除缓存失败：$e');
    } finally {
      if (mounted) setState(() => _clearingCache = false);
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _pasteInto(TextEditingController c, {bool quiet = false}) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.trim().isEmpty) {
      _snack('剪贴板是空的');
      return;
    }
    final extracted = extractServerUrlFromText(text);
    final normalized = extracted == null ? null : tryNormalizeServerUrl(extracted);
    if (normalized == null) {
      _snack('剪贴板里没有识别到有效的服务器地址');
      return;
    }
    setState(() {
      c.text = normalized;
      _error = null;
    });
    if (!quiet) _snack('已识别地址：$normalized');
  }

  String? _normalizeOrError(String raw, String label, {bool required = true}) {
    final text = raw.trim();
    if (text.isEmpty) {
      if (!required) return '';
      setState(() => _error = '$label不能为空');
      return null;
    }
    final normalized = tryNormalizeServerUrl(text);
    if (normalized == null) {
      setState(() => _error = '$label格式不正确，例如 https://xxx.trycloudflare.com 或 http://192.168.1.5:9527');
      return null;
    }
    return normalized;
  }

  /// 首次连接 / 同一台手机免配对重连
  Future<void> _connect() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _error = null;
      _pairError = null;
    });

    final primary = _normalizeOrError(_primary.text, '服务器地址');
    if (primary == null) return;
    final fallback = _normalizeOrError(_fallback.text, '备用地址', required: false);
    if (fallback == null) return;
    final code = _code.text.trim();
    if (code.isNotEmpty && !RegExp(r'^\d{6}$').hasMatch(code)) {
      setState(() => _error = '请输入电脑端显示的 6 位配对码（首次配对才需要）');
      return;
    }
    final deviceName = _name.text.trim().isEmpty ? '我的 Android 手机' : _name.text.trim();

    setState(() => _busy = true);
    final deviceModel = await ensureDeviceModel(store);
    final deviceUid = await ensureDeviceUid(store);
    final candidates = <String>[primary, if (fallback.isNotEmpty && fallback != primary) fallback];
    String? lastError;

    for (final base in candidates) {
      final api = SyncApi(base);
      try {
        PairResult pair;
        if (code.isEmpty) {
          // 没填配对码：用设备标识尝试免配对重连（同一台手机重装/换地址后无需再配对）
          if (deviceUid.isEmpty) {
            lastError = '请输入电脑端生成的 6 位配对码';
            break;
          }
          pair = await api.reauth(
            deviceUid: deviceUid,
            deviceName: deviceName,
            deviceModel: deviceModel,
          );
        } else {
          pair = await api.pair(
            code,
            deviceName,
            deviceModel: deviceModel,
            deviceUid: deviceUid,
          );
        }
        api.close();
        await store.savePairing(
          primaryUrl: primary,
          fallbackUrl: fallback,
          pair: pair,
          deviceName: deviceName,
          deviceModel: deviceModel,
          deviceUid: deviceUid,
        );
        if (!mounted) return;
        _snack('已连接：${pair.serverName}');
        if (widget.firstRun) {
          Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => HomePage(store: store)));
        } else {
          await _repo.refresh();
          if (mounted) Navigator.of(context).pop();
        }
        return;
      } on UnauthorizedException catch (e) {
        api.close();
        lastError = e.message;
        break; // 配对码错误 / 这台手机尚未配对，换地址也没用
      } on SyncException catch (e) {
        api.close();
        lastError = e.message;
      } catch (e) {
        api.close();
        lastError = '连接失败：$e';
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = lastError ?? '连接失败，请检查地址与配对码';
    });
  }

  Future<void> _saveAddresses() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() => _error = null);
    final primary = _normalizeOrError(_primary.text, '服务器地址');
    if (primary == null) return;
    final fallback = _normalizeOrError(_fallback.text, '备用地址', required: false);
    if (fallback == null) return;
    final name = _name.text.trim().isEmpty ? '我的 Android 手机' : _name.text.trim();
    await store.update(store.settings.copyWith(primaryUrl: primary, fallbackUrl: fallback, deviceName: name));
    _snack('已保存，无需重新配对');
    await _repo.checkConnection();
    if (mounted) Navigator.of(context).maybePop();
  }

  /// 已配对设备重新输入配对码（更换电脑 / 电脑端移除了本机时使用）
  Future<void> _repair() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() => _pairError = null);
    final primary = _normalizeOrError(_primary.text, '服务器地址');
    if (primary == null) return;
    final fallback = _normalizeOrError(_fallback.text, '备用地址', required: false);
    if (fallback == null) return;
    final code = _code.text.trim();
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      setState(() => _pairError = '请输入电脑端显示的 6 位配对码');
      return;
    }
    final deviceName = _name.text.trim().isEmpty ? '我的 Android 手机' : _name.text.trim();
    setState(() => _busy = true);
    final deviceModel = await ensureDeviceModel(store);
    final deviceUid = await ensureDeviceUid(store);
    final candidates = <String>[primary, if (fallback.isNotEmpty && fallback != primary) fallback];
    String? lastError;
    for (final base in candidates) {
      final api = SyncApi(base);
      try {
        final pair = await api.pair(code, deviceName, deviceModel: deviceModel, deviceUid: deviceUid);
        api.close();
        await store.savePairing(
          primaryUrl: primary,
          fallbackUrl: fallback,
          pair: pair,
          deviceName: deviceName,
          deviceModel: deviceModel,
          deviceUid: deviceUid,
        );
        if (!mounted) return;
        _code.clear();
        setState(() {
          _busy = false;
          _showRepair = false;
        });
        _snack('已重新配对：${pair.serverName}');
        await _repo.refresh();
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
        lastError = '配对失败：$e';
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _pairError = lastError ?? '配对失败，请检查地址与配对码';
    });
  }

  Future<void> _unpair() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('解除配对'),
        content: const Text('解除后需要重新输入配对码才能备份。手机上的本地备份记录会保留，重新配对后不会重复上传已备份的文件。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('解除配对')),
        ],
      ),
    );
    if (ok != true) return;
    await store.clearPairing();
    _repo.clearAll();
    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => SettingsPage(store: store, firstRun: true)),
      (_) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final paired = store.settings.paired;
    return Scaffold(
      appBar: AppBar(
        title: Text(paired ? '设置' : '连接电脑'),
        centerTitle: false,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
          children: [
            if (!paired) ...[
              _buildBrand(theme),
              const SizedBox(height: 16),
              _buildStepsCard(theme),
              const SizedBox(height: 16),
              _buildConnectForm(theme),
            ] else ...[
              _buildStatusCard(theme),
              const SizedBox(height: 14),
              _buildAddressCard(theme),
              const SizedBox(height: 14),
              _buildAutoBackupCard(theme),
              const SizedBox(height: 14),
              _buildBackupCard(theme),
              const SizedBox(height: 14),
              _buildDeviceCard(theme),
              const SizedBox(height: 14),
              _buildRepairCard(theme),
              const SizedBox(height: 8),
              Center(
                child: TextButton.icon(
                  onPressed: _busy ? null : _unpair,
                  icon: const Icon(Icons.link_off),
                  label: const Text('解除配对'),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Text(
              '安全说明：首次配对后手机会保存一个随机设备 Token（系统安全存储），电脑端只保存它的哈希值。'
              '之后同一台手机凭 Token 或设备标识自动重连，地址变化、重装 App 都不需要再输入配对码；'
              '除非你在电脑端移除了这台设备或解除了配对。',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }

  Widget _card({required Widget child, EdgeInsets padding = const EdgeInsets.all(16)}) {
    final theme = Theme.of(context);
    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: theme.colorScheme.outlineVariant.withValues(alpha: 0.55)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: theme.brightness == Brightness.light ? 0.035 : 0.18),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Padding(padding: padding, child: child),
    );
  }

  Widget _buildBrand(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 4),
      child: Row(
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: const LinearGradient(
                colors: [Color(0xFF5B7CFA), Color(0xFF3F5FE8)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              boxShadow: [
                BoxShadow(color: const Color(0xFF3F5FE8).withValues(alpha: 0.3), blurRadius: 16, offset: const Offset(0, 6)),
              ],
            ),
            child: const Icon(Icons.cloud_done_rounded, color: Colors.white, size: 28),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('相坞', style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800)),
                const SizedBox(height: 2),
                Text(
                  '把手机里的照片和视频备份到家里的旧电脑',
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStepsCard(ThemeData theme) {
    final steps = <(IconData, String, String)>[
      (Icons.computer_rounded, '打开电脑端相坞', '确认「手机备份」显示运行中，并启动隧道'),
      (Icons.chat_bubble_outline_rounded, '复制电脑地址', '粘贴飞书 / 微信推送里的公网地址，同一 Wi-Fi 也可填局域网地址'),
      (Icons.pin_outlined, '首次配对', '电脑端点「生成配对码」，输入 6 位数字完成首次配对'),
    ];
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('三步连接旧电脑', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 12),
          for (final (icon, title, desc) in steps)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primaryContainer.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(icon, size: 18, color: theme.colorScheme.primary),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                        Text(desc, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.35)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: theme.colorScheme.primaryContainer.withValues(alpha: 0.35),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              children: [
                Icon(Icons.info_outline_rounded, size: 16, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '配对码只在首次配对时使用；同一台手机以后打开 App 会自动连接，重装后填入地址直接点连接也能自动识别。',
                    style: theme.textTheme.bodySmall?.copyWith(height: 1.35),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildConnectForm(ThemeData theme) {
    final codeEmpty = _code.text.trim().isEmpty;
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('连接信息', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 12),
          TextField(
            controller: _primary,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: '电脑地址（公网或局域网）',
              hintText: 'https://xxx.trycloudflare.com 或 http://192.168.1.5:9527',
              prefixIcon: const Icon(Icons.link_rounded),
              suffixIcon: IconButton(
                tooltip: '从剪贴板粘贴并识别',
                icon: const Icon(Icons.content_paste_go_rounded),
                onPressed: () => _pasteInto(_primary),
              ),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _fallback,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: '备用地址（可选）',
              hintText: 'http://192.168.1.5:9527',
              prefixIcon: const Icon(Icons.wifi_rounded),
              suffixIcon: IconButton(
                tooltip: '从剪贴板粘贴并识别',
                icon: const Icon(Icons.content_paste_go_rounded),
                onPressed: () => _pasteInto(_fallback, quiet: true),
              ),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _name,
            maxLength: 30,
            decoration: const InputDecoration(
              labelText: '手机名称（显示在电脑端）',
              counterText: '',
              prefixIcon: Icon(Icons.smartphone_rounded),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _code,
            keyboardType: TextInputType.number,
            maxLength: 6,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            style: const TextStyle(fontSize: 22, letterSpacing: 8, fontWeight: FontWeight.w700),
            decoration: InputDecoration(
              labelText: codeEmpty ? '配对码（已配对过的手机可留空）' : '6 位配对码',
              hintText: '000000',
              counterText: '',
              prefixIcon: const Icon(Icons.pin_rounded),
              helperText: codeEmpty ? '首次连接需填电脑端生成的配对码；同一台手机重装后留空即可自动重连' : '配对码 5 分钟内有效，仅可使用一次',
              helperMaxLines: 2,
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: theme.colorScheme.errorContainer.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(_error!, style: TextStyle(color: theme.colorScheme.onErrorContainer)),
            ),
          ],
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            height: 50,
            child: FilledButton.icon(
              onPressed: _busy ? null : _connect,
              icon: _busy
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : Icon(codeEmpty ? Icons.wifi_tethering_rounded : Icons.link_rounded),
              label: Text(codeEmpty ? '连接电脑' : '配对并连接'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusCard(ThemeData theme) {
    final s = store.settings;
    final info = _repo.serverInfo;
    final checking = _repo.checking;
    final error = _repo.serverError;
    Color color;
    String label;
    if (checking) {
      color = theme.colorScheme.primary;
      label = '检测中…';
    } else if (error != null) {
      color = theme.colorScheme.error;
      label = '连接异常';
    } else if (_repo.online) {
      color = const Color(0xFF12A150);
      label = '在线';
    } else {
      color = theme.colorScheme.outline;
      label = '未检测';
    }
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  color: theme.colorScheme.primaryContainer.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(Icons.computer_rounded, color: theme.colorScheme.primary),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.serverName.isNotEmpty ? s.serverName : '已连接的电脑',
                      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      s.deviceName,
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(width: 7, height: 7, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
                    const SizedBox(width: 5),
                    Text(label, style: TextStyle(color: color, fontSize: 12, fontWeight: FontWeight.w700)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (info != null)
            Text(
              '电脑端已备份 ${info.fileCount} 个文件 · ${formatBytes(info.totalBytes)}'
              '${info.freeBytes != null ? ' · 磁盘剩余 ${formatBytes(info.freeBytes!)}' : ''}',
              style: theme.textTheme.bodyMedium,
            )
          else if (error == null)
            Text(
              '点击「检测连接」确认电脑端在线',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          if (error != null) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.colorScheme.errorContainer.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(error, style: TextStyle(color: theme.colorScheme.onErrorContainer, height: 1.4)),
                  const SizedBox(height: 4),
                  Text(
                    '请检查电脑端相坞是否在线、地址是否正确；临时域名变化时在下方更新地址即可，无需重新配对。',
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onErrorContainer.withValues(alpha: 0.85), height: 1.4),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: FilledButton.tonalIcon(
                  onPressed: checking ? null : () async {
                    await _repo.checkConnection();
                    if (!mounted) return;
                    _snack(_repo.online ? '连接正常' : (_repo.serverError ?? '连接失败'));
                  },
                  icon: checking
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.network_check_rounded, size: 18),
                  label: Text(checking ? '检测中…' : '检测连接'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: checking ? null : () => _repo.refresh(),
                  icon: const Icon(Icons.photo_library_outlined, size: 18),
                  label: const Text('刷新备份列表'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAddressCard(ThemeData theme) {
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('服务器地址', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text(
            '临时域名每次重启隧道都会变化：收到新的飞书 / 微信推送后把新地址粘贴到这里保存即可，Token 不变，无需重新配对。',
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant, height: 1.4),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _primary,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: '公网地址 / 局域网地址',
              prefixIcon: const Icon(Icons.link_rounded),
              suffixIcon: IconButton(
                tooltip: '从剪贴板粘贴并识别',
                icon: const Icon(Icons.content_paste_go_rounded),
                onPressed: () => _pasteInto(_primary, quiet: true),
              ),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _fallback,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: '备用地址（可选）',
              helperText: '外网地址连不上时自动改用，建议填家里 Wi-Fi 下的局域网地址',
              helperMaxLines: 2,
              prefixIcon: const Icon(Icons.wifi_rounded),
              suffixIcon: IconButton(
                tooltip: '从剪贴板粘贴并识别',
                icon: const Icon(Icons.content_paste_go_rounded),
                onPressed: () => _pasteInto(_fallback, quiet: true),
              ),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.tonalIcon(
              onPressed: _busy ? null : _saveAddresses,
              icon: const Icon(Icons.save_outlined, size: 18),
              label: const Text('保存地址（无需重新配对）'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAutoBackupCard(ThemeData theme) {
    final s = store.settings;
    Widget switchTile({required IconData icon, required String title, required String subtitle, required bool value, required ValueChanged<bool> onChanged}) {
      return SwitchListTile(
        contentPadding: EdgeInsets.zero,
        secondary: Icon(icon, color: theme.colorScheme.primary),
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Text(subtitle, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
        value: value,
        onChanged: onChanged,
      );
    }

    return _card(
      padding: const EdgeInsets.fromLTRB(16, 14, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4),
            child: Text('自动备份', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          ),
          const SizedBox(height: 4),
          switchTile(
            icon: Icons.autorenew_rounded,
            title: '自动备份',
            subtitle: '打开 App 或切回前台时，满足条件就自动开始备份',
            value: s.autoBackup,
            onChanged: (v) => store.update(store.settings.copyWith(autoBackup: v)),
          ),
          const Divider(height: 1),
          switchTile(
            icon: Icons.wifi_rounded,
            title: '仅 Wi-Fi',
            subtitle: '移动网络下不自动备份，避免消耗流量',
            value: s.wifiOnly,
            onChanged: (v) => store.update(store.settings.copyWith(wifiOnly: v)),
          ),
          const Divider(height: 1),
          switchTile(
            icon: Icons.battery_charging_full_rounded,
            title: '仅充电时',
            subtitle: '连接充电器后才自动开始备份',
            value: s.chargingOnly,
            onChanged: (v) => store.update(store.settings.copyWith(chargingOnly: v)),
          ),
          if (!_ignoringBattery) ...[
            const Divider(height: 1),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.battery_saver_rounded, color: theme.colorScheme.primary),
              title: const Text('允许后台稳定运行', style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: const Text('关闭对相坞的电池优化，避免切到后台后上传被暂停'),
              trailing: TextButton(
                onPressed: () async {
                  try {
                    await FlutterForegroundTask.requestIgnoreBatteryOptimization();
                  } catch (_) {
                    /* ignore */
                  }
                },
                child: const Text('去设置'),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildBackupCard(ThemeData theme) {
    return _card(
      padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
      child: Column(
        children: [
          ListTile(
            leading: Icon(Icons.cloud_upload_outlined, color: theme.colorScheme.primary),
            title: const Text('立即备份', style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: const Text('先选择要备份的照片和视频，再开始上传'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => Navigator.of(context).pop(true),
          ),
          const Divider(height: 1),
          ListTile(
            leading: Icon(Icons.delete_sweep_outlined, color: theme.colorScheme.primary),
            title: const Text('清理已备份原片', style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: const Text('删除手机上已备份到电脑的原片，释放手机空间'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => CleanupPage(store: store)),
            ),
          ),
          const Divider(height: 1),
          ListTile(
            leading: Icon(Icons.cleaning_services_outlined, color: theme.colorScheme.primary),
            title: const Text('清除缓存数据', style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: const Text('删除手机上缓存的缩略图和原图，不影响电脑端备份'),
            trailing: _clearingCache
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.chevron_right_rounded),
            onTap: _clearingCache ? null : _clearCache,
          ),
        ],
      ),
    );
  }

  Widget _buildDeviceCard(ThemeData theme) {
    final s = store.settings;
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('本机信息', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 12),
          Row(
            children: [
              Icon(Icons.smartphone_rounded, size: 18, color: theme.colorScheme.onSurfaceVariant),
              const SizedBox(width: 8),
              Text('手机型号', style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  s.deviceModel.isEmpty ? '连接时自动获取' : s.deviceModel,
                  style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  textAlign: TextAlign.right,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Icon(Icons.tag_rounded, size: 18, color: theme.colorScheme.onSurfaceVariant),
              const SizedBox(width: 8),
              Text('设备识别', style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  s.deviceUid.isEmpty ? '未获取' : '已绑定（免配对重连）',
                  style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  textAlign: TextAlign.right,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRepairCard(ThemeData theme) {
    return _card(
      padding: const EdgeInsets.fromLTRB(16, 4, 12, 8),
      child: Column(
        children: [
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.link_rounded, color: theme.colorScheme.primary),
            title: const Text('重新配对 / 更换电脑', style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: const Text('仅在更换电脑或电脑端移除了本机时需要'),
            trailing: Icon(_showRepair ? Icons.expand_less_rounded : Icons.expand_more_rounded),
            onTap: () => setState(() => _showRepair = !_showRepair),
          ),
          if (_showRepair) ...[
            const Divider(height: 1),
            const SizedBox(height: 12),
            TextField(
              controller: _code,
              keyboardType: TextInputType.number,
              maxLength: 6,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              style: const TextStyle(fontSize: 22, letterSpacing: 8, fontWeight: FontWeight.w700),
              decoration: const InputDecoration(
                labelText: '6 位配对码',
                hintText: '000000',
                counterText: '',
                prefixIcon: Icon(Icons.pin_rounded),
              ),
            ),
            if (_pairError != null) ...[
              const SizedBox(height: 8),
              Text(_pairError!, style: TextStyle(color: theme.colorScheme.error)),
            ],
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _busy ? null : _repair,
                icon: const Icon(Icons.link_rounded, size: 18),
                label: const Text('用配对码重新连接'),
              ),
            ),
            const SizedBox(height: 6),
          ],
        ],
      ),
    );
  }
}
