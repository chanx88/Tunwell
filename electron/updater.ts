'use strict';

/**
 * GitHub Releases 每日检查 + 一键下载安装。
 * 仅在用户点击后下载/运行安装包，绝不在后台静默更新。
 * 下载支持：真实进度（用 GitHub API 的 asset.size 作为权威总大小，不依赖易丢失的 content-length）、
 * 暂停 / 继续（HTTP Range 断点续传）、取消（清理临时文件）。
 */
import fs from 'node:fs';
import path from 'node:path';
import { once } from 'node:events';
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
  downloadSize: 0,
  downloadedBytes: 0,
};
let onStateChange: ((s: UpdateState) => void) | null = null;
let onLogMessage: ((line: string) => void) | null = null;

// 当前下载会话：控制暂停/取消，并保存断点续传所需的进度与路径
type DownloadControl = { abort: AbortController; paused: boolean; cancelled: boolean };
let activeDownload: DownloadControl | null = null;
let downloadProgress = { bytes: 0, total: 0, target: '', url: '' };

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

function safeUnlink(p: string) {
  try {
    if (fs.existsSync(p)) fs.unlinkSync(p);
  } catch {
    /* ignore */
  }
}

async function checkForUpdates(): Promise<UpdateState> {
  if (state.status === 'checking' || state.status === 'downloading' || state.status === 'paused' || state.status === 'installing') return state;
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
      setState({ status: 'up-to-date', version: latest || null, notes: null, downloadUrl: null, downloadSize: 0, downloadedBytes: 0 });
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
      downloadSize: Number(asset.size) || 0,
      downloadedBytes: 0,
      progress: 0,
      error: null,
    });
    onLogMessage?.(`[update] 发现新版本 ${latest}，当前版本 ${current}`);
    notify('Tunwell 有新版本', `发现 ${latest}，点击界面顶部的「立即更新」即可下载安装。`);
  } catch (err: any) {
    setState({ status: 'error', error: `检查更新失败：${err.message}` });
    onLogMessage?.(`[update] 检查失败：${err.message}`);
  }
  return state;
}

/** 执行下载（可被 pause/cancel 中断；从 downloadProgress.bytes 断点续传） */
async function runDownload(): Promise<UpdateState> {
  const { url, target } = downloadProgress;
  if (!url || !state.downloadUrl || url !== state.downloadUrl) {
    setState({ status: 'error', error: '没有可下载的安装包，请重新检查更新' });
    return state;
  }

  const control: DownloadControl = { abort: new AbortController(), paused: false, cancelled: false };
  activeDownload = control;

  // 断点续传：已有字节数 > 0 且临时文件存在时，用 Range 请求追加写入
  const startByte = downloadProgress.bytes;
  const resume = startByte > 0 && fs.existsSync(target);
  const headers: Record<string, string> = { 'User-Agent': 'Tunwell-updater' };
  if (resume) headers['Range'] = `bytes=${startByte}-`;
  if (!resume) downloadProgress.bytes = 0;

  setState({ status: 'downloading', error: null });
  onLogMessage?.(`[update] ${resume ? '继续下载' : '开始下载'} ${path.basename(target)}${resume ? `（从第 ${startByte} 字节续传）` : ''}…`);

  let file: fs.WriteStream | null = null;
  try {
    const res = await fetch(url, { headers, signal: control.abort.signal, redirect: 'follow' });
    // 206 = 服务端接受 Range（续传）；200 = 忽略 Range，需从头重写
    if (!res.ok && res.status !== 206) throw new Error(`下载失败：HTTP ${res.status}`);
    const acceptedRange = resume && res.status === 206;
    if (!acceptedRange) {
      downloadProgress.bytes = 0;
      downloadProgress.total = 0;
    }
    if (!res.body) throw new Error('下载响应没有内容');

    const dir = path.dirname(target);
    fs.mkdirSync(dir, { recursive: true });
    file = fs.createWriteStream(target, { flags: acceptedRange ? 'a' : 'w' });

    // 权威总大小优先用 GitHub API 的 asset.size；其次响应 content-length（加上已续传字节）
    const contentLength = Number(res.headers.get('content-length') || 0);
    const total = state.downloadSize > 0
      ? state.downloadSize
      : (contentLength > 0 ? contentLength + downloadProgress.bytes : 0);
    downloadProgress.total = total;

    const reader = res.body.getReader();
    let lastPercent = -1;
    let lastLogPercent = -1;
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        if (control.paused || control.cancelled) break;
        if (value && value.length) {
          const buf = Buffer.from(value);
          // 处理写盘背压，避免大文件下载内存堆积
          if (!file.write(buf)) await once(file, 'drain');
          downloadProgress.bytes += buf.length;
          const pct = total > 0 ? Math.min(100, Math.round((downloadProgress.bytes / total) * 100)) : 0;
          if (pct !== lastPercent) {
            lastPercent = pct;
            setState({ progress: pct, downloadedBytes: downloadProgress.bytes, downloadSize: total });
          }
          // 每 10% 记一条日志，便于排障
          if (pct >= 0 && Math.floor(pct / 10) > Math.floor(lastLogPercent / 10)) {
            lastLogPercent = pct;
            onLogMessage?.(`[update] 已下载 ${pct}%`);
          }
        }
      }
    } finally {
      reader.releaseLock();
    }

    await new Promise<void>((resolve, reject) => {
      file!.end((err?: Error | null) => (err ? reject(err) : resolve()));
    });
    file = null;

    // 用户中途暂停/取消：不进入安装流程
    if (control.paused) {
      setState({ status: 'paused', progress: lastPercent, downloadedBytes: downloadProgress.bytes, downloadSize: total });
      return state;
    }
    if (control.cancelled) {
      safeUnlink(target);
      downloadProgress = { bytes: 0, total: 0, target: '', url: '' };
      setState({ status: 'available', progress: 0, downloadedBytes: 0 });
      return state;
    }

    // 完整性校验：有权威大小时，字节数应基本吻合（允许极小误差）
    if (total > 0 && downloadProgress.bytes < total * 0.98) {
      throw new Error(`下载不完整（${downloadProgress.bytes}/${total} 字节），请重试`);
    }

    setState({ status: 'installing', progress: 100, downloadedBytes: downloadProgress.bytes, downloadSize: total });
    onLogMessage?.(`[update] 下载完成：${target}`);
    await launchInstaller(target);
    return state;
  } catch (err: any) {
    if (file) {
      try { file.destroy(); } catch { /* ignore */ }
    }
    if (control.cancelled) {
      safeUnlink(target);
      downloadProgress = { bytes: 0, total: 0, target: '', url: '' };
      setState({ status: 'available', progress: 0, downloadedBytes: 0 });
      onLogMessage?.('[update] 已取消下载');
    } else if (control.paused) {
      setState({ status: 'paused', downloadedBytes: downloadProgress.bytes });
      onLogMessage?.('[update] 下载已暂停');
    } else {
      const name = err?.name || '';
      const msg = name === 'AbortError' ? '下载已中断，请重试' : (err?.message || String(err));
      setState({ status: 'error', error: `更新失败：${msg}` });
      onLogMessage?.(`[update] 更新失败：${msg}`);
    }
    return state;
  } finally {
    if (activeDownload === control) activeDownload = null;
  }
}

/** 下载完成后执行安装（Windows 静默安装；macOS 打开 dmg；Linux 打开 AppImage） */
async function launchInstaller(target: string): Promise<void> {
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
}

async function installUpdate(): Promise<UpdateState> {
  if (!state.downloadUrl) {
    setState({ status: 'error', error: '没有可下载的安装包，请重新检查更新' });
    return state;
  }
  // 暂停状态下点「继续」等于从断点恢复
  if (state.status === 'paused') return runDownload();
  if (state.status === 'downloading' || state.status === 'installing') return state;

  // 全新下载：初始化进度与临时文件路径（用 .part 后缀，避免半截文件被误认为安装包）
  const fileName = decodeURIComponent(state.downloadUrl.split('/').pop() || 'Tunwell-installer');
  const target = path.join(app.getPath('downloads'), `${fileName}.part`);
  safeUnlink(target);
  downloadProgress = { bytes: 0, total: state.downloadSize || 0, target, url: state.downloadUrl };
  return runDownload();
}

/** 暂停下载：中断当前请求，保留已下载字节与临时文件 */
function pauseUpdate(): UpdateState {
  if (state.status !== 'downloading' || !activeDownload) return state;
  activeDownload.paused = true;
  try { activeDownload.abort.abort(); } catch { /* ignore */ }
  setState({ status: 'paused' });
  onLogMessage?.('[update] 正在暂停下载…');
  return state;
}

/** 继续下载：从断点用 Range 续传 */
async function resumeUpdate(): Promise<UpdateState> {
  if (state.status !== 'paused') return state;
  return runDownload();
}

/** 取消下载：中断请求并删除临时文件，回到可下载状态 */
function cancelUpdate(): UpdateState {
  if (state.status !== 'downloading' && state.status !== 'paused') return state;
  if (activeDownload) {
    activeDownload.cancelled = true;
    try { activeDownload.abort.abort(); } catch { /* ignore */ }
  }
  // 暂停态没有在途请求，直接清理
  if (state.status === 'paused') {
    safeUnlink(downloadProgress.target);
    downloadProgress = { bytes: 0, total: 0, target: '', url: '' };
  }
  setState({ status: 'available', progress: 0, downloadedBytes: 0, error: null });
  onLogMessage?.('[update] 已取消下载');
  return state;
}

function initUpdater({ onState, onLog }: { onState: (s: UpdateState) => void; onLog: (line: string) => void }) {
  onStateChange = onState;
  onLogMessage = onLog;
  onState(state);
  // 启动后 3 秒检查一次，此后每 24 小时检查一次
  setTimeout(() => { void checkForUpdates(); }, 3000).unref?.();
  setInterval(() => { void checkForUpdates(); }, CHECK_INTERVAL_MS).unref?.();
}

export { initUpdater, checkForUpdates, installUpdate, pauseUpdate, resumeUpdate, cancelUpdate };
