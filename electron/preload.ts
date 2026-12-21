'use strict';

import { contextBridge, ipcRenderer } from 'electron';
import type { AppConfig, RuntimeState, UpdateState, TokenStatus, SyncState, SyncPushResult, WechatPushConfig } from './types';

contextBridge.exposeInMainWorld('api', {
  platform: process.platform,
  getState: () => ipcRenderer.invoke('state:get'),
  saveConfig: (cfg: AppConfig) => ipcRenderer.invoke('config:save', cfg),
  start: (cfg: AppConfig) => ipcRenderer.invoke('tunnel:start', cfg),
  stop: () => ipcRenderer.invoke('tunnel:stop'),
  copy: (text: string) => ipcRenderer.invoke('clipboard:write', text),
  openExternal: (url: string) => ipcRenderer.invoke('shell:open', url),
  chooseDirectory: (title?: string) => ipcRenderer.invoke('dialog:openDirectory', title),
  checkUpdate: () => ipcRenderer.invoke('update:check'),
  installUpdate: () => ipcRenderer.invoke('update:install'),
  pauseUpdate: () => ipcRenderer.invoke('update:pause'),
  resumeUpdate: () => ipcRenderer.invoke('update:resume'),
  cancelUpdate: () => ipcRenderer.invoke('update:cancel'),
  getTokenStatus: () => ipcRenderer.invoke('token:status') as Promise<TokenStatus>,
  saveToken: (token: string) => ipcRenderer.invoke('token:save', token) as Promise<{ ok: boolean; encrypted: boolean; error?: string; status: TokenStatus }>,
  clearToken: () => ipcRenderer.invoke('token:clear') as Promise<TokenStatus>,
  // 手机备份
  newPairCode: () => ipcRenderer.invoke('sync:pair') as Promise<SyncState>,
  removeDevice: (id: string) => ipcRenderer.invoke('sync:device:remove', id) as Promise<SyncState>,
  openBackupDir: () =>
    ipcRenderer.invoke('sync:open-dir') as Promise<{ ok: boolean; error?: string }>,
  saveWebhook: (url: string) =>
    ipcRenderer.invoke('notify:saveWebhook', url) as Promise<{ ok: boolean; encrypted: boolean; error?: string; sync: SyncState }>,
  clearWebhook: () => ipcRenderer.invoke('notify:clearWebhook') as Promise<SyncState>,
  saveWechatPush: (cfg: WechatPushConfig) =>
    ipcRenderer.invoke('notify:saveWechatPush', cfg) as Promise<{ ok: boolean; encrypted: boolean; error?: string; sync: SyncState }>,
  clearWechatPush: () => ipcRenderer.invoke('notify:clearWechatPush') as Promise<SyncState>,
  pushNow: () => ipcRenderer.invoke('notify:push') as Promise<{ result: SyncPushResult; sync: SyncState }>,
  onSync: (cb: (state: SyncState) => void) => {
    const handler = (_e: unknown, state: SyncState) => cb(state);
    ipcRenderer.on('sync', handler);
    return () => ipcRenderer.removeListener('sync', handler);
  },
  onUpdate: (cb: (state: UpdateState) => void) => {
    const handler = (_e: unknown, state: UpdateState) => cb(state);
    ipcRenderer.on('update', handler);
    return () => ipcRenderer.removeListener('update', handler);
  },
  onState: (cb: (state: RuntimeState) => void) => {
    const handler = (_e: unknown, state: RuntimeState) => cb(state);
    ipcRenderer.on('state', handler);
    return () => ipcRenderer.removeListener('state', handler);
  },
  onLog: (cb: (logs: string[]) => void) => {
    const handler = (_e: unknown, logs: string[]) => cb(logs);
    ipcRenderer.on('log', handler);
    return () => ipcRenderer.removeListener('log', handler);
  },
});
