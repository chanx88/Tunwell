export type RouteType = 'proxy' | 'static';

export interface Route {
  path: string;
  /** 反向代理目标地址（type=proxy 时必填） */
  target: string;
  /** 静态目录绝对路径（type=static 时必填） */
  dir: string;
  type: RouteType;
  stripPrefix: boolean;
  /** 是否启用；缺省视为启用。禁用的路由保留配置但不参与转发 */
  enabled?: boolean;
}

export type Protocol = 'http2' | 'quic';
export type Theme = 'light' | 'dark';
export type TunnelMode = 'quick' | 'named';

export const ACCENT_COLORS = [
  { id: 'blue', label: '海蓝', value: '#2f6fed', value2: '#235fd8' },
  { id: 'violet', label: '紫罗兰', value: '#7c5cff', value2: '#6846e8' },
  { id: 'green', label: '青绿', value: '#16a34a', value2: '#12833d' },
  { id: 'orange', label: '暖橙', value: '#f97316', value2: '#dc5d0c' },
  { id: 'rose', label: '玫红', value: '#e11d48', value2: '#bd163c' },
] as const;

export type AccentId = (typeof ACCENT_COLORS)[number]['id'];

export interface AppConfig {
  proxyPort: number;
  protocol: Protocol;
  theme: Theme;
  accent: AccentId;
  autoStart: boolean;
  preventSleep: boolean;
  routes: Route[];
  /** 隧道模式：quick 临时域名 / named 固定域名（需 token + hostname） */
  tunnelMode: TunnelMode;
  /** Named Tunnel 绑定的固定域名，例如 dockwell.example.com */
  hostname: string;
  /** 是否启用手机备份服务（局域网 / 隧道均可访问） */
  syncEnabled: boolean;
  /** 手机备份服务端口（默认 9527，被占用自动顺延） */
  syncPort: number;
  /** 手机备份保存目录；空串表示使用默认目录（用户主目录下 TunwellBackup） */
  backupDir: string;
  /** 是否允许同一局域网内的手机直连备份服务 */
  syncLan: boolean;
  /** 隧道启动成功后是否自动把公网地址推送到飞书机器人 / 微信 */
  pushOnTunnelStart: boolean;
}

/** 已配对手机设备（不含 Token 哈希，可安全下发渲染层） */
export interface SyncDeviceInfo {
  id: string;
  name: string;
  /** 手机型号（如 "Xiaomi 14" / "Pixel 8"）；旧版本配对时为空串 */
  model: string;
  createdAt: number;
  lastSeenAt: number;
}

/** 已备份文件索引条目 */
export interface SyncFileInfo {
  id: string;
  sha256: string;
  size: number;
  /** 手机上的原始文件名 */
  name: string;
  /** 相对备份根目录的落盘路径（统一用 / 分隔） */
  relPath: string;
  mime: string;
  /** 手机端文件修改时间（毫秒） */
  mtime: number;
  backedUpAt: number;
  deviceId: string;
  deviceName: string;
  /** 上传该文件的手机型号；旧索引条目缺省为空串 */
  deviceModel: string;
}

/** 已备份文件的来源设备（用于按手机名 / 型号过滤） */
export interface SyncFileSource {
  deviceId: string;
  deviceName: string;
  deviceModel: string;
  fileCount: number;
  lastBackedUpAt: number;
}

/** 备份文件列表查询结果 */
export interface SyncFileQueryResult {
  total: number;
  items: SyncFileInfo[];
  sources: SyncFileSource[];
}

export interface PairCodeInfo {
  code: string;
  expiresAt: number;
}

export interface SyncPushResult {
  at: number;
  ok: boolean;
  message: string;
  trigger: 'auto' | 'manual';
}

export interface SyncWebhookStatus {
  configured: boolean;
  encryptionAvailable: boolean;
}

/** 微信推送（微信公众号模板消息）配置 */
export interface WechatPushConfig {
  appId: string;
  appSecret: string;
  openId: string;
  templateId: string;
}

/** 手机备份面板状态（主进程 → 渲染层） */
/** 公网侧健康探测结果（用于发现隧道被多台机器/多个 connector 分流等异常） */
export interface SyncPublicCheck {
  ok: boolean;
  checkedAt: number;
  okCount: number;
  total: number;
  detail: string;
}

export interface SyncState {
  running: boolean;
  port: number | null;
  error: string | null;
  /** 局域网可访问地址列表（仅在开启局域网访问时非空） */
  lanUrls: string[];
  backupDir: string;
  pairCode: PairCodeInfo | null;
  devices: SyncDeviceInfo[];
  recent: SyncFileInfo[];
  fileCount: number;
  totalBytes: number;
  freeBytes: number | null;
  chunkSize: number;
  lastPush: SyncPushResult | null;
  /** 飞书机器人 Webhook 配置状态 */
  webhook: SyncWebhookStatus;
  /** 微信推送（公众号模板消息）配置状态 */
  wechatPush: SyncWebhookStatus;
  /** 最近一次公网地址探测结果；隧道未运行或尚未完成探测时为 null */
  publicCheck: SyncPublicCheck | null;
}

/** Token 仅在主进程内通过 safeStorage 加密存取，绝不下发到渲染层，故不放进 AppConfig */
export interface TokenStatus {
  configured: boolean;
  /** 当前系统是否支持加密存储（false 时 token 以明文落盘，需注意本机安全） */
  encryptionAvailable: boolean;
}

export type RuntimeStatus = 'stopped' | 'starting' | 'running' | 'stopping' | 'error';

export interface RuntimeState {
  status: RuntimeStatus;
  publicUrl: string | null;
  proxyPort: number | null;
  error: string | null;
  logs: string[];
}

export type UpdateStatus =
  | 'idle'
  | 'checking'
  | 'available'
  | 'downloading'
  | 'paused'
  | 'installing'
  | 'up-to-date'
  | 'error';

export interface UpdateState {
  status: UpdateStatus;
  version: string | null;
  notes: string | null;
  progress: number;
  error: string | null;
  downloadUrl: string | null;
  /** 安装包总字节数（来自 GitHub API 的 asset.size，权威值） */
  downloadSize: number;
  /** 已下载字节数 */
  downloadedBytes: number;
}
