'use strict';

import { INTERNAL_SYNC_PATH } from './sync-service';
import type { SyncPublicCheck } from './types';

export interface ProbeOptions {
  /** 隧道公网地址，例如 https://tunwell.example.com 或 https://xxx.trycloudflare.com */
  publicUrl: string;
  /** 探测次数，默认 6（Cloudflare 在多个隧道连接间随机转发，需要多次采样） */
  times?: number;
  /** 单次请求超时（毫秒），默认 8000 */
  timeoutMs?: number;
  /** 两次探测间隔（毫秒），默认 600 */
  intervalMs?: number;
  /** 可注入的 fetch 实现，便于单测 */
  fetchImpl?: typeof fetch;
  /** 可注入的等待函数，便于单测 */
  sleep?: (ms: number) => Promise<void>;
}

interface SingleResult {
  ok: boolean;
  reason: string;
}

async function probeOnce(url: string, timeoutMs: number, fetchImpl: typeof fetch): Promise<SingleResult> {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetchImpl(url, { signal: ctrl.signal, headers: { accept: 'application/json' } });
    const text = await res.text();
    const contentType = res.headers.get('content-type') || '';
    let json: Record<string, unknown> | null = null;
    try {
      const parsed = JSON.parse(text);
      if (parsed && typeof parsed === 'object') json = parsed as Record<string, unknown>;
    } catch {
      /* 非 JSON */
    }
    if (res.ok && json && json.service === 'tunwell-sync') return { ok: true, reason: '' };
    const isHtml = /text\/html/i.test(contentType) || /<html|<!doctype/i.test(text);
    if (isHtml) {
      return { ok: false, reason: `HTTP ${res.status} 返回了网页而不是 Tunwell 备份服务` };
    }
    if (res.status === 401 || res.status === 404) {
      return { ok: false, reason: `HTTP ${res.status} 未命中 /__tunwell/sync 内部路由` };
    }
    if (json) return { ok: false, reason: `HTTP ${res.status} 返回了其他服务` };
    return { ok: false, reason: `HTTP ${res.status} 响应不是 JSON` };
  } catch (err) {
    const e = err as { name?: string; message?: string };
    if (e && e.name === 'AbortError') return { ok: false, reason: '请求超时' };
    return { ok: false, reason: `网络错误：${(e && e.message) || String(err)}` };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * 从公网侧探测本机手机备份服务是否可达。
 *
 * Cloudflare Named Tunnel 若同时存在多个 connector（例如旧电脑/容器里还跑着同一个 token 的
 * cloudflared），请求会被随机转发到不同机器，表现为“时好时坏 / 返回别的网页”。
 * 因此这里连续探测多次，只要有一次没拿到 tunwell-sync 的健康检查 JSON 就判定异常并给出排查建议。
 */
export async function probePublicSync(opts: ProbeOptions): Promise<SyncPublicCheck> {
  const times = Math.max(1, Math.min(opts.times ?? 6, 20));
  const timeoutMs = opts.timeoutMs ?? 8000;
  const intervalMs = opts.intervalMs ?? 600;
  const fetchImpl = opts.fetchImpl ?? fetch;
  const sleep = opts.sleep ?? ((ms: number) => new Promise<void>((r) => setTimeout(r, ms)));
  const base = opts.publicUrl.replace(/\/+$/, '');
  const url = `${base}${INTERNAL_SYNC_PATH}/api/health`;

  let okCount = 0;
  const failures: string[] = [];
  for (let i = 0; i < times; i += 1) {
    if (i > 0 && intervalMs > 0) await sleep(intervalMs);
    const r = await probeOnce(url, timeoutMs, fetchImpl);
    if (r.ok) okCount += 1;
    else if (r.reason && !failures.includes(r.reason)) failures.push(r.reason);
  }

  const checkedAt = Date.now();
  if (okCount === times) {
    return { ok: true, checkedAt, okCount, total: times, detail: `公网地址检测正常（${times}/${times}）` };
  }
  const reason = failures.join('；') || '未知原因';
  if (okCount === 0) {
    return {
      ok: false,
      checkedAt,
      okCount,
      total: times,
      detail: `公网地址暂时无法访问 Tunwell 备份服务（${reason}）。请确认电脑端隧道已启动；固定域名需确认 Public Hostname 指向本机代理端口`,
    };
  }
  return {
    ok: false,
    checkedAt,
    okCount,
    total: times,
    detail:
      `公网地址检测异常：${times} 次探测中只有 ${okCount} 次连到本机 Tunwell（${reason}）。` +
      '同一个固定域名隧道很可能在其他电脑/容器上还有 cloudflared 在线，Cloudflare 会把请求随机转发到那台机器；' +
      '请停掉那台机器上的 cloudflared，或为 Tunwell 单独创建一个隧道/子域名',
  };
}
