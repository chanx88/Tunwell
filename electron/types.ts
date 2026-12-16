export type RouteType = 'proxy' | 'static';

export interface Route {
  path: string;
  /** 反向代理目标地址（type=proxy 时必填） */
  target: string;
  /** 静态目录绝对路径（type=static 时必填） */
  dir: string;
  type: RouteType;
  stripPrefix: boolean;
}

export type Protocol = 'http2' | 'quic';
export type Theme = 'light' | 'dark';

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
}
