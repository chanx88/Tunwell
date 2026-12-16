'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { app } = require('electron');

const DEFAULTS = {
  proxyPort: 8080,
  protocol: 'http2',
  theme: 'light',
  autoStart: false,
  preventSleep: true,
  routes: [{ path: '/', target: 'http://127.0.0.1:5173', stripPrefix: false }],
};

function configPath() {
  return path.join(app.getPath('userData'), 'config.json');
}

function normalizePath(p) {
  let out = String(p || '').trim();
  if (!out.startsWith('/')) out = '/' + out;
  if (out.length > 1) out = out.replace(/\/+$/, '');
  return out || '/';
}

function normalizeTarget(t) {
  let out = String(t || '').trim();
  if (!/^https?:\/\//i.test(out)) out = 'http://' + out;
  return out.replace(/\/+$/, '');
}

function sanitize(cfg) {
  const rawPort = Number(cfg.proxyPort);
  const proxyPort = Number.isInteger(rawPort) && rawPort >= 1024 && rawPort <= 65535 ? rawPort : DEFAULTS.proxyPort;
  const routes = Array.isArray(cfg.routes)
    ? cfg.routes
        .filter((r) => r && typeof r.path === 'string' && typeof r.target === 'string' && r.target.trim())
        .map((r) => ({
          path: normalizePath(r.path),
          target: normalizeTarget(r.target),
          stripPrefix: !!r.stripPrefix,
        }))
    : [];
  return {
    proxyPort,
    protocol: cfg.protocol === 'quic' ? 'quic' : 'http2',
    theme: cfg.theme === 'dark' ? 'dark' : 'light',
    autoStart: !!cfg.autoStart,
    preventSleep: cfg.preventSleep !== false,
    routes,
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

function loadConfig() {
  migrateLegacyConfig();
  try {
    const raw = JSON.parse(fs.readFileSync(configPath(), 'utf8'));
    return sanitize({ ...DEFAULTS, ...raw });
  } catch {
    return defaultConfig();
  }
}

function saveConfig(cfg) {
  const clean = sanitize(cfg);
  fs.mkdirSync(path.dirname(configPath()), { recursive: true });
  fs.writeFileSync(configPath(), JSON.stringify(clean, null, 2));
  return clean;
}

module.exports = { loadConfig, saveConfig, defaultConfig, sanitize, configPath };
