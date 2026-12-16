'use strict';

import fs from 'node:fs';
import path from 'node:path';
import { spawn, execFileSync, ChildProcess } from 'node:child_process';
import type { Protocol } from './types';

type CodedError = Error & { code?: string; cancelled?: boolean };

// Quick Tunnel 地址形如 https://<random>.trycloudflare.com，需排除 api.trycloudflare.com
const URL_RE = /https:\/\/(?!api\.)[a-z0-9-]+\.trycloudflare\.com/;

// 记录所有存活的 cloudflared 子进程，防止失败/超时路径残留孤儿进程
const activeChildren = new Set<ChildProcess>();

function killAllTunnels() {
  for (const child of activeChildren) {
    try {
      child.kill('SIGTERM');
    } catch {
      /* ignore */
    }
  }
  activeChildren.clear();
}

/**
 * 资源根目录：打包后是 process.resourcesPath（extraResources 所在位置），开发时是项目 resources/
 */
function resourceRoot() {
  try {
    const electron = require('electron');
    if (electron && electron.app && electron.app.isPackaged) return process.resourcesPath;
  } catch {
    /* 纯 Node 环境（如冒烟测试） */
  }
  return path.join(__dirname, '..', 'resources');
}

function binaryName() {
  return process.platform === 'win32' ? 'cloudflared.exe' : 'cloudflared';
}

function bundledBinary() {
  const root = resourceRoot();
  const name = binaryName();
  const candidates = [
    path.join(root, 'bin', `${process.platform}-${process.arch}`, name),
    path.join(root, 'bin', name),
  ];
  return candidates.find((p) => fs.existsSync(p)) || null;
}

function resolveBinary() {
  const bundled = bundledBinary();
  if (bundled) return bundled;
  // 回退到系统 PATH
  try {
    const cmd = process.platform === 'win32' ? 'where' : '/usr/bin/which';
    const out = execFileSync(cmd, ['cloudflared'], { encoding: 'utf8', timeout: 5000 }).trim();
    const first = out.split(/\r?\n/)[0];
    if (first && fs.existsSync(first)) return first;
  } catch {
    /* not in PATH */
  }
  return null;
}

/**
 * 启动 cloudflared Quick Tunnel
 * @param {{ localUrl: string, protocol?: string, timeoutMs?: number, onLog?: Function, onExit?: Function }} opts
 * @returns {Promise<{ url: string, stop: () => void }>}
 */
function startTunnel({ localUrl, protocol = 'http2', timeoutMs = 45000, onLog, onExit }: {
  localUrl: string;
  protocol?: Protocol;
  timeoutMs?: number;
  onLog?: (line: string) => void;
  onExit?: (code: number | null, signal: NodeJS.Signals | null) => void;
}): Promise<{ url: string; stop: () => void }> {
  return new Promise((resolve, reject) => {
    const bin = resolveBinary();
    if (!bin) {
      reject(new Error('未找到 cloudflared，请先运行 npm run setup'));
      return;
    }

    const args = ['tunnel', '--url', localUrl, '--no-autoupdate'];
    if (protocol) args.push('--protocol', protocol);

    let child: ChildProcess;
    try {
      child = spawn(bin, args, { stdio: ['ignore', 'pipe', 'pipe'] });
    } catch (err) {
      reject(new Error(`cloudflared 启动失败: ${err.message}`));
      return;
    }
    activeChildren.add(child);
    child.on('exit', () => activeChildren.delete(child));

    let settled = false;
    let stopped = false;
    let timer: NodeJS.Timeout | null = null;
    const tail: string[] = [];

    const handleChunk = (chunk: Buffer | string) => {
      for (const raw of String(chunk).split(/\r?\n/)) {
        const line = raw.trimEnd();
        if (!line.trim()) continue;
        tail.push(line);
        if (tail.length > 40) tail.shift();
        onLog?.(line);
        if (!settled) {
          const m = line.match(URL_RE);
          if (m) {
            settled = true;
            clearTimeout(timer as NodeJS.Timeout);
            resolve({ url: m[0], stop });
          }
        }
      }
    };

    timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      try {
        child.kill('SIGKILL');
      } catch {
        /* ignore */
      }
      const err: CodedError = new Error(`获取公网地址超时（${Math.round(timeoutMs / 1000)}s）`);
      err.code = 'TIMEOUT';
      reject(err);
    }, timeoutMs);

    child.stdout?.on('data', handleChunk);
    child.stderr?.on('data', handleChunk);

    child.on('error', (err) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      reject(new Error(`cloudflared 启动失败: ${err.message}`));
    });

    child.on('exit', (code, signal) => {
      clearTimeout(timer);
      if (!settled) {
        settled = true;
        const joined = tail.join('\n');
        let msg = `cloudflared 提前退出 (code=${code}, signal=${signal})`;
        let code2 = 'EXIT';
        if (/\b429\b|Too Many Requests/i.test(joined)) {
          msg = 'Cloudflare 临时限流（HTTP 429）：当前公网出口 IP 申请免费隧道过于频繁，请等待 1~2 分钟后重试；若持续出现，请检查是否开启了 VPN/代理/加速器，或更换网络';
          code2 = 'RATE_LIMITED';
        } else if (/failed to request quick Tunnel|Tunnelstore/i.test(joined)) {
          msg = '向 Cloudflare 申请临时隧道失败，请检查网络后重试';
          code2 = 'TUNNELSTORE';
        }
        const err: CodedError = new Error(msg);
        err.code = code2;
        reject(err);
        return;
      }
      if (!stopped) onExit?.(code, signal);
    });

    function stop() {
      if (stopped) return;
      stopped = true;
      try {
        child.kill('SIGTERM');
      } catch {
        /* ignore */
      }
      const killer = setTimeout(() => {
        try {
          child.kill('SIGKILL');
        } catch {
          /* ignore */
        }
      }, 2000);
      killer.unref?.();
    }
  });
}

export { startTunnel, resolveBinary, killAllTunnels, resourceRoot };
