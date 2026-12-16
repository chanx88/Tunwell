export interface Route {
  path: string;
  target: string;
  stripPrefix: boolean;
}

export type Protocol = 'http2' | 'quic';
export type Theme = 'light' | 'dark';

export interface AppConfig {
  proxyPort: number;
  protocol: Protocol;
  theme: Theme;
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
