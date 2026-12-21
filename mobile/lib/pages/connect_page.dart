import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../api/sync_api.dart';
import '../core/server_url.dart';
import '../services/native_bridge.dart';
import '../services/settings_store.dart';
import 'home_page.dart';

/// 连接设置页：粘贴服务器地址 + 输入电脑端配对码完成配对；已配对后可只更新地址
class ConnectPage extends StatefulWidget {
  const ConnectPage({super.key, required this.store, this.firstRun = false});

  final SettingsStore store;
  final bool firstRun;

  @override
  State<ConnectPage> createState() => _ConnectPageState();
}

class _ConnectPageState extends State<ConnectPage> {
  late final TextEditingController _primary;
  late final TextEditingController _fallback;
  final _code = TextEditingController();
  late final TextEditingController _name;
  bool _busy = false;
  String? _error;

  SettingsStore get store => widget.store;

  @override
  void initState() {
    super.initState();
    final s = store.settings;
    _primary = TextEditingController(text: s.primaryUrl);
    _fallback = TextEditingController(text: s.fallbackUrl);
    _name = TextEditingController(text: s.deviceName);
  }

  @override
  void dispose() {
    _primary.dispose();
    _fallback.dispose();
    _code.dispose();
    _name.dispose();
    super.dispose();
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _pastePrimary() async {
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
      _primary.text = normalized;
      _error = null;
    });
    _snack('已识别地址：$normalized');
  }

  Future<void> _pasteFallback() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    final extracted = extractServerUrlFromText(text);
    final normalized = extracted == null ? null : tryNormalizeServerUrl(extracted);
    if (normalized == null) {
      _snack('剪贴板里没有识别到有效的服务器地址');
      return;
    }
    setState(() {
      _fallback.text = normalized;
      _error = null;
    });
  }

  /// 归一化地址；失败返回 null 并设置错误提示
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

  Future<void> _pair() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    setState(() => _error = null);

    final primary = _normalizeOrError(_primary.text, '服务器地址');
    if (primary == null) return;
    final fallback = _normalizeOrError(_fallback.text, '备用地址', required: false);
    if (fallback == null) return;
    final code = _code.text.trim();
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      setState(() => _error = '请输入电脑端显示的 6 位配对码');
      return;
    }
    final deviceName = _name.text.trim().isEmpty ? '我的 Android 手机' : _name.text.trim();

    setState(() => _busy = true);
    final deviceModel = await NativeBridge.deviceModel();
    final candidates = <String>[primary, if (fallback.isNotEmpty && fallback != primary) fallback];
    String? lastError;
    for (final base in candidates) {
      final api = SyncApi(base);
      try {
        final pair = await api.pair(code, deviceName, deviceModel: deviceModel);
        api.close();
        await store.savePairing(
          primaryUrl: primary,
          fallbackUrl: fallback,
          pair: pair,
          deviceName: deviceName,
          deviceModel: deviceModel,
        );
        if (!mounted) return;
        _snack('已连接：${pair.serverName}');
        if (widget.firstRun) {
          Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => HomePage(store: store)));
        } else {
          Navigator.of(context).pop();
        }
        return;
      } on UnauthorizedException catch (e) {
        api.close();
        lastError = e.message;
        break; // 配对码错误 / 过期，换地址也没用
      } on SyncException catch (e) {
        api.close();
        lastError = e.message;
        // 网络或地址问题：尝试下一个候选地址
      } catch (e) {
        api.close();
        lastError = '配对失败：$e';
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = lastError ?? '配对失败，请检查地址与配对码';
    });
  }

  Future<void> _saveAddresses() async {
    setState(() => _error = null);
    final primary = _normalizeOrError(_primary.text, '服务器地址');
    if (primary == null) return;
    final fallback = _normalizeOrError(_fallback.text, '备用地址', required: false);
    if (fallback == null) return;
    await store.update(store.settings.copyWith(primaryUrl: primary, fallbackUrl: fallback));
    _snack('地址已保存，无需重新配对');
    if (mounted) Navigator.of(context).pop();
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
    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => ConnectPage(store: store, firstRun: true)),
      (_) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final paired = store.settings.paired;
    return Scaffold(
      appBar: AppBar(title: Text(widget.firstRun ? '连接电脑' : '连接设置')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (!paired) _StepsCard(theme: theme),
            if (!paired) const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('服务器地址', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 4),
                    Text(
                      '电脑端打开 Tunwell 并启动隧道后，把飞书推送里的公网地址粘贴到这里；同一 Wi-Fi 下也可以直接填电脑的局域网地址。',
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _primary,
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: '公网地址 / 局域网地址',
                        hintText: 'https://xxx.trycloudflare.com 或 http://192.168.1.5:9527',
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          tooltip: '从剪贴板粘贴并识别',
                          icon: const Icon(Icons.content_paste_go),
                          onPressed: _pastePrimary,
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
                        helperText: '外网地址连不上时自动改用这个地址，建议填家里 Wi-Fi 下的局域网地址',
                        helperMaxLines: 2,
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          tooltip: '从剪贴板粘贴并识别',
                          icon: const Icon(Icons.content_paste_go),
                          onPressed: _pasteFallback,
                        ),
                      ),
                    ),
                    if (paired) ...[
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.tonalIcon(
                          onPressed: _busy ? null : _saveAddresses,
                          icon: const Icon(Icons.save_outlined),
                          label: const Text('只保存地址（无需重新配对）'),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '临时域名每次重启隧道都会变化：收到新的飞书推送后，把新地址粘贴到这里保存即可，Token 不变。',
                        style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(paired ? '用配对码重新连接' : '输入配对码', style: theme.textTheme.titleMedium),
                    const SizedBox(height: 4),
                    Text(
                      '在电脑端 Tunwell「手机备份」卡片点击「生成配对码」，把 6 位数字填到这里（5 分钟内有效，仅可使用一次）。',
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _code,
                      keyboardType: TextInputType.number,
                      maxLength: 6,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      style: const TextStyle(fontSize: 22, letterSpacing: 8, fontWeight: FontWeight.w600),
                      decoration: const InputDecoration(
                        labelText: '6 位配对码',
                        hintText: '000000',
                        counterText: '',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _name,
                      maxLength: 30,
                      decoration: const InputDecoration(
                        labelText: '设备名称（显示在电脑端）',
                        counterText: '',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    if (_error != null) ...[
                      const SizedBox(height: 8),
                      Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
                    ],
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      height: 48,
                      child: FilledButton.icon(
                        onPressed: _busy ? null : _pair,
                        icon: _busy
                            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.link),
                        label: Text(paired ? '用配对码重新连接' : '配对并连接'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (paired) ...[
              const SizedBox(height: 12),
              Center(
                child: TextButton.icon(
                  onPressed: _busy ? null : _unpair,
                  icon: const Icon(Icons.link_off),
                  label: const Text('解除配对'),
                ),
              ),
            ],
            const SizedBox(height: 16),
            Text(
              '安全说明：配对成功后手机会保存一个随机设备 Token（存在系统安全存储里），电脑端只保存它的哈希值。之后备份都凭 Token 鉴权，地址变化不需要重新配对。',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _StepsCard extends StatelessWidget {
  const _StepsCard({required this.theme});

  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    final steps = <(String, String)>[
      ('1', '电脑端打开 Tunwell，确认「手机备份」显示运行中，然后启动隧道'),
      ('2', '把飞书推送里的公网地址粘贴到下面（没配飞书就复制电脑端显示的公网地址；在家也可填局域网地址）'),
      ('3', '点「生成配对码」，把 6 位数字填到下方，完成配对'),
    ];
    return Card(
      color: theme.colorScheme.primaryContainer.withValues(alpha: 0.45),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('三步连接旧电脑', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(height: 10),
            for (final (n, text) in steps)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    CircleAvatar(radius: 11, child: Text(n, style: const TextStyle(fontSize: 12))),
                    const SizedBox(width: 10),
                    Expanded(child: Text(text, style: theme.textTheme.bodyMedium)),
                  ],
                ),
              ),
            Text(
              '首版只做备份：照片和视频只会被读取并保存到电脑，不会从手机删除。',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
