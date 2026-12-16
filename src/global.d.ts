import type { AppConfig, RuntimeState, UpdateState, TokenStatus } from '../electron/types';

export interface TunwellApi {
  platform: string;
  getState: () => Promise<{ config: AppConfig; runtime: RuntimeState; update: UpdateState; version: string; token: TokenStatus }>;
  saveConfig: (cfg: AppConfig) => Promise<AppConfig>;
  start: (cfg: AppConfig) => Promise<RuntimeState>;
  stop: () => Promise<RuntimeState>;
  copy: (text: string) => Promise<void>;
  openExternal: (url: string) => Promise<void>;
  chooseDirectory: () => Promise<string | null>;
  checkUpdate: () => Promise<UpdateState>;
  installUpdate: () => Promise<UpdateState>;
  pauseUpdate: () => Promise<UpdateState>;
  resumeUpdate: () => Promise<UpdateState>;
  cancelUpdate: () => Promise<UpdateState>;
  getTokenStatus: () => Promise<TokenStatus>;
  saveToken: (token: string) => Promise<{ ok: boolean; encrypted: boolean; error?: string; status: TokenStatus }>;
  clearToken: () => Promise<TokenStatus>;
  onState: (cb: (state: RuntimeState) => void) => () => void;
  onLog: (cb: (logs: string[]) => void) => () => void;
  onUpdate: (cb: (state: UpdateState) => void) => () => void;
}

declare global {
  interface Window {
    api: TunwellApi;
  }
}
