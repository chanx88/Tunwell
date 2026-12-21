'use strict';

/**
 * Cloudflare Tunnel Token 安全存储。
 *
 * 设计要点：
 * - token 明文只在主进程内短暂存在，绝不写入 config.json，也绝不下发到渲染层
 * - 优先使用 Electron safeStorage（macOS Keychain / Windows DPAPI / Linux libsecret）加密后落盘
 * - 若系统不支持加密（如部分 Linux 无 keyring），回退为 Base64 混淆并明确标记，
 *   仅保证「不以明文形式出现在文件里」，安全性弱于系统钥匙串，UI 会提示用户
 */
import fs from 'node:fs';
import path from 'node:path';
import { app, safeStorage } from 'electron';
import type { TokenStatus } from './types';

// 加密后的二进制用 base64 存储；明文回退也用 base64，避免特殊字符破坏文件
const PREFIX_ENCRYPTED = 'enc:';
const TOKEN_FILE = 'tunnel-token.dat';
const FEISHU_WEBHOOK_FILE = 'feishu-webhook.dat';
const WECHAT_PUSH_FILE = 'wechat-push.dat';

function tokenPath(): string {
  return path.join(app.getPath('userData'), TOKEN_FILE);
}

function secretPath(file: string): string {
  return path.join(app.getPath('userData'), file);
}

function encryptionAvailable(): boolean {
  try {
    return safeStorage.isEncryptionAvailable();
  } catch {
    return false;
  }
}

/** 通用密钥保存（隧道 Token / 飞书 Webhook 等），返回实际使用的存储方式 */
function saveSecret(file: string, value: string, label = '密钥'): { ok: boolean; encrypted: boolean; error?: string } {
  const v = String(value || '').trim();
  if (!v) return { ok: false, encrypted: false, error: `${label}不能为空` };
  try {
    const p = secretPath(file);
    fs.mkdirSync(path.dirname(p), { recursive: true });
    const canEncrypt = encryptionAvailable();
    if (canEncrypt) {
      const buf = safeStorage.encryptString(v);
      fs.writeFileSync(p, PREFIX_ENCRYPTED + buf.toString('base64'), { mode: 0o600 });
      return { ok: true, encrypted: true };
    }
    // 回退：Base64 混淆（非加密），仍以 0600 权限落盘
    fs.writeFileSync(p, Buffer.from(v, 'utf8').toString('base64'), { mode: 0o600 });
    return { ok: true, encrypted: false };
  } catch (err) {
    return { ok: false, encrypted: false, error: `保存${label}失败: ${err.message}` };
  }
}

/** 读取密钥明文（仅主进程内部使用，绝不经 IPC 下发渲染层） */
function loadSecret(file: string): string | null {
  try {
    const p = secretPath(file);
    if (!fs.existsSync(p)) return null;
    const raw = fs.readFileSync(p, 'utf8').trim();
    if (raw.startsWith(PREFIX_ENCRYPTED)) {
      const buf = Buffer.from(raw.slice(PREFIX_ENCRYPTED.length), 'base64');
      return safeStorage.decryptString(buf);
    }
    return Buffer.from(raw, 'base64').toString('utf8');
  } catch {
    return null;
  }
}

function hasSecret(file: string): boolean {
  try {
    return fs.existsSync(secretPath(file)) && !!loadSecret(file);
  } catch {
    return false;
  }
}

function clearSecret(file: string): void {
  try {
    const p = secretPath(file);
    if (fs.existsSync(p)) fs.unlinkSync(p);
  } catch {
    /* ignore */
  }
}

/** 保存 token，返回实际使用的存储方式 */
function saveToken(token: string): { ok: boolean; encrypted: boolean; error?: string } {
  return saveSecret(TOKEN_FILE, token, 'Token');
}

/** 读取 token 明文（仅主进程内部使用，绝不经 IPC 下发渲染层） */
function loadToken(): string | null {
  return loadSecret(TOKEN_FILE);
}

function hasToken(): boolean {
  return hasSecret(TOKEN_FILE);
}

function clearToken(): void {
  clearSecret(TOKEN_FILE);
}

function tokenStatus(): TokenStatus {
  return { configured: hasToken(), encryptionAvailable: encryptionAvailable() };
}

export {
  saveToken,
  loadToken,
  hasToken,
  clearToken,
  tokenStatus,
  saveSecret,
  loadSecret,
  hasSecret,
  clearSecret,
  encryptionAvailable,
  FEISHU_WEBHOOK_FILE,
  WECHAT_PUSH_FILE,
};
