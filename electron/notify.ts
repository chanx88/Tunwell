'use strict';

/**
 * 地址推送：隧道拿到公网地址后，把「手机备份服务器地址」发到用户飞书群 / 个人微信。
 *
 * - 飞书：自定义群机器人 Webhook
 * - 微信（个人微信）：支持 PushPlus（推荐，单个 token）与 Server酱（Turbo / Server酱³，SendKey），
 *   粘贴 Token / SendKey（或对应 API 地址）即可，按格式自动识别
 * - Webhook / Token 含密钥，和 Tunnel Token 一样经系统钥匙串加密保存（credentials.saveSecret），
 *   不明文落盘、不下发渲染层、不打日志
 * - 消息正文构造、校验、请求构造与响应解析为纯函数，便于离线单测
 */
import { saveSecret, loadSecret, clearSecret, hasSecret, encryptionAvailable, FEISHU_WEBHOOK_FILE, WECHAT_PUSH_FILE } from './credentials';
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
  lines.push('在手机 Tunwell App →「设置」粘贴公网地址即可备份照片和视频。');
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

/* ---------------- 微信推送（个人微信：PushPlus / Server酱） ---------------- */

/** 从粘贴内容中提取 Token / SendKey（支持直接粘贴完整的 API 地址） */
function normalizeWechatPushToken(input: string): string {
  let value = String(input || '').trim();
  if (!value) return '';
  // 去掉可能带上的引号/尖括号
  value = value.replace(/^["'<]+|["'>]+$/g, '').trim();
  if (!/^https?:\/\//i.test(value)) return value;
  try {
    const u = new URL(value);
    const host = u.hostname.toLowerCase();
    const segs = u.pathname.split('/').filter(Boolean);
    // PushPlus: https://www.pushplus.plus/send/<token>
    if ((host === 'www.pushplus.plus' || host === 'pushplus.plus') && segs[0] === 'send' && segs[1]) {
      return segs[1];
    }
    // Server酱 Turbo: https://sctapi.ftqq.com/<sendkey>.send
    if (host === 'sctapi.ftqq.com' && segs[0]) {
      return segs[0].replace(/\.send$/i, '');
    }
    // Server酱³: https://<uid>.push.ft07.com/send/<sendkey>.send
    if (/^\d+\.push\.ft07\.com$/.test(host) && segs[0] === 'send' && segs[1]) {
      return segs[1].replace(/\.send$/i, '');
    }
  } catch {
    /* 不是合法 URL 时按原始文本处理 */
  }
  return value;
}

/** 校验微信推送 Token / SendKey；合法返回 null，否则返回错误提示 */
function validateWechatPushToken(input: string): string | null {
  const token = normalizeWechatPushToken(input);
  if (!token) return 'Token / SendKey 不能为空';
  if (/\s/.test(token)) return 'Token / SendKey 不能包含空格或换行';
  if (/^sct/i.test(token)) {
    // Server酱 Turbo: SCT 开头；Server酱³: sctp{uid}t...
    if (!/^sct[a-z0-9]{8,}$/i.test(token)) {
      return 'Server酱 SendKey 格式不正确，应为 SCT 开头或 sctp{uid}t... 形式';
    }
    if (/^sctp/i.test(token) && !/^sctp\d+t/i.test(token)) {
      return 'Server酱³ SendKey 格式不正确，应包含 sctp{uid}t...';
    }
    return null;
  }
  if (!/^[A-Za-z0-9_-]{16,96}$/.test(token)) {
    return '格式不正确：请粘贴 PushPlus Token（32 位字母数字）或 Server酱 SendKey（SCT… / sctp…）';
  }
  return null;
}

function saveWechatPush(input: string): { ok: boolean; encrypted: boolean; error?: string } {
  const token = normalizeWechatPushToken(input);
  const invalid = validateWechatPushToken(token);
  if (invalid) return { ok: false, encrypted: false, error: invalid };
  return saveSecret(WECHAT_PUSH_FILE, token, '微信推送 Token');
}

function loadWechatPush(): string | null {
  return loadSecret(WECHAT_PUSH_FILE);
}

function clearWechatPush(): void {
  clearSecret(WECHAT_PUSH_FILE);
}

function wechatPushStatus(): SyncWebhookStatus {
  return { configured: hasSecret(WECHAT_PUSH_FILE), encryptionAvailable: encryptionAvailable() };
}

interface WechatPushRequest {
  url: string;
  method: 'POST';
  headers: Record<string, string>;
  body: string;
  provider: 'pushplus' | 'serverchan';
}

/** 构造微信推送请求（纯函数，便于单测）：PushPlus 或 Server酱（Turbo / Server酱³） */
function buildWechatPushRequest(
  input: string,
  title: string,
  text: string
): { ok: true; request: WechatPushRequest } | { ok: false; error: string } {
  const token = normalizeWechatPushToken(input);
  const invalid = validateWechatPushToken(token);
  if (invalid) return { ok: false, error: invalid };

  if (/^sct/i.test(token)) {
    const m = /^sctp(\d+)t/i.exec(token);
    const url = m
      ? `https://${m[1]}.push.ft07.com/send/${encodeURIComponent(token)}.send`
      : `https://sctapi.ftqq.com/${encodeURIComponent(token)}.send`;
    return {
      ok: true,
      request: {
        url,
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded; charset=utf-8' },
        body: new URLSearchParams({ title, desp: text }).toString(),
        provider: 'serverchan',
      },
    };
  }
  return {
    ok: true,
    request: {
      url: 'https://www.pushplus.plus/send',
      method: 'POST',
      headers: { 'Content-Type': 'application/json; charset=utf-8' },
      body: JSON.stringify({ token, title, content: text, template: 'txt' }),
      provider: 'pushplus',
    },
  };
}

/** 解析 PushPlus 响应（纯函数）：HTTP 200 且 code=200 视为已受理 */
function parsePushPlusResponse(status: number, raw: string): SendResult {
  let json: any = null;
  try {
    json = JSON.parse(raw);
  } catch {
    /* 非 JSON 响应 */
  }
  if (status < 200 || status >= 300) return { ok: false, error: `PushPlus 接口返回 HTTP ${status}` };
  if (json && json.code === 200) return { ok: true };
  const detail = typeof json?.data === 'string' && json.data ? `（${json.data}）` : '';
  const msg = json?.msg || raw.slice(0, 120) || '未知错误';
  return { ok: false, error: `PushPlus 返回错误：${msg}${detail}` };
}

/** 解析 Server酱响应（纯函数）：HTTP 200 且 code=0（或 data.errno=0）视为成功 */
function parseServerChanResponse(status: number, raw: string): SendResult {
  let json: any = null;
  try {
    json = JSON.parse(raw);
  } catch {
    /* 非 JSON 响应 */
  }
  if (status < 200 || status >= 300) return { ok: false, error: `Server酱接口返回 HTTP ${status}` };
  if (json && (json.code === 0 || json.data?.errno === 0)) return { ok: true };
  const msg = json?.message || json?.data?.error || raw.slice(0, 120) || '未知错误';
  return { ok: false, error: `Server酱返回错误：${msg}` };
}

/** 通过微信推送（PushPlus / Server酱）发送纯文本消息到个人微信 */
async function sendWechatPush(input: string, title: string, text: string): Promise<SendResult> {
  const built = buildWechatPushRequest(input, title, text);
  if (!built.ok) return { ok: false, error: built.error };
  const { request } = built;
  const label = request.provider === 'pushplus' ? 'PushPlus' : 'Server酱';
  try {
    const res = await fetch(request.url, {
      method: request.method,
      headers: request.headers,
      body: request.body,
      signal: AbortSignal.timeout(10_000),
    });
    const raw = await res.text();
    return request.provider === 'pushplus'
      ? parsePushPlusResponse(res.status, raw)
      : parseServerChanResponse(res.status, raw);
  } catch (err) {
    const e = err as Error & { name?: string };
    if (e.name === 'TimeoutError' || e.name === 'AbortError') {
      return { ok: false, error: `请求${label}超时，请检查网络` };
    }
    return { ok: false, error: `请求${label}失败：${e.message}` };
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
  normalizeWechatPushToken,
  validateWechatPushToken,
  saveWechatPush,
  loadWechatPush,
  clearWechatPush,
  wechatPushStatus,
  buildWechatPushRequest,
  parsePushPlusResponse,
  parseServerChanResponse,
  sendWechatPush,
};
