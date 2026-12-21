'use strict';

/**
 * 飞书群机器人推送：隧道拿到公网地址后，把「手机备份服务器地址」发到用户飞书群。
 *
 * - Webhook 地址含密钥，和 Tunnel Token 一样经系统钥匙串加密保存（credentials.saveSecret），
 *   不明文落盘、不下发渲染层、不打日志
 * - 消息正文构造与 Webhook 校验为纯函数，便于离线单测
 */
import { saveSecret, loadSecret, clearSecret, hasSecret, encryptionAvailable, FEISHU_WEBHOOK_FILE } from './credentials';
import type { TunnelMode, SyncWebhookStatus } from './types';

const FEISHU_WEBHOOK_RE = /^https:\/\/open\.(feishu\.cn|larksuite\.com)\/open-apis\/bot\/v2\/hook\/[A-Za-z0-9_-]+$/;

/** 校验飞书自定义机器人 Webhook 地址；合法返回 null，否则返回错误提示 */
function validateFeishuWebhook(url: string): string | null {
  const value = String(url || '').trim();
  if (!value) return 'Webhook 地址不能为空';
  if (!FEISHU_WEBHOOK_RE.test(value)) {
    return 'Webhook 地址格式不正确，应为 https://open.feishu.cn/open-apis/bot/v2/hook/...（或 open.larksuite.com）';
  }
  return null;
}

function saveFeishuWebhook(url: string): { ok: boolean; encrypted: boolean; error?: string } {
  const invalid = validateFeishuWebhook(url);
  if (invalid) return { ok: false, encrypted: false, error: invalid };
  return saveSecret(FEISHU_WEBHOOK_FILE, String(url).trim(), '飞书 Webhook');
}

function loadFeishuWebhook(): string | null {
  return loadSecret(FEISHU_WEBHOOK_FILE);
}

function clearFeishuWebhook(): void {
  clearSecret(FEISHU_WEBHOOK_FILE);
}

function feishuStatus(): SyncWebhookStatus {
  return { configured: hasSecret(FEISHU_WEBHOOK_FILE), encryptionAvailable: encryptionAvailable() };
}

interface TunnelMessageOptions {
  publicUrl: string;
  lanUrls: string[];
  mode: TunnelMode;
  serverName?: string;
  /** 毫秒时间戳，测试时可固定 */
  now?: number;
}

/** 构造推送到飞书的文本消息 */
function buildTunnelMessage(opts: TunnelMessageOptions): string {
  const t = opts.now ?? Date.now();
  const d = new Date(t);
  const pad = (n: number) => String(n).padStart(2, '0');
  const time = `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
  const lines: string[] = [];
  lines.push(`【Tunwell 手机备份】${opts.mode === 'named' ? '固定域名' : '临时地址'}已更新`);
  if (opts.serverName) lines.push(`电脑：${opts.serverName}`);
  lines.push(`公网地址：${opts.publicUrl}`);
  if (opts.lanUrls.length > 0) {
    lines.push(`局域网地址：${opts.lanUrls[0]}${opts.lanUrls.length > 1 ? ` 等 ${opts.lanUrls.length} 个` : ''}`);
  }
  lines.push('');
  lines.push('在手机 Tunwell App →「连接设置」粘贴公网地址即可备份照片和视频。');
  if (opts.mode !== 'named') {
    lines.push('注意：临时地址每次重启隧道都会变化，收到新消息后请重新粘贴。');
  }
  lines.push(`发送时间：${time}`);
  return lines.join('\n');
}

interface SendResult {
  ok: boolean;
  error?: string;
}

/** 通过飞书自定义机器人 Webhook 发送纯文本消息 */
async function sendFeishuText(webhook: string, text: string): Promise<SendResult> {
  const invalid = validateFeishuWebhook(webhook);
  if (invalid) return { ok: false, error: invalid };
  try {
    const res = await fetch(webhook, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json; charset=utf-8' },
      body: JSON.stringify({ msg_type: 'text', content: { text } }),
      signal: AbortSignal.timeout(10_000),
    });
    const raw = await res.text();
    let json: any = null;
    try {
      json = JSON.parse(raw);
    } catch {
      /* 非 JSON 响应 */
    }
    if (!res.ok) {
      return { ok: false, error: `飞书接口返回 HTTP ${res.status}` };
    }
    if (json && (json.code === 0 || json.StatusCode === 0)) {
      return { ok: true };
    }
    const msg = json?.msg || json?.StatusMessage || raw.slice(0, 120) || '未知错误';
    return { ok: false, error: `飞书返回错误：${msg}` };
  } catch (err) {
    const e = err as Error & { name?: string };
    if (e.name === 'TimeoutError' || e.name === 'AbortError') {
      return { ok: false, error: '请求飞书超时，请检查网络' };
    }
    return { ok: false, error: `请求飞书失败：${e.message}` };
  }
}

export {
  validateFeishuWebhook,
  saveFeishuWebhook,
  loadFeishuWebhook,
  clearFeishuWebhook,
  feishuStatus,
  buildTunnelMessage,
  sendFeishuText,
  FEISHU_WEBHOOK_RE,
};
