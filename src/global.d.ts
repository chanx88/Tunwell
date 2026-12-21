import type { AppConfig, RuntimeState, UpdateState, TokenStatus, SyncState, SyncPushResult, WechatPushConfig } from '../electron/types';

export interface TunwellApi {
  platform: string;
  getState: () => Promise<{ config: AppConfig; runtime: RuntimeState; update: UpdateState; version: string; token: TokenStatus; sync: SyncState }>;
  saveConfig: (cfg: AppConfig) => Promise<AppConfig>;
  start: (cfg: AppConfig) => Promise<RuntimeState>;
  stop: () => Promise<RuntimeState>;
  copy: (text: string) => Promise<void>;
  openExternal: (url: string) => Promise<void>;
  chooseDirectory: (title?: string) => Promise<string | null>;
  checkUpdate: () => Promise<UpdateState>;
  installUpdate: () => Promise<UpdateState>;
  pauseUpdate: () => Promise<UpdateState>;
  resumeUpdate: () => Promise<UpdateState>;
  cancelUpdate: () => Promise<UpdateState>;
  getTokenStatus: () => Promise<TokenStatus>;
  saveToken: (token: string) => Promise<{ ok: boolean; encrypted: boolean; error?: string; status: TokenStatus }>;
  clearToken: () => Promise<TokenStatus>;
  // 手机备份
  newPairCode: () => Promise<SyncState>;
  removeDevice: (id: string) => Promise<SyncState>;
  openBackupDir: () => Promise<{ ok: boolean; error?: string }>;
  saveWebhook: (url: string) => Promise<{ ok: boolean; encrypted: boolean; error?: string; sync: SyncState }>;
  clearWebhook: () => Promise<SyncState>;
  saveWechatPush: (cfg: WechatPushConfig) => Promise<{ ok: boolean; encrypted: boolean; error?: string; sync: SyncState }>;
  clearWechatPush: () => Promise<SyncState>;
  pushNow: () => Promise<{ result: SyncPushResult; sync: SyncState }>;
  onSync: (cb: (state: SyncState) => void) => () => void;
  onState: (cb: (state: RuntimeState) => void) => () => void;
  onLog: (cb: (logs: string[]) => void) => () => void;
  onUpdate: (cb: (state: UpdateState) => void) => () => void;
}

declare global {
  interface Window {
    api: TunwellApi;
  }
}
