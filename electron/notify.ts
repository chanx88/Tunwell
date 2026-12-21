'use strict';

/**
 * 地址推送：隧道拿到公网地址后，把「手机备份服务器地址」发到用户飞书群 / 个人微信。
 *
 * - 飞书：自定义群机器人 Webhook
 * - 微信（个人微信）：微信公众号模板消息（可用免费的公众平台测试号）。
 *   配置 AppID / AppSecret / OpenID / 模板 ID 一次即可长期使用：
 *   桌面端自动换取并缓存 access_token（过期前自动续期），不需要每天登录任何第三方推送网站
 * - Webhook / AppSecret 等含密钥，和 Tunnel Token 一样经系统钥匙串加密保存（credentials.saveSecret），
 *   不明文落盘、不下发渲染层、不打日志
 * - 消息正文构造、校验、请求构造与响应解析为纯函数，便于离线单测
 */
import { saveSecret, loadSecret, clearSecret, hasSecret, encryptionAvailable, FEISHU_WEBHOOK_FILE, WECHAT_PUSH_FILE } from './credentials';
import type { TunnelMode, SyncWebhookStatus, WechatPushConfig } from './types';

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

function formatTime(now?: number): string {
  const t = now ?? Date.now();
  const d = new Date(t);
  const pad = (n: number) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

/** 构造推送到飞书的文本消息 */
function buildTunnelMessage(opts: TunnelMessageOptions): string {
  const time = formatTime(opts.now);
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

/* ---------------- 微信推送（个人微信：微信公众号模板消息） ---------------- */

const WECHAT_API_BASE = 'https://api.weixin.qq.com';

/** 模板消息字段（与界面说明里的模板内容一一对应） */
interface WechatTemplateData {
  first: { value: string };
  keyword1: { value: string };
  keyword2: { value: string };
  keyword3: { value: string };
  remark: { value: string };
}

interface WechatPushRequest {
  url: string;
  method: 'POST';
  headers: Record<string, string>;
  body: string;
}

interface FetchLikeResponse {
  status: number;
  text(): Promise<string>;
}
type FetchLike = (
  url: string,
  init?: { method?: string; headers?: Record<string, string>; body?: string; signal?: AbortSignal }
) => Promise<FetchLikeResponse>;

const defaultFetch: FetchLike = (url, init) => fetch(url, init);

function normalizeWechatPushConfig(input: Partial<WechatPushConfig> | null | undefined): WechatPushConfig {
  const clean = (v: unknown) => String(v ?? '').trim();
  return {
    appId: clean(input?.appId),
    appSecret: clean(input?.appSecret),
    openId: clean(input?.openId),
    templateId: clean(input?.templateId),
  };
}

/** 校验微信模板消息配置；合法返回 null，否则返回错误提示 */
function validateWechatPushConfig(input: Partial<WechatPushConfig> | null | undefined): string | null {
  const cfg = normalizeWechatPushConfig(input);
  if (!cfg.appId) return 'AppID 不能为空';
  if (!/^wx[0-9a-zA-Z]{8,}$/.test(cfg.appId)) return 'AppID 格式不正确，应以 wx 开头（在微信公众平台测试号页面获取）';
  if (!cfg.appSecret) return 'AppSecret 不能为空';
  if (!/^[0-9a-zA-Z_-]{16,64}$/.test(cfg.appSecret)) return 'AppSecret 格式不正确（应为 32 位字母数字）';
  if (!cfg.openId) return 'OpenID 不能为空（用微信扫码关注测试号后，在「用户列表」获取）';
  if (!/^[0-9A-Za-z_-]{16,64}$/.test(cfg.openId)) return 'OpenID 格式不正确（应为以 o 开头的一串字母数字）';
  if (!cfg.templateId) return '模板 ID 不能为空（在测试号页面「模板消息接口 → 新增测试模板」后获取）';
  if (!/^[0-9A-Za-z_-]{8,128}$/.test(cfg.templateId)) return '模板 ID 格式不正确';
  return null;
}

function saveWechatPush(input: Partial<WechatPushConfig> | null | undefined): { ok: boolean; encrypted: boolean; error?: string } {
  const invalid = validateWechatPushConfig(input);
  if (invalid) return { ok: false, encrypted: false, error: invalid };
  const cfg = normalizeWechatPushConfig(input);
  return saveSecret(WECHAT_PUSH_FILE, JSON.stringify(cfg), '微信推送配置');
}

function loadWechatPush(): WechatPushConfig | null {
  const raw = loadSecret(WECHAT_PUSH_FILE);
  if (!raw) return null;
  try {
    const parsed = JSON.parse(raw) as Partial<WechatPushConfig>;
    if (validateWechatPushConfig(parsed) !== null) return null;
    return normalizeWechatPushConfig(parsed);
  } catch {
    return null;
  }
}

function clearWechatPush(): void {
  clearSecret(WECHAT_PUSH_FILE);
  resetWechatTokenCache();
}

function wechatPushStatus(): SyncWebhookStatus {
  return { configured: !!loadWechatPush(), encryptionAvailable: encryptionAvailable() };
}

/** 常见微信错误码的中文提示 */
function wechatErrorHint(errcode: unknown): string {
  switch (Number(errcode)) {
    case 40001:
    case 40014:
    case 42001:
      return 'access_token 无效或已过期';
    case 40013:
      return 'AppID 无效，请检查是否填错';
    case 40125:
      return 'AppSecret 无效，请重新复制测试号的 appsecret';
    case 40003:
      return 'OpenID 无效，请用微信扫码关注测试号后重新复制 openid';
    case 43004:
      return '该微信用户尚未关注公众号/测试号，请先用微信扫码关注';
    case 40037:
      return '模板 ID 无效，请重新添加测试模板并复制模板 ID';
    case 47003:
      return '模板参数不匹配，请确认模板内容与说明中的格式一致';
    default:
      return '';
  }
}

/** 解析换取 access_token 的响应（纯函数） */
function parseWechatTokenResponse(
  status: number,
  raw: string
): { ok: true; token: string; expiresIn: number } | { ok: false; error: string } {
  let json: any = null;
  try {
    json = JSON.parse(raw);
  } catch {
    /* 非 JSON 响应 */
  }
  if (status < 200 || status >= 300) return { ok: false, error: `微信接口返回 HTTP ${status}` };
  if (json && typeof json.access_token === 'string' && json.access_token) {
    const expiresIn = Number(json.expires_in) > 0 ? Number(json.expires_in) : 7200;
    return { ok: true, token: json.access_token, expiresIn };
  }
  const errcode = json?.errcode;
  const errmsg = json?.errmsg || raw.slice(0, 120) || '未知错误';
  const hint = wechatErrorHint(errcode);
  return { ok: false, error: `获取微信 access_token 失败（${errcode ?? 'HTTP'}）：${errmsg}${hint ? `（${hint}）` : ''}` };
}

/** 构造模板消息的 data（纯函数）：first / keyword1 公网地址 / keyword2 局域网地址 / keyword3 时间 / remark */
function buildWechatTemplateData(opts: TunnelMessageOptions): WechatTemplateData {
  const first = `【Tunwell 手机备份】${opts.mode === 'named' ? '固定域名' : '临时地址'}已更新`;
  const lan =
    opts.lanUrls.length > 0
      ? `${opts.lanUrls[0]}${opts.lanUrls.length > 1 ? ` 等 ${opts.lanUrls.length} 个` : ''}`
      : '未开启';
  const remark =
    opts.mode === 'named'
      ? '在手机 Tunwell App →「设置」粘贴公网地址即可备份照片和视频。'
      : '在手机 Tunwell App →「设置」粘贴公网地址即可备份照片和视频。临时地址每次重启隧道都会变化，收到新消息后请重新粘贴。';
  return {
    first: { value: first },
    keyword1: { value: opts.publicUrl },
    keyword2: { value: lan },
    keyword3: { value: formatTime(opts.now) },
    remark: { value: remark },
  };
}

/** 构造模板消息发送请求（纯函数） */
function buildWechatTemplateRequest(
  cfg: WechatPushConfig,
  accessToken: string,
  data: WechatTemplateData
): WechatPushRequest {
  return {
    url: `${WECHAT_API_BASE}/cgi-bin/message/template/send?access_token=${encodeURIComponent(accessToken)}`,
    method: 'POST',
    headers: { 'Content-Type': 'application/json; charset=utf-8' },
    body: JSON.stringify({ touser: cfg.openId, template_id: cfg.templateId, data }),
  };
}

/** 解析模板消息发送响应（纯函数）：errcode=0 成功；token 失效时 retryable=true */
function parseWechatTemplateSendResponse(
  status: number,
  raw: string
): { ok: boolean; error?: string; retryable?: boolean } {
  let json: any = null;
  try {
    json = JSON.parse(raw);
  } catch {
    /* 非 JSON 响应 */
  }
  if (status < 200 || status >= 300) return { ok: false, error: `微信接口返回 HTTP ${status}` };
  if (json && Number(json.errcode) === 0) return { ok: true };
  const errcode = json?.errcode;
  const errmsg = json?.errmsg || raw.slice(0, 120) || '未知错误';
  const hint = wechatErrorHint(errcode);
  const retryable = errcode === 40001 || errcode === 40014 || errcode === 42001;
  return {
    ok: false,
    retryable,
    error: `微信返回错误（${errcode ?? 'HTTP'}）：${errmsg}${hint ? `（${hint}）` : ''}`,
  };
}

let wechatTokenCache: { key: string; token: string; expiresAt: number } | null = null;

function resetWechatTokenCache(): void {
  wechatTokenCache = null;
}

/** 获取 access_token：内存缓存并在过期前 5 分钟自动续期（不需要人工登录） */
async function getWechatAccessToken(
  cfg: WechatPushConfig,
  options: { force?: boolean; fetchImpl?: FetchLike } = {}
): Promise<{ ok: true; token: string } | { ok: false; error: string }> {
  const key = `${cfg.appId}:${cfg.appSecret}`;
  if (!options.force && wechatTokenCache && wechatTokenCache.key === key && Date.now() < wechatTokenCache.expiresAt) {
    return { ok: true, token: wechatTokenCache.token };
  }
  const fetchImpl = options.fetchImpl ?? defaultFetch;
  const url = `${WECHAT_API_BASE}/cgi-bin/token?grant_type=client_credential&appid=${encodeURIComponent(
    cfg.appId
  )}&secret=${encodeURIComponent(cfg.appSecret)}`;
  try {
    const res = await fetchImpl(url, { method: 'GET', signal: AbortSignal.timeout(10_000) });
    const raw = await res.text();
    const parsed = parseWechatTokenResponse(res.status, raw);
    if (!parsed.ok) return parsed;
    wechatTokenCache = {
      key,
      token: parsed.token,
      expiresAt: Date.now() + Math.max(60, parsed.expiresIn - 300) * 1000,
    };
    return { ok: true, token: parsed.token };
  } catch (err) {
    const e = err as Error & { name?: string };
    if (e.name === 'TimeoutError' || e.name === 'AbortError') {
      return { ok: false, error: '请求微信接口超时，请检查电脑网络' };
    }
    return { ok: false, error: `请求微信接口失败：${e.message}` };
  }
}

/** 通过微信公众号模板消息发送地址到个人微信（access_token 自动缓存与续期，失效时自动重试一次） */
async function sendWechatPush(
  input: Partial<WechatPushConfig> | null | undefined,
  opts: TunnelMessageOptions,
  fetchImpl: FetchLike = defaultFetch
): Promise<SendResult> {
  const invalid = validateWechatPushConfig(input);
  if (invalid) return { ok: false, error: invalid };
  const cfg = normalizeWechatPushConfig(input);
  const data = buildWechatTemplateData(opts);
  for (let attempt = 1; attempt <= 2; attempt++) {
    const tok = await getWechatAccessToken(cfg, { force: attempt > 1, fetchImpl });
    if (!tok.ok) return { ok: false, error: tok.error };
    const req = buildWechatTemplateRequest(cfg, tok.token, data);
    try {
      const res = await fetchImpl(req.url, {
        method: req.method,
        headers: req.headers,
        body: req.body,
        signal: AbortSignal.timeout(10_000),
      });
      const raw = await res.text();
      const parsed = parseWechatTemplateSendResponse(res.status, raw);
      if (parsed.ok) return { ok: true };
      if (parsed.retryable && attempt === 1) continue;
      return { ok: false, error: parsed.error || '微信推送失败' };
    } catch (err) {
      const e = err as Error & { name?: string };
      if (e.name === 'TimeoutError' || e.name === 'AbortError') {
        return { ok: false, error: '请求微信接口超时，请检查电脑网络' };
      }
      return { ok: false, error: `请求微信接口失败：${e.message}` };
    }
  }
  return { ok: false, error: '微信推送失败：未知错误' };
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
  normalizeWechatPushConfig,
  validateWechatPushConfig,
  saveWechatPush,
  loadWechatPush,
  clearWechatPush,
  wechatPushStatus,
  parseWechatTokenResponse,
  buildWechatTemplateData,
  buildWechatTemplateRequest,
  parseWechatTemplateSendResponse,
  getWechatAccessToken,
  resetWechatTokenCache,
  sendWechatPush,
};
