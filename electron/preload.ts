'use strict';

import { contextBridge, ipcRenderer } from 'electron';
import type { AppConfig, RuntimeState, UpdateState } from './types';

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
