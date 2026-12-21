/// 服务器地址归一化（纯 Dart，便于单测）。
///
/// 两类访问方式对应两种地址形态：
/// - 局域网直连：`http://192.168.1.5:9527`，备份服务直接监听该端口，根路径就是 API
/// - 经 Cloudflare 隧道：`https://xxx.trycloudflare.com` 或固定域名，隧道转发到本地代理，
///   备份服务挂在内部路由 `/__tunwell/sync` 下，因此需要自动补上该前缀
const String kInternalSyncPath = '/__tunwell/sync';

bool _isPrivateHost(String host) {
  final h = host.toLowerCase();
  if (h == 'localhost' || h == '::1' || h.endsWith('.local')) return true;
  final parts = h.split('.');
  if (parts.length == 4) {
    final nums = parts.map(int.tryParse).toList();
    if (nums.every((n) => n != null && n >= 0 && n <= 255)) {
      final a = nums[0]!;
      final b = nums[1]!;
      if (a == 127 || a == 10) return true;
      if (a == 192 && b == 168) return true;
      if (a == 172 && b >= 16 && b <= 31) return true;
      if (a == 169 && b == 254) return true;
    }
  }
  return false;
}

/// 把用户粘贴的地址归一化为 API 根地址；无法解析时返回 null。
///
/// - 缺少协议：私有地址补 `http://`，公网域名补 `https://`
/// - 公网地址且未带路径：自动补 `/__tunwell/sync`
/// - 私有地址：保持根路径（直连备份服务端口）
/// - 去掉末尾多余的 `/`
String? tryNormalizeServerUrl(String raw) {
  var s = raw.trim().replaceAll(RegExp(r'\s+'), '');
  if (s.isEmpty) return null;
  if (!s.contains('://')) {
    final hostPart = s.split('/').first.split(':').first;
    final isIp = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(hostPart);
    final scheme = _isPrivateHost(hostPart) || isIp ? 'http' : 'https';
    s = '$scheme://$s';
  }
  Uri uri;
  try {
    uri = Uri.parse(s);
  } catch (_) {
    return null;
  }
  if (uri.host.isEmpty) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;

  var path = uri.path;
  while (path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  if (path.isEmpty) {
    path = _isPrivateHost(uri.host) ? '' : kInternalSyncPath;
  }
  final rebuilt = Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: path,
  );
  var out = rebuilt.toString();
  while (out.endsWith('/')) {
    out = out.substring(0, out.length - 1);
  }
  return out;
}

/// 同 [tryNormalizeServerUrl]，非法时抛 [ArgumentError]
String normalizeServerUrl(String raw) {
  final normalized = tryNormalizeServerUrl(raw);
  if (normalized == null) {
    throw ArgumentError('服务器地址格式不正确');
  }
  return normalized;
}

/// 从一段文本（例如飞书 / 微信推送消息、整段聊天记录）中提取第一个 http(s) 地址；
/// 找不到时退回第一行非空文本（方便用户直接粘贴纯地址）。
String? extractServerUrlFromText(String text) {
  final match = RegExp("https?://[^\\s，。；、）)】\\]\"'<>]+").firstMatch(text);
  if (match != null) return match.group(0);
  for (final line in text.split(RegExp(r'[\r\n]'))) {
    final trimmed = line.trim();
    if (trimmed.isNotEmpty) return trimmed;
  }
  return null;
}
