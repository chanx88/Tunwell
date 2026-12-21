'use strict';

import fs from 'node:fs';
import path from 'node:path';
import { app } from 'electron';
import { ACCENT_COLORS } from './types';
import type { AppConfig, Route, AccentId } from './types';

const DEFAULTS: AppConfig = {
  proxyPort: 8080,
  protocol: 'http2',
  theme: 'light',
  accent: 'blue',
  autoStart: false,
  preventSleep: true,
  routes: [{ path: '/', target: 'http://127.0.0.1:5173', dir: '', type: 'proxy', stripPrefix: false }],
  tunnelMode: 'quick',
  hostname: '',
  syncEnabled: true,
  syncPort: 9527,
  backupDir: '',
  syncLan: true,
  pushOnTunnelStart: true,
};

function configPath() {
  return path.join(app.getPath('userData'), 'config.json');
}

function normalizePath(p: unknown) {
  let out = String(p || '').trim();
  if (!out.startsWith('/')) out = '/' + out;
  if (out.length > 1) out = out.replace(/\/+$/, '');
  return out || '/';
}

function normalizeTarget(t: unknown) {
  let out = String(t || '').trim();
  if (!/^https?:\/\//i.test(out)) out = 'http://' + out;
  return out.replace(/\/+$/, '');
}

// 固定域名：去掉协议、路径、端口前的空白，只保留 host
function normalizeHostname(h: unknown) {
  let out = String(h || '').trim();
  out = out.replace(/^https?:\/\//i, '').split('/')[0].trim();
  return out;
}

function sanitize(input: Partial<AppConfig> | null | undefined): AppConfig {
  const cfg = input ?? {};
  const rawPort = Number(cfg.proxyPort);
  const proxyPort = Number.isInteger(rawPort) && rawPort >= 1024 && rawPort <= 65535 ? rawPort : DEFAULTS.proxyPort;
  const routes: Route[] = Array.isArray(cfg.routes)
    ? cfg.routes
        .filter((r): r is Route => {
          // 仅以路径前缀作为路由标识：允许 target/dir 暂空，避免手动编辑清空时路由被自动保存删掉；
          // 空 target/dir 的路由会在启动时由 validateConfig 拦截，运行时由 proxy 跳过。
          return !!r && typeof r.path === 'string' && !!r.path.trim();
        })
        .map((r) => {
          const type = r.type === 'static' ? 'static' : 'proxy';
          return {
            path: normalizePath(r.path),
            target: type === 'static' ? '' : normalizeTarget(r.target),
            dir: type === 'static' ? path.resolve(String(r.dir).trim()) : '',
            type,
            stripPrefix: !!r.stripPrefix,
            enabled: r.enabled !== false,
          };
        })
    : [];
  const rawSyncPort = Number(cfg.syncPort);
  const syncPort = Number.isInteger(rawSyncPort) && rawSyncPort >= 1024 && rawSyncPort <= 65535 ? rawSyncPort : DEFAULTS.syncPort;
  const rawBackupDir = String(cfg.backupDir ?? '').trim();
  return {
    proxyPort,
    protocol: cfg.protocol === 'quic' ? 'quic' : 'http2',
    theme: cfg.theme === 'dark' ? 'dark' : 'light',
    accent: (ACCENT_COLORS.some((a) => a.id === cfg.accent) ? cfg.accent : 'blue') as AccentId,
    autoStart: !!cfg.autoStart,
    preventSleep: cfg.preventSleep !== false,
    routes,
    tunnelMode: cfg.tunnelMode === 'named' ? 'named' : 'quick',
    hostname: cfg.tunnelMode === 'named' ? normalizeHostname(cfg.hostname) : '',
    syncEnabled: cfg.syncEnabled !== false,
    syncPort,
    // 只接受绝对路径；空串或非法值回退为空（运行时使用默认目录）
    backupDir: rawBackupDir && path.isAbsolute(rawBackupDir) ? path.resolve(rawBackupDir) : '',
    syncLan: cfg.syncLan !== false,
    pushOnTunnelStart: cfg.pushOnTunnelStart !== false,
  };
}

function defaultConfig() {
  return sanitize({ ...DEFAULTS, routes: DEFAULTS.routes.map((r) => ({ ...r })) });
}

// 旧版本应用名（改名前的目录），用于首次启动时自动迁移配置
const LEGACY_APP_DIR = 'Home Tunnel';

function legacyConfigPath() {
  try {
    return path.join(app.getPath('appData'), LEGACY_APP_DIR, 'config.json');
  } catch {
    return null;
  }
}

function migrateLegacyConfig() {
  const current = configPath();
  if (fs.existsSync(current)) return;
  const legacy = legacyConfigPath();
  if (!legacy || !fs.existsSync(legacy)) return;
  try {
    fs.mkdirSync(path.dirname(current), { recursive: true });
    fs.copyFileSync(legacy, current);
  } catch {
    /* 迁移失败不阻塞启动，回退默认配置 */
  }
}

function loadConfig(): AppConfig {
  migrateLegacyConfig();
  try {
    const raw = JSON.parse(fs.readFileSync(configPath(), 'utf8')) as Partial<AppConfig>;
    return sanitize({ ...DEFAULTS, ...raw });
  } catch {
    return defaultConfig();
  }
}

function saveConfig(cfg: Partial<AppConfig> | null | undefined): AppConfig {
  const clean = sanitize(cfg);
  fs.mkdirSync(path.dirname(configPath()), { recursive: true });
  fs.writeFileSync(configPath(), JSON.stringify(clean, null, 2));
  return clean;
}

export { loadConfig, saveConfig, defaultConfig, sanitize, configPath };
