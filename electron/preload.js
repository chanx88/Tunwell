'use strict';

const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('api', {
  platform: process.platform,
  getState: () => ipcRenderer.invoke('state:get'),
  saveConfig: (cfg) => ipcRenderer.invoke('config:save', cfg),
  start: (cfg) => ipcRenderer.invoke('tunnel:start', cfg),
  stop: () => ipcRenderer.invoke('tunnel:stop'),
  copy: (text) => ipcRenderer.invoke('clipboard:write', text),
  openExternal: (url) => ipcRenderer.invoke('shell:open', url),
  onState: (cb) => {
    const handler = (_e, state) => cb(state);
    ipcRenderer.on('state', handler);
    return () => ipcRenderer.removeListener('state', handler);
  },
  onLog: (cb) => {
    const handler = (_e, logs) => cb(logs);
    ipcRenderer.on('log', handler);
    return () => ipcRenderer.removeListener('log', handler);
  },
});
