'use strict';

import fs from 'node:fs';
import path from 'node:path';
import { spawn, ChildProcess } from 'node:child_process';
import {
  app,
  BrowserWindow,
  ipcMain,
  dialog,
  clipboard,
  shell,
  Notification,
  Tray,
  Menu,
  nativeImage,
  powerSaveBlocker,
} from 'electron';

import { loadConfig, saveConfig } from './config';
import { startProxy } from './proxy';
import { startTunnel, killAllTunnels, resourceRoot } from './tunnel';
import { initUpdater, checkForUpdates, installUpdate, pauseUpdate, resumeUpdate, cancelUpdate } from './updater';
import { saveToken, loadToken, clearToken, tokenStatus } from './credentials';
import type { AppConfig, RuntimeState, UpdateState, TokenStatus } from './types';
import type { BrowserWindowConstructorOptions } from 'electron';

type CodedError = Error & { code?: string; cancelled?: boolean };

const isMac = process.platform === 'darwin';
const isWin = process.platform === 'win32';
const isLinux = process.platform === 'linux';

let win: BrowserWindow | null = null;
let tray: Tray | null = null;
let proxyHandle: { port: number; close: () => void } | null = null;
let tunnelHandle: { url: string; stop: () => void } | null = null;
let caffeinateProc: ChildProcess | null = null;
let powerBlockerId: number | null = null;
let isQuitting = false;
let retryWait: { cancel: () => void } | null = null; // 限流自动重试的等待句柄
let currentUpdate: UpdateState = {
  status: 'idle',
  version: null,
  notes: null,
  progress: 0,
  error: null,
  downloadUrl: null,
  downloadSize: 0,
  downloadedBytes: 0,
};

// Cloudflare Quick Tunnel 429 限流后的自动重试等待（毫秒）
const RATE_LIMIT_RETRY_DELAYS = [30000, 60000, 90000];

const runtime: RuntimeState = {
  status: 'stopped', // stopped | starting | running | stopping | error
  publicUrl: null,
  proxyPort: null,
  error: null,
  logs: [],
};

const STATUS_TEXT = {
  stopped: '未启动',
  starting: '启动中…',
  running: '运行中',
  stopping: '停止中…',
  error: '出错',
};

function pushLog(line: string) {
  runtime.logs.push(line);
  if (runtime.logs.length > 200) runtime.logs = runtime.logs.slice(-200);
  if (win && !win.isDestroyed()) win.webContents.send('log', runtime.logs);
}

function setRuntime(patch: Partial<RuntimeState>) {
  Object.assign(runtime, patch);
  if (win && !win.isDestroyed()) win.webContents.send('state', snapshot());
  updateTrayMenu();
}

function setUpdate(patch: Partial<UpdateState>) {
  currentUpdate = { ...currentUpdate, ...patch };
  if (win && !win.isDestroyed()) win.webContents.send('update', currentUpdate);
  updateTrayMenu();
}

function snapshot(): RuntimeState {
  return {
    status: runtime.status,
    publicUrl: runtime.publicUrl,
    proxyPort: runtime.proxyPort,
    error: runtime.error,
    logs: runtime.logs,
  };
}

function validateConfig(cfg: AppConfig | null | undefined): string | null {
  if (!cfg || !Array.isArray(cfg.routes) || cfg.routes.length === 0) {
    return '请至少配置一条路由（路径 → 内网服务地址）';
  }
  // 禁用的路由不参与校验与转发
  const activeRoutes = cfg.routes.filter((r) => r.enabled !== false);
  if (activeRoutes.length === 0) {
    return '所有路由都被禁用了，请至少启用一条路由';
  }
  if (cfg.tunnelMode === 'named') {
    if (!cfg.hostname || !/^[a-z0-9-]+(\.[a-z0-9-]+)+$/i.test(cfg.hostname)) {
      return '固定域名隧道需要填写有效的域名（例如 tunwell.example.com）';
    }
    if (!loadToken()) {
      return '固定域名隧道需要先在设置中保存 Cloudflare Tunnel Token';
    }
  }
  for (const r of activeRoutes) {
    if (r.type === 'static') {
      try {
        if (!fs.statSync(r.dir).isDirectory()) return `静态目录无效: ${r.dir}`;
      } catch {
        return `静态目录不存在: ${r.dir}`;
      }
      continue;
    }
    try {
      const u = new URL(r.target);
      if (!/^https?:$/.test(u.protocol)) return `目标地址协议不支持: ${r.target}`;
    } catch {
      return `目标地址无效: ${r.target}`;
    }
  }
  return null;
}

function notify(title: string, body: string) {
  try {
    if (Notification.isSupported()) new Notification({ title, body }).show();
  } catch {
    /* ignore */
  }
}

/* ---------------- 防止休眠（macOS: caffeinate / Windows & Linux: powerSaveBlocker） ---------------- */

function startSleepGuard() {
  if (caffeinateProc || powerBlockerId !== null) return;
  if (!loadConfig().preventSleep) return;

  if (isMac) {
    try {
      caffeinateProc = spawn('/usr/bin/caffeinate', ['-i', '-s'], { stdio: 'ignore' });
      caffeinateProc.on('exit', () => {
        caffeinateProc = null;
      });
      caffeinateProc.on('error', (err) => {
        caffeinateProc = null;
        pushLog(`[system] caffeinate 启动失败: ${err.message}`);
      });
      pushLog('[system] 已开启防休眠（caffeinate -i -s），隧道运行期间 Mac 不会空闲休眠');
    } catch (err) {
      pushLog(`[system] 防休眠启动失败: ${err.message}`);
    }
    return;
  }

  // Windows / Linux：使用 Electron 原生电源锁，阻止系统空闲休眠（允许息屏）
  try {
    powerBlockerId = powerSaveBlocker.start('prevent-app-suspension');
    pushLog('[system] 已开启防休眠（系统电源锁），隧道运行期间不会空闲休眠');
  } catch (err) {
    powerBlockerId = null;
    pushLog(`[system] 防休眠启动失败: ${err.message}`);
  }
}

function stopSleepGuard() {
  if (caffeinateProc) {
    try {
      caffeinateProc.kill('SIGTERM');
    } catch {
      /* ignore */
    }
    caffeinateProc = null;
    pushLog('[system] 已关闭防休眠');
  }
  if (powerBlockerId !== null) {
    try {
      powerSaveBlocker.stop(powerBlockerId);
    } catch {
      /* ignore */
    }
    powerBlockerId = null;
    pushLog('[system] 已关闭防休眠');
  }
}

/* ---------------- 开机自启（macOS / Windows 走系统登录项，Linux 写 XDG autostart） ---------------- */

function linuxAutostartPath() {
  return path.join(app.getPath('home'), '.config', 'autostart', 'tunwell.desktop');
}

// 改名前的旧自启文件，存在则顺手清掉，避免重复启动
function legacyLinuxAutostartPath() {
  return path.join(app.getPath('home'), '.config', 'autostart', 'home-tunnel.desktop');
}

function linuxAutostartContent() {
  const quote = (s: string) => `"${String(s).replace(/"/g, '\\"')}"`;
  const exec = app.isPackaged ? quote(process.execPath) : `${quote(process.execPath)} ${quote(app.getAppPath())}`;
  return [
    '[Desktop Entry]',
    'Type=Application',
    'Name=Tunwell',
    'Comment=Expose local services via Cloudflare Quick Tunnel',
    `Exec=${exec}`,
    'Terminal=false',
    'X-GNOME-Autostart-enabled=true',
    '',
  ].join('\n');
}

function applyAutoStart(enabled: boolean) {
  const on = !!enabled;
  try {
    let actual = false;

    if (isMac) {
      if (app.isPackaged) {
        app.setLoginItemSettings({ openAtLogin: on, openAsHidden: true });
      } else {
        // 开发模式：把 Electron 二进制 + 项目路径注册为登录项
        app.setLoginItemSettings({ openAtLogin: on, openAsHidden: true, path: process.execPath, args: [app.getAppPath()] });
      }
      actual = app.getLoginItemSettings().openAtLogin;
    } else if (isWin) {
      const args = app.isPackaged ? [] : [app.getAppPath()];
      app.setLoginItemSettings({ openAtLogin: on, path: process.execPath, args });
      actual = app.getLoginItemSettings({ path: process.execPath, args }).openAtLogin;
    } else if (isLinux) {
      const file = linuxAutostartPath();
      const legacy = legacyLinuxAutostartPath();
      if (on) {
        fs.mkdirSync(path.dirname(file), { recursive: true });
        fs.writeFileSync(file, linuxAutostartContent(), { mode: 0o644 });
        if (fs.existsSync(legacy)) fs.unlinkSync(legacy);
      } else if (fs.existsSync(file)) {
        fs.unlinkSync(file);
      }
      actual = fs.existsSync(file);
    }

    pushLog(`[system] 开机自启已${on ? '开启' : '关闭'}（系统登录项：${actual ? '已注册' : '未注册'}）`);
  } catch (err) {
    pushLog(`[system] 设置开机自启失败: ${err.message}`);
  }
}

/* ---------------- 托盘 ---------------- */

function trayIcon() {
  const dir = path.join(resourceRoot(), 'icons');
  // macOS 用模板图（系统自动适配浅/深色菜单栏），Windows / Linux 用彩色图
  const file = isMac ? 'trayTemplate.png' : 'tray.png';
  const iconPath = path.join(dir, file);
  if (!fs.existsSync(iconPath)) return null;
  const img = nativeImage.createFromPath(iconPath);
  if (img.isEmpty()) return null;
  if (isMac) img.setTemplateImage(true);
  return img;
}

function showWindow() {
  if (!win || win.isDestroyed()) {
    createWindow();
    return;
  }
  if (win.isMinimized()) win.restore();
  win.show();
  win.focus();
}

function createTray() {
  const icon = trayIcon();
  if (!icon) {
    pushLog('[system] 未找到托盘图标，跳过托盘创建（可运行 npm run icons 生成）');
    return;
  }
  try {
    tray = new Tray(icon);
    tray.on('click', showWindow);
    tray.on('double-click', showWindow);
    updateTrayMenu();
  } catch (err) {
    // 部分 Linux 桌面环境缺少托盘支持（如未安装 libappindicator），降级为普通窗口应用
    tray = null;
    pushLog(`[system] 当前系统不支持托盘，已降级为普通窗口模式: ${err.message}`);
  }
}

function updateTrayMenu() {
  if (!tray) return;
  const running = runtime.status === 'running';
  const busy = runtime.status === 'starting' || runtime.status === 'stopping';

  tray.setToolTip(runtime.publicUrl ? `Tunwell · ${runtime.publicUrl}` : `Tunwell · ${STATUS_TEXT[runtime.status] || runtime.status}`);

  const menu = Menu.buildFromTemplate([
    { label: `状态：${STATUS_TEXT[runtime.status] || runtime.status}`, enabled: false },
    { label: runtime.publicUrl || '暂无公网地址', enabled: false },
    { type: 'separator' },
    { label: '显示主窗口', click: showWindow },
    { label: '启动隧道', enabled: !running && !busy, click: () => startFlow(loadConfig()) },
    { label: '停止隧道', enabled: running || runtime.status === 'starting', click: () => stopFlow() },
    { label: '复制公网地址', enabled: !!runtime.publicUrl, click: () => clipboard.writeText(runtime.publicUrl || '') },
    { type: 'separator' },
    currentUpdate.status === 'available'
      ? { label: `有新版本 ${currentUpdate.version} · 点击更新`, click: () => { showWindow(); void installUpdate(); } }
      : { label: '检查更新', click: () => { void checkForUpdates(); } },
    { type: 'separator' },
    {
      label: '退出 Tunwell',
      click: () => {
        isQuitting = true;
        app.quit();
      },
    },
  ]);
  tray.setContextMenu(menu);
}

/* ---------------- 限流自动重试 ---------------- */

function sleepRetry(ms: number): Promise<boolean> {
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      retryWait = null;
      resolve(true);
    }, ms);
    retryWait = {
      cancel: () => {
        clearTimeout(timer);
        retryWait = null;
        resolve(false);
      },
    };
  });
}

function cancelRetryWait() {
  if (retryWait) retryWait.cancel();
}

/* ---------------- 生命周期 ---------------- */

function cleanup() {
  cancelRetryWait();
  stopSleepGuard();
  if (tunnelHandle) {
    tunnelHandle.stop();
    tunnelHandle = null;
  }
  // 兜底：杀掉所有存活的 cloudflared（含失败/超时路径可能残留的子进程）
  killAllTunnels();
  if (proxyHandle) {
    proxyHandle.close();
    proxyHandle = null;
  }
}

async function startFlow(rawConfig: AppConfig): Promise<RuntimeState> {
  if (runtime.status === 'running' || runtime.status === 'starting') {
    return snapshot();
  }

  const cfg = saveConfig(rawConfig);
  const invalid = validateConfig(cfg);
  if (invalid) {
    setRuntime({ status: 'error', error: invalid, publicUrl: null, proxyPort: null });
    return snapshot();
  }

  cleanup();
  runtime.logs = [];
  setRuntime({ status: 'starting', error: null, publicUrl: null, proxyPort: null });
  pushLog(`[tunnel] 隧道模式：${cfg.tunnelMode === 'named' ? `固定域名（${cfg.hostname}）` : '临时域名（Quick Tunnel）'}`);

  try {
    proxyHandle = await startProxy({
      port: cfg.proxyPort,
      routes: cfg.routes,
      onLog: pushLog,
    });
    setRuntime({ proxyPort: proxyHandle.port });

    let tunnel = null;
    let retries = 0;
    for (;;) {
      try {
        tunnel = await startTunnel({
          localUrl: `http://127.0.0.1:${proxyHandle.port}`,
          protocol: cfg.protocol,
          mode: cfg.tunnelMode,
          hostname: cfg.hostname,
          token: cfg.tunnelMode === 'named' ? loadToken() || '' : '',
          onLog: pushLog,
          onExit: (code, signal) => {
            if (runtime.status === 'running') {
              pushLog(`[tunnel] cloudflared 意外退出 (code=${code}, signal=${signal})`);
              cleanup();
              setRuntime({
                status: 'error',
                error: '隧道进程意外退出，请重新启动',
                publicUrl: null,
                proxyPort: null,
              });
              notify('Tunwell', '隧道已断开，公网地址失效');
            }
          },
        });
        break;
      } catch (err) {
        const e = err as CodedError;
        // 仅对 Cloudflare 429 限流做自动退避重试；用户中途停止则直接取消
        if (e.code === 'RATE_LIMITED' && retries < RATE_LIMIT_RETRY_DELAYS.length && String(runtime.status) === 'starting') {
          const delay = RATE_LIMIT_RETRY_DELAYS[retries];
          retries += 1;
          const secs = Math.round(delay / 1000);
          const note = `Cloudflare 临时限流（HTTP 429），${secs} 秒后自动重试（第 ${retries}/${RATE_LIMIT_RETRY_DELAYS.length} 次）`;
          pushLog(`[tunnel] ${note}`);
          setRuntime({ error: note });
          const keepGoing = await sleepRetry(delay);
          if (!keepGoing || String(runtime.status) !== 'starting') {
            const cancelled: CodedError = new Error('已取消启动');
            cancelled.cancelled = true;
            throw cancelled;
          }
          setRuntime({ error: null });
          pushLog(`[tunnel] 第 ${retries} 次重试申请临时隧道…`);
          continue;
        }
        if (e.code === 'RATE_LIMITED' && retries >= RATE_LIMIT_RETRY_DELAYS.length) {
          const exhausted: CodedError = new Error(
            'Cloudflare 临时限流（HTTP 429），已自动重试 3 次仍未恢复。请等待 1~2 分钟后手动重试；若持续出现，请检查是否开启了 VPN/代理/加速器（Cloudflare 按公网出口 IP 限流），或更换网络后再试'
          );
          exhausted.code = 'RATE_LIMITED';
          throw exhausted;
        }
        throw err;
      }
    }
    tunnelHandle = tunnel;

    setRuntime({ status: 'running', publicUrl: tunnel.url, error: null });
    startSleepGuard();
    pushLog(`[tunnel] 公网地址: ${tunnel.url}`);
    notify('Tunwell 已启动', tunnel.url);
  } catch (err) {
    if (err && (err as CodedError).cancelled) return snapshot();
    pushLog(`[error] ${err.message}`);
    cleanup();
    setRuntime({ status: 'error', error: err.message, publicUrl: null, proxyPort: null });
  }

  return snapshot();
}

function stopFlow() {
  if (runtime.status === 'stopped' && !proxyHandle && !tunnelHandle) return snapshot();
  setRuntime({ status: 'stopping' });
  cleanup();
  setRuntime({ status: 'stopped', publicUrl: null, proxyPort: null, error: null });
  return snapshot();
}

function createWindow() {
  const windowOptions: BrowserWindowConstructorOptions = {
    width: 960,
    height: 800,
    minWidth: 820,
    minHeight: 640,
    backgroundColor: loadConfig().theme === 'dark' ? '#0f1115' : '#f4f6f9',
    show: false,
    webPreferences: {
      preload: path.join(__dirname, 'preload.js'),
      contextIsolation: true,
      nodeIntegration: false,
      sandbox: false,
    },
  };

  // macOS 使用沉浸式标题栏（红绿灯内嵌）；Windows / Linux 使用系统原生标题栏
  if (isMac) {
    windowOptions.titleBarStyle = 'hiddenInset';
    windowOptions.trafficLightPosition = { x: 16, y: 18 };
  } else {
    windowOptions.autoHideMenuBar = true;
  }

  win = new BrowserWindow(windowOptions);
  win.once('ready-to-show', () => win && win.show());

  const devUrl = process.env.VITE_DEV_SERVER_URL || 'http://127.0.0.1:5273';
  if (!app.isPackaged) {
    win!.loadURL(devUrl).catch(() => win!.loadFile(path.join(__dirname, '..', 'dist', 'index.html')));
  } else {
    win!.loadFile(path.join(__dirname, '..', 'dist', 'index.html'));
  }

  // 关闭窗口时隐藏到托盘，隧道继续运行；从托盘菜单"退出"才真正退出
  // 没有托盘（如缺少托盘支持的 Linux 桌面）时关闭即退出，避免应用"消失"无法找回
  win!.on('close', (e) => {
    if (!isQuitting && tray) {
      e.preventDefault();
      win!.hide();
    }
  });

  win!.on('closed', () => {
    win = null;
  });
}

app.whenReady().then(() => {
  ipcMain.handle('state:get', () => ({
    config: loadConfig(),
    runtime: snapshot(),
    update: currentUpdate,
    version: app.getVersion(),
    token: tokenStatus(),
  }));

  ipcMain.handle('config:save', (_e, cfg) => {
    const before = loadConfig();
    const clean = saveConfig(cfg);
    if (before.autoStart !== clean.autoStart) applyAutoStart(clean.autoStart);
    if (before.preventSleep !== clean.preventSleep) {
      if (!clean.preventSleep) stopSleepGuard();
      else if (runtime.status === 'running') startSleepGuard();
    }
    return clean;
  });

  ipcMain.handle('tunnel:start', (_e, cfg) => startFlow(cfg));

  ipcMain.handle('tunnel:stop', () => stopFlow());

  ipcMain.handle('clipboard:write', (_e, text) => {
    clipboard.writeText(String(text || ''));
    return true;
  });

  ipcMain.handle('shell:open', (_e, url) => shell.openExternal(String(url)));

  // 选择静态目录：返回绝对路径，取消返回 null
  ipcMain.handle('dialog:openDirectory', async () => {
    if (!win || win.isDestroyed()) return null;
    const result = await dialog.showOpenDialog(win, {
      title: '选择要对外托管的文件夹',
      properties: ['openDirectory'],
    });
    return result.canceled || result.filePaths.length === 0 ? null : result.filePaths[0];
  });

  // Token 只接收「写入」与「状态查询」，绝不提供读取明文给渲染层的接口
  ipcMain.handle('token:status', () => tokenStatus());
  ipcMain.handle('token:save', (_e, token: string) => {
    const result = saveToken(token);
    if (result.ok) {
      pushLog(`[tunnel] Cloudflare Token 已保存（${result.encrypted ? '系统加密存储' : 'Base64 混淆存储，系统不支持加密'}）`);
    }
    return { ...result, status: tokenStatus() };
  });
  ipcMain.handle('token:clear', () => {
    clearToken();
    pushLog('[tunnel] Cloudflare Token 已清除');
    return tokenStatus();
  });

  ipcMain.handle('update:get', () => currentUpdate);
  ipcMain.handle('update:check', () => checkForUpdates());
  ipcMain.handle('update:install', () => installUpdate());
  ipcMain.handle('update:pause', () => pauseUpdate());
  ipcMain.handle('update:resume', () => resumeUpdate());
  ipcMain.handle('update:cancel', () => cancelUpdate());

  createWindow();
  createTray();
  initUpdater({ onState: setUpdate, onLog: pushLog });

  // 启动时同步一次登录项状态（幂等）
  const cfg = loadConfig();
  if (cfg.autoStart) applyAutoStart(true);

  app.on('activate', showWindow);
});

app.on('window-all-closed', () => {
  // 有托盘时窗口只会隐藏不会被真正关闭；走到这里说明没有托盘或正在退出
  app.quit();
});

app.on('before-quit', () => {
  isQuitting = true;
  cleanup();
});

app.on('will-quit', () => {
  cleanup();
});

// 兜底：被 kill / Ctrl+C 时也要回收子进程，避免残留 cloudflared / caffeinate
process.on('exit', cleanup);
for (const sig of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
  process.on(sig, () => {
    isQuitting = true;
    cleanup();
    app.quit();
  });
}

// 单实例锁
if (!app.requestSingleInstanceLock()) {
  app.quit();
} else {
  app.on('second-instance', showWindow);
}
