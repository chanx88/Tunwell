'use strict';

import { contextBridge, ipcRenderer } from 'electron';
import type { AppConfig, RuntimeState, UpdateState, TokenStatus } from './types';

contextBridge.exposeInMainWorld('api', {
  platform: process.platform,
  getState: () => ipcRenderer.invoke('state:get'),
  saveConfig: (cfg: AppConfig) => ipcRenderer.invoke('config:save', cfg),
  start: (cfg: AppConfig) => ipcRenderer.invoke('tunnel:start', cfg),
  stop: () => ipcRenderer.invoke('tunnel:stop'),
  copy: (text: string) => ipcRenderer.invoke('clipboard:write', text),
  openExternal: (url: string) => ipcRenderer.invoke('shell:open', url),
  chooseDirectory: () => ipcRenderer.invoke('dialog:openDirectory'),
  checkUpdate: () => ipcRenderer.invoke('update:check'),
  installUpdate: () => ipcRenderer.invoke('update:install'),
  pauseUpdate: () => ipcRenderer.invoke('update:pause'),
  resumeUpdate: () => ipcRenderer.invoke('update:resume'),
  cancelUpdate: () => ipcRenderer.invoke('update:cancel'),
  getTokenStatus: () => ipcRenderer.invoke('token:status') as Promise<TokenStatus>,
  saveToken: (token: string) => ipcRenderer.invoke('token:save', token) as Promise<{ ok: boolean; encrypted: boolean; error?: string; status: TokenStatus }>,
  clearToken: () => ipcRenderer.invoke('token:clear') as Promise<TokenStatus>,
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
