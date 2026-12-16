'use strict';

import fs from 'node:fs';
import path from 'node:path';
import { spawn, execFileSync, ChildProcess } from 'node:child_process';
import type { Protocol, TunnelMode } from './types';

type CodedError = Error & { code?: string; cancelled?: boolean };

// Quick Tunnel 地址形如 https://<random>.trycloudflare.com，需排除 api.trycloudflare.com
const URL_RE = /https:\/\/(?!api\.)[a-z0-9-]+\.trycloudflare\.com/;
// Named Tunnel 连接成功标志：cloudflared 打印 "Registered tunnel connection"
const NAMED_READY_RE = /Registered tunnel connection/i;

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
 * 启动 cloudflared 隧道
 * - quick 模式：Quick Tunnel，无需账号，返回随机 *.trycloudflare.com 地址
 * - named 模式：使用 Token 连接预创建的固定域名隧道，返回配置的 hostname
 * @returns {Promise<{ url: string, stop: () => void }>}
 */
function startTunnel({ localUrl, protocol = 'http2', mode = 'quick', token = '', hostname = '', timeoutMs = 45000, onLog, onExit }: {
  localUrl: string;
  protocol?: Protocol;
  mode?: TunnelMode;
  token?: string;
  hostname?: string;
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

    const isNamed = mode === 'named';
    if (isNamed && !token) {
      const err: CodedError = new Error('固定域名隧道需要先配置 Token');
      err.code = 'NO_TOKEN';
      reject(err);
      return;
    }

    // named 模式用 `tunnel run --token`，成功标志是 Registered tunnel connection；
    // quick 模式用 `tunnel --url`，成功标志是日志里出现 trycloudflare 地址。
    const args = isNamed
      ? ['tunnel', '--no-autoupdate', 'run', '--token', token]
      : ['tunnel', '--url', localUrl, '--no-autoupdate'];
    if (!isNamed && protocol) args.push('--protocol', protocol);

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
          let publicUrl: string | null = null;
          if (isNamed) {
            if (NAMED_READY_RE.test(line)) {
              // 固定域名由用户配置，cloudflared 日志不含对外 URL
              publicUrl = hostname ? `https://${hostname.replace(/^https?:\/\//, '').replace(/\/+$/, '')}` : '(固定域名隧道已连接)';
            }
          } else {
            const m = line.match(URL_RE);
            if (m) publicUrl = m[0];
          }
          if (publicUrl) {
            settled = true;
            clearTimeout(timer as NodeJS.Timeout);
            resolve({ url: publicUrl, stop });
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
      const err: CodedError = isNamed
        ? new Error(`固定域名隧道连接超时（${Math.round(timeoutMs / 1000)}s），请检查 Token 是否有效、域名是否已在 Cloudflare 后台配置`)
        : new Error(`获取公网地址超时（${Math.round(timeoutMs / 1000)}s）`);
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
        if (isNamed) {
          // named 模式不会触发 Quick Tunnel 的 429，重点提示 token / 权限 / 域名问题
          if (/unauthorized|invalid token|authentication|403/i.test(joined)) {
            msg = '固定域名隧道认证失败：Token 无效或已过期，请在 Cloudflare 后台重新生成 Token 并粘贴到设置中';
            code2 = 'AUTH_FAILED';
          } else {
            msg = `固定域名隧道连接失败 (code=${code}, signal=${signal})，请检查 Token、网络与 Cloudflare 隧道配置`;
            code2 = 'NAMED_EXIT';
          }
        } else if (/\b429\b|Too Many Requests/i.test(joined)) {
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
