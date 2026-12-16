'use strict';

import { contextBridge, ipcRenderer } from 'electron';
import type { AppConfig, RuntimeState } from './types';

contextBridge.exposeInMainWorld('api', {
  platform: process.platform,
  getState: () => ipcRenderer.invoke('state:get'),
  saveConfig: (cfg: AppConfig) => ipcRenderer.invoke('config:save', cfg),
  start: (cfg: AppConfig) => ipcRenderer.invoke('tunnel:start', cfg),
  stop: () => ipcRenderer.invoke('tunnel:stop'),
  copy: (text: string) => ipcRenderer.invoke('clipboard:write', text),
  openExternal: (url: string) => ipcRenderer.invoke('shell:open', url),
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
