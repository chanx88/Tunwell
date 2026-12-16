'use strict';

/**
 * GitHub Releases 每日检查 + 一键下载安装。
 * 仅在用户点击后下载/运行安装包，绝不在后台静默更新。
 */
import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { app, shell, Notification } from 'electron';
import type { UpdateState } from './types';

const REPO = 'dcc123456/Tunwell';
const API_URL = `https://api.github.com/repos/${REPO}/releases/latest`;
const CHECK_INTERVAL_MS = 24 * 60 * 60 * 1000;

type ReleaseAsset = { name: string; browser_download_url: string; size: number };
type ReleaseInfo = { tag_name: string; body?: string; assets: ReleaseAsset[] };

let state: UpdateState = {
  status: 'idle',
  version: null,
  notes: null,
  progress: 0,
  error: null,
  downloadUrl: null,
};
let onStateChange: ((s: UpdateState) => void) | null = null;
let onLogMessage: ((line: string) => void) | null = null;

function setState(patch: Partial<UpdateState>) {
  state = { ...state, ...patch };
  onStateChange?.(state);
}

function versionParts(v: string): number[] {
  return v.replace(/^v/i, '').split(/[.-]/).map((n) => Number.parseInt(n, 10) || 0);
}

function isNewer(latest: string, current: string): boolean {
  const a = versionParts(latest);
  const b = versionParts(current);
  for (let i = 0; i < Math.max(a.length, b.length); i++) {
    const x = a[i] || 0;
    const y = b[i] || 0;
    if (x > y) return true;
    if (x < y) return false;
  }
  return false;
}

function pickAsset(release: ReleaseInfo): ReleaseAsset | null {
  const assets = release.assets || [];
  if (process.platform === 'win32') {
    return (
      assets.find((a) => /setup/i.test(a.name) && a.name.toLowerCase().endsWith('.exe')) ||
      assets.find((a) => a.name.toLowerCase().endsWith('.exe')) ||
      null
    );
  }
  if (process.platform === 'darwin') {
    const dmgs = assets.filter((a) => a.name.toLowerCase().endsWith('.dmg'));
    const arm = process.arch === 'arm64';
    return dmgs.find((a) => arm ? /arm64/i.test(a.name) : !/arm64/i.test(a.name)) || dmgs[0] || null;
  }
  return assets.find((a) => a.name.toLowerCase().endsWith('.appimage')) || null;
}

function notify(title: string, body: string) {
  try {
    if (Notification.isSupported()) new Notification({ title, body }).show();
  } catch {
    /* ignore */
  }
}

async function checkForUpdates(): Promise<UpdateState> {
  if (state.status === 'checking' || state.status === 'downloading' || state.status === 'installing') return state;
  setState({ status: 'checking', error: null });
  onLogMessage?.('[update] 检查 GitHub 最新版本…');
  try {
    const res = await fetch(API_URL, {
      headers: {
        'User-Agent': 'Tunwell-updater',
        Accept: 'application/vnd.github+json',
      },
      signal: AbortSignal.timeout(15000),
    });
    if (!res.ok) throw new Error(`GitHub API 返回 HTTP ${res.status}`);
    const release = (await res.json()) as ReleaseInfo;
    const latest = String(release.tag_name || '').trim();
    const current = app.getVersion();
    if (!latest || !isNewer(latest, current)) {
      setState({ status: 'up-to-date', version: latest || null, notes: null, downloadUrl: null });
      onLogMessage?.(`[update] 当前已是最新版本（${current}）`);
      return state;
    }
    const asset = pickAsset(release);
    if (!asset) {
      setState({ status: 'error', version: latest, error: '最新版本没有适用于当前平台的安装包' });
      return state;
    }
    setState({
      status: 'available',
      version: latest,
      notes: (release.body || '').slice(0, 600),
      downloadUrl: asset.browser_download_url,
      error: null,
    });
    onLogMessage?.(`[update] 发现新版本 ${latest}，当前版本 ${current}`);
    notify('Tunwell 有新版本', `发现 ${latest}，点击界面上的「立即更新」即可下载安装。`);
  } catch (err: any) {
    setState({ status: 'error', error: `检查更新失败：${err.message}` });
    onLogMessage?.(`[update] 检查失败：${err.message}`);
  }
  return state;
}

async function installUpdate(): Promise<UpdateState> {
  if (!state.downloadUrl) {
    setState({ status: 'error', error: '没有可下载的安装包，请重新检查更新' });
    return state;
  }
  const fileName = decodeURIComponent(state.downloadUrl.split('/').pop() || 'Tunwell-installer');
  const target = path.join(app.getPath('downloads'), fileName);
  try {
    setState({ status: 'downloading', progress: 0, error: null });
    onLogMessage?.(`[update] 正在下载 ${fileName}…`);
    const res = await fetch(state.downloadUrl, { headers: { 'User-Agent': 'Tunwell-updater' } });
    if (!res.ok || !res.body) throw new Error(`下载失败：HTTP ${res.status}`);
    const total = Number(res.headers.get('content-length') || 0);
    const file = fs.createWriteStream(target);
    const reader = res.body.getReader();
    let received = 0;
    let lastPercent = -1;
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value) {
        file.write(Buffer.from(value));
        received += value.length;
        if (total > 0) {
          const pct = Math.min(100, Math.round((received / total) * 100));
          if (pct !== lastPercent) {
            lastPercent = pct;
            setState({ progress: pct });
          }
        }
      }
    }
    await new Promise<void>((resolve, reject) => {
      file.end((err?: Error | null) => (err ? reject(err) : resolve()));
    });
    setState({ status: 'installing', progress: 100 });
    onLogMessage?.(`[update] 下载完成：${target}`);

    if (process.platform === 'win32') {
      // NSIS 安装包支持 /S 静默安装；安装前退出自身以释放正在运行的程序文件
      const child = spawn(target, ['/S'], { detached: true, stdio: 'ignore' });
      child.unref();
      notify('Tunwell 正在更新', '安装完成后请重新打开 Tunwell。');
      setTimeout(() => app.quit(), 1200);
    } else {
      // macOS 打开 dmg / Linux 打开 AppImage，由系统完成最后的安装步骤
      const result = await shell.openPath(target);
      if (result) throw new Error(`无法打开安装包：${result}`);
      notify('Tunwell 安装包已就绪', '请在打开的窗口中完成安装，然后重新启动 Tunwell。');
    }
    return state;
  } catch (err: any) {
    setState({ status: 'error', error: `更新失败：${err.message}` });
    onLogMessage?.(`[update] 更新失败：${err.message}`);
    return state;
  }
}

function initUpdater({ onState, onLog }: { onState: (s: UpdateState) => void; onLog: (line: string) => void }) {
  onStateChange = onState;
  onLogMessage = onLog;
  onState(state);
  // 启动后 3 秒检查一次，此后每 24 小时检查一次
  setTimeout(() => { void checkForUpdates(); }, 3000).unref?.();
  setInterval(() => { void checkForUpdates(); }, CHECK_INTERVAL_MS).unref?.();
}

export { initUpdater, checkForUpdates, installUpdate };
