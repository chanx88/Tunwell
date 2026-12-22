'use strict';

/**
 * 手机备份服务（纯 Node HTTP 服务，不依赖 Electron，便于离线单测）。
 *
 * 由 Electron 主进程启动：
 * - 仅本机使用：监听 127.0.0.1:<syncPort>，再由现有反向代理的内部路由 /__tunwell/sync 经隧道暴露到公网
 * - 开启局域网访问：监听 0.0.0.0:<syncPort>，同一 Wi-Fi 下的手机可直连（不经过 Cloudflare，无 100MB 限制）
 *
 * 鉴权模型：
 * - 配对：桌面端生成一次性 6 位配对码（5 分钟有效，错 5 次锁定 5 分钟），配对成功下发 32 字节随机设备 Token
 * - 其余 /api/* 接口全部要求 `Authorization: Bearer <deviceToken>`；服务端只保存 Token 的 sha256
 *
 * 上传协议：init → 若干次 chunk（8MB/片，偏移连续，可幂等重试）→ complete（校验 SHA-256 后原子归档）
 */
import fs from 'node:fs';
import path from 'node:path';
import http from 'node:http';
import os from 'node:os';
import crypto from 'node:crypto';
import { BackupStore, sha256File, atomicWriteJson, metaDir, uploadsDir } from './sync-store';
import type { MediaKind } from './sync-store';
import type { SyncFileInfo, SyncDeviceInfo, PairCodeInfo, SyncFileSource, SyncFileQueryResult } from './types';

/** 反向代理里的内部路由前缀（经隧道访问时：https://xxx.trycloudflare.com/__tunwell/sync/api/...） */
const INTERNAL_SYNC_PATH = '/__tunwell/sync';
const DEFAULT_SYNC_PORT = 9527;
const DEFAULT_CHUNK_SIZE = 8 * 1024 * 1024;
const DEFAULT_MAX_CHUNK_SIZE = 16 * 1024 * 1024;
const MAX_FILE_SIZE = 200 * 1024 * 1024 * 1024; // 200GB
const PAIR_CODE_TTL_MS = 5 * 60 * 1000;
const PAIR_MAX_FAILURES = 5;
const PAIR_LOCK_MS = 5 * 60 * 1000;
const SESSION_TTL_MS = 24 * 60 * 60 * 1000;
const MAX_PORT_ATTEMPTS = 20;

interface SyncDeviceRecord extends SyncDeviceInfo {
  tokenHash: string;
  /** 同一台手机的稳定标识（如 Android ID）的 sha256；旧记录缺省为空 */
  uidHash?: string;
}

interface UploadSession {
  id: string;
  sha256: string;
  size: number;
  name: string;
  mime: string;
  mtime: number;
  deviceId: string;
  deviceName: string;
  /** 上传设备的型号（旧会话文件缺省为空串） */
  deviceModel: string;
  received: number;
  createdAt: number;
  busy?: boolean;
}

interface PairState {
  code: string;
  expiresAt: number;
}

export interface SyncServiceOptions {
  port: number;
  host?: string;
  backupDir: string;
  /** 配对设备列表的存放目录（默认与备份目录同在 .tunwell 下；主进程传 userData 以免切换备份目录后需重新配对） */
  dataDir?: string;
  serverName?: string;
  version?: string;
  chunkSize?: number;
  maxChunkSize?: number;
  sessionTtlMs?: number;
  onLog?: (msg: string) => void;
  onChange?: () => void;
  onFileUploaded?: (entry: SyncFileInfo) => void;
}

export interface SyncServiceHandle {
  port: number;
  host: string;
  newPairCode(): PairCodeInfo;
  clearPairCode(): void;
  getPairCode(): PairCodeInfo | null;
  getDevices(): SyncDeviceInfo[];
  removeDevice(id: string): boolean;
  getRecent(limit?: number): SyncFileInfo[];
  /** 按来源设备/型号/类型过滤并分页列出已备份文件，同时返回全部来源设备统计 */
  listFiles(opts?: {
    deviceId?: string;
    model?: string;
    type?: MediaKind;
    limit?: number;
    offset?: number;
  }): SyncFileQueryResult;
  getFileById(id: string): SyncFileInfo | null;
  getStats(): { fileCount: number; totalBytes: number; freeBytes: number | null };
  close(): void;
}

function sha256Hex(input: string | Buffer): string {
  return crypto.createHash('sha256').update(input).digest('hex');
}

function safeEqual(a: string, b: string): boolean {
  const ba = Buffer.from(a, 'utf8');
  const bb = Buffer.from(b, 'utf8');
  if (ba.length !== bb.length) return false;
  return crypto.timingSafeEqual(ba, bb);
}

function sendJson(res: http.ServerResponse, status: number, data: unknown): void {
  if (res.headersSent || res.writableEnded) return;
  const body = JSON.stringify(data);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'Content-Length': Buffer.byteLength(body),
  });
  res.end(body);
}

function readJsonBody(req: http.IncomingMessage, limit = 64 * 1024): Promise<any> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let total = 0;
    let done = false;
    const fail = (err: Error) => {
      if (done) return;
      done = true;
      reject(err);
    };
    req.on('data', (c: Buffer) => {
      total += c.length;
      if (total > limit) {
        fail(Object.assign(new Error('请求体过大'), { status: 413 }));
        req.resume();
        return;
      }
      chunks.push(c);
    });
    req.on('end', () => {
      if (done) return;
      done = true;
      if (chunks.length === 0) return resolve({});
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')));
      } catch {
        reject(Object.assign(new Error('请求体不是合法 JSON'), { status: 400 }));
      }
    });
    req.on('error', (err) => fail(Object.assign(err, { status: 400 })));
  });
}

async function drain(req: http.IncomingMessage, maxBytes = 32 * 1024 * 1024): Promise<number> {
  let count = 0;
  for await (const c of req) {
    count += (c as Buffer).length;
    if (count > maxBytes) break;
  }
  return count;
}

function cleanDeviceName(input: unknown): string {
  const name = String(input || '')
    // eslint-disable-next-line no-control-regex
    .replace(/[\u0000-\u001f\u007f]/g, '')
    .trim()
    .slice(0, 40);
  return name || 'Android 手机';
}

function cleanDeviceModel(input: unknown): string {
  const model = String(input || '')
    // eslint-disable-next-line no-control-regex
    .replace(/[\u0000-\u001f\u007f]/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 60);
  return model;
}

function cleanDeviceUid(input: unknown): string {
  return String(input || '')
    // eslint-disable-next-line no-control-regex
    .replace(/[\u0000-\u001f\u007f\s]/g, '')
    .slice(0, 128);
}

/** 读取原始二进制请求体（缩略图上传用） */
function readBodyBuffer(req: http.IncomingMessage, limit: number): Promise<Buffer> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let total = 0;
    let done = false;
    const fail = (err: Error) => {
      if (done) return;
      done = true;
      reject(err);
    };
    req.on('data', (c: Buffer) => {
      total += c.length;
      if (total > limit) {
        fail(Object.assign(new Error('请求体过大'), { status: 413 }));
        req.resume();
        return;
      }
      chunks.push(c);
    });
    req.on('end', () => {
      if (done) return;
      done = true;
      resolve(Buffer.concat(chunks));
    });
    req.on('error', (err) => fail(Object.assign(err, { status: 400 })));
  });
}

/** 解析单段 Range 请求头（bytes=start-end），不支持多段/非法时返回 null（按整文件响应） */
function parseRange(header: string | undefined, size: number): { start: number; end: number } | null {
  if (!header || size <= 0) return null;
  const m = /^bytes=(\d*)-(\d*)$/.exec(header.trim());
  if (!m) return null;
  let start: number;
  let end: number;
  if (m[1] === '') {
    // bytes=-N：最后 N 字节
    const suffix = Number(m[2]);
    if (!Number.isFinite(suffix) || suffix <= 0) return null;
    start = Math.max(0, size - suffix);
    end = size - 1;
  } else {
    start = Number(m[1]);
    end = m[2] === '' ? size - 1 : Math.min(size - 1, Number(m[2]));
  }
  if (!Number.isFinite(start) || !Number.isFinite(end) || start < 0 || start > end || start >= size) return null;
  return { start, end };
}

/** 缩略图上限 50KB：列表页只展示压缩图，点击查看时再加载原图 */
const MAX_THUMB_BYTES = 50 * 1024;

function listenWithRetry(server: http.Server, port: number, host: string, attemptsLeft: number): Promise<number> {
  return new Promise((resolve, reject) => {
    const onError = (err: NodeJS.ErrnoException) => {
      if (err.code === 'EADDRINUSE' && port !== 0 && attemptsLeft > 0) {
        resolve(listenWithRetry(server, port + 1, host, attemptsLeft - 1));
      } else {
        reject(err);
      }
    };
    server.once('error', onError);
    server.listen(port, host, () => {
      server.removeListener('error', onError);
      const addr = server.address();
      resolve(typeof addr === 'object' && addr ? addr.port : port);
    });
  });
}

async function startSyncService(opts: SyncServiceOptions): Promise<SyncServiceHandle> {
  const root = path.resolve(opts.backupDir);
  const host = opts.host || '127.0.0.1';
  const chunkSize = Math.max(64 * 1024, Math.min(opts.chunkSize ?? DEFAULT_CHUNK_SIZE, DEFAULT_MAX_CHUNK_SIZE));
  const maxChunkSize = Math.max(chunkSize, Math.min(opts.maxChunkSize ?? DEFAULT_MAX_CHUNK_SIZE, 64 * 1024 * 1024));
  const sessionTtlMs = opts.sessionTtlMs ?? SESSION_TTL_MS;
  const serverName = opts.serverName || os.hostname();
  const version = opts.version || '0.0.0';
  const onLog = opts.onLog || (() => undefined);
  const onChange = opts.onChange || (() => undefined);
  const onFileUploaded = opts.onFileUploaded || (() => undefined);

  const store = new BackupStore(root);
  store.init();
  const upDir = uploadsDir(root);
  const devicesFile = opts.dataDir ? path.join(opts.dataDir, 'sync-devices.json') : path.join(metaDir(root), 'devices.json');

  /* ---------------- 设备与配对状态 ---------------- */

  let devices: SyncDeviceRecord[] = [];
  try {
    if (fs.existsSync(devicesFile)) {
      const raw = JSON.parse(fs.readFileSync(devicesFile, 'utf8')) as { devices?: SyncDeviceRecord[] };
      if (Array.isArray(raw.devices)) {
        devices = raw.devices
          .filter((d) => d && typeof d.id === 'string' && typeof d.tokenHash === 'string')
          .map((d) => ({
            ...d,
            name: String(d.name || 'Android 手机'),
            model: typeof d.model === 'string' ? d.model : '',
            uidHash: typeof d.uidHash === 'string' ? d.uidHash : '',
          }));
      }
    }
  } catch {
    devices = [];
  }

  const persistDevices = () => atomicWriteJson(devicesFile, { devices });

  let pairState: PairState | null = null;
  let pairFailures = 0;
  let pairLockedUntil = 0;

  function newPairCode(): PairCodeInfo {
    // 已锁定时不生成新码，避免绕过锁定
    if (pairLockedUntil > Date.now()) {
      return { code: '', expiresAt: pairLockedUntil };
    }
    const code = String(crypto.randomInt(0, 1_000_000)).padStart(6, '0');
    pairState = { code, expiresAt: Date.now() + PAIR_CODE_TTL_MS };
    pairFailures = 0;
    onChange();
    return { code, expiresAt: pairState.expiresAt };
  }

  function clearPairCode(): void {
    pairState = null;
    onChange();
  }

  function getPairCode(): PairCodeInfo | null {
    if (!pairState) return null;
    if (pairState.expiresAt <= Date.now()) {
      pairState = null;
      return null;
    }
    return { ...pairState };
  }

  /* ---------------- 上传会话（落盘，支持服务重启后续传） ---------------- */

  const sessions = new Map<string, UploadSession>();
  const sessionPath = (id: string) => path.join(upDir, `${id}.json`);
  const partPathOf = (id: string) => path.join(upDir, `${id}.part`);

  function persistSession(s: UploadSession): void {
    const { busy: _busy, ...data } = s;
    try {
      atomicWriteJson(sessionPath(s.id), data);
    } catch (err) {
      onLog(`[sync] 保存上传会话失败: ${err.message}`);
    }
  }

  async function removeSession(s: UploadSession): Promise<void> {
    sessions.delete(s.id);
    await Promise.all([
      fs.promises.rm(sessionPath(s.id), { force: true }).catch(() => undefined),
      fs.promises.rm(partPathOf(s.id), { force: true }).catch(() => undefined),
    ]);
  }

  function loadSessions(): void {
    sessions.clear();
    let entries: string[] = [];
    try {
      entries = fs.readdirSync(upDir);
    } catch {
      return;
    }
    const now = Date.now();
    const known = new Set<string>();
    for (const name of entries) {
      const full = path.join(upDir, name);
      if (name.endsWith('.json')) {
        const id = name.slice(0, -5);
        try {
          const s = JSON.parse(fs.readFileSync(full, 'utf8')) as UploadSession;
          if (!s || s.id !== id || typeof s.sha256 !== 'string' || !Number.isFinite(s.size)) {
            fs.rmSync(full, { force: true });
            continue;
          }
          if (now - (s.createdAt || 0) > sessionTtlMs) {
            fs.rmSync(full, { force: true });
            fs.rmSync(partPathOf(id), { force: true });
            continue;
          }
          if (!fs.existsSync(partPathOf(id))) s.received = 0;
          if (typeof s.deviceModel !== 'string') s.deviceModel = '';
          sessions.set(id, s);
          known.add(id);
        } catch {
          fs.rmSync(full, { force: true });
        }
      }
    }
    // 清理没有会话文件的孤儿 .part
    for (const name of entries) {
      if (name.endsWith('.part')) {
        const id = name.slice(0, -5);
        if (!known.has(id)) fs.rmSync(path.join(upDir, name), { force: true });
      }
    }
  }

  loadSessions();

  const sweeper = setInterval(() => {
    const now = Date.now();
    for (const s of [...sessions.values()]) {
      if (!s.busy && now - s.createdAt > sessionTtlMs) {
        void removeSession(s);
        onLog(`[sync] 清理过期上传会话 ${s.name}`);
      }
    }
  }, 10 * 60 * 1000);
  sweeper.unref?.();

  /* ---------------- 鉴权 ---------------- */

  let lastSeenPersist = 0;

  function authenticate(req: http.IncomingMessage): SyncDeviceRecord | null {
    const header = String(req.headers.authorization || '');
    const m = /^Bearer\s+(.+)$/i.exec(header);
    if (!m) return null;
    const hash = sha256Hex(m[1].trim());
    for (const d of devices) {
      if (safeEqual(d.tokenHash, hash)) {
        d.lastSeenAt = Date.now();
        if (d.lastSeenAt - lastSeenPersist > 60_000) {
          lastSeenPersist = d.lastSeenAt;
          try {
            persistDevices();
          } catch {
            /* ignore */
          }
        }
        return d;
      }
    }
    return null;
  }

  /** 旧索引里的文件没有记录型号，展示时用当前设备记录补全 */
  function withDeviceInfo(f: SyncFileInfo): SyncFileInfo {
    const dev = f.deviceId ? devices.find((d) => d.id === f.deviceId) : undefined;
    if (!dev) return { ...f, deviceModel: f.deviceModel || '' };
    return {
      ...f,
      deviceName: f.deviceName || dev.name,
      deviceModel: f.deviceModel || dev.model || '',
    };
  }

  /** 来源设备统计（用当前设备记录补全旧条目的名称/型号），按媒体类型过滤 */
  function sourcesFor(type?: MediaKind): SyncFileSource[] {
    return store.listSources({ type, resolve: withDeviceInfo }).map((src) => {
      const dev = src.deviceId ? devices.find((d) => d.id === src.deviceId) : undefined;
      if (!dev) return src;
      return {
        ...src,
        deviceName: src.deviceName && src.deviceName !== '未知设备' ? src.deviceName : dev.name,
        deviceModel: src.deviceModel || dev.model || '',
      };
    });
  }

  function publicFile(f: SyncFileInfo) {
    const full = withDeviceInfo(f);
    return {
      fileId: full.id,
      name: full.name,
      relPath: full.relPath,
      size: full.size,
      sha256: full.sha256,
      mime: full.mime,
      mtime: full.mtime,
      deviceId: full.deviceId,
      deviceName: full.deviceName,
      deviceModel: full.deviceModel,
      hasThumb: store.hasThumb(full.id),
      backedUpAt: full.backedUpAt,
    };
  }

  /* ---------------- 路由处理 ---------------- */

  async function handlePair(req: http.IncomingMessage, res: http.ServerResponse): Promise<void> {
    const now = Date.now();
    if (pairLockedUntil > now) {
      sendJson(res, 429, {
        error: '配对尝试次数过多，请在电脑端重新生成配对码后再试',
        code: 'PAIR_LOCKED',
        retryAfter: Math.ceil((pairLockedUntil - now) / 1000),
      });
      return;
    }
    let body: any;
    try {
      body = await readJsonBody(req, 16 * 1024);
    } catch (err) {
      sendJson(res, err.status || 400, { error: err.message, code: 'BAD_REQUEST' });
      return;
    }
    const code = String(body?.code ?? '').trim();
    const deviceName = cleanDeviceName(body?.deviceName);
    const deviceModel = cleanDeviceModel(body?.deviceModel);
    const deviceUid = cleanDeviceUid(body?.deviceUid);
    if (!pairState || pairState.expiresAt <= now) {
      pairState = null;
      sendJson(res, 401, { error: '配对码已过期或未生成，请在电脑端重新生成', code: 'PAIR_EXPIRED' });
      return;
    }
    if (!/^\d{6}$/.test(code) || !safeEqual(code, pairState.code)) {
      pairFailures += 1;
      if (pairFailures >= PAIR_MAX_FAILURES) {
        pairLockedUntil = now + PAIR_LOCK_MS;
        pairState = null;
        pairFailures = 0;
        onLog('[sync] 配对码连续输错 5 次，已锁定 5 分钟');
      }
      onChange();
      sendJson(res, 401, { error: '配对码不正确', code: 'PAIR_INVALID' });
      return;
    }

    // 配对成功：一次性消费配对码，下发设备 Token（仅返回一次，服务端只存哈希）
    pairState = null;
    pairFailures = 0;
    const token = crypto.randomBytes(32).toString('base64url');
    const uidHash = deviceUid ? sha256Hex(`uid:${deviceUid}`) : '';
    // 同一台手机再次配对（例如重新安装 App）时复用原设备记录，不产生重复设备
    const sameDevice = uidHash ? devices.find((d) => d.uidHash && d.uidHash === uidHash) : undefined;
    if (sameDevice) {
      sameDevice.name = deviceName;
      if (deviceModel) sameDevice.model = deviceModel;
      sameDevice.lastSeenAt = now;
      sameDevice.tokenHash = sha256Hex(token);
      persistDevices();
      onLog(`[sync] 同一台手机重新配对: ${deviceName}${deviceModel ? `（${deviceModel}）` : ''}`);
      onChange();
      sendJson(res, 200, { deviceId: sameDevice.id, deviceToken: token, serverName, version, chunkSize });
      return;
    }
    const deviceId = crypto.randomUUID();
    const record: SyncDeviceRecord = {
      id: deviceId,
      name: deviceName,
      model: deviceModel,
      createdAt: now,
      lastSeenAt: now,
      tokenHash: sha256Hex(token),
      uidHash,
    };
    devices.push(record);
    persistDevices();
    onLog(`[sync] 新设备已配对: ${deviceName}${deviceModel ? `（${deviceModel}）` : ''}`);
    onChange();
    sendJson(res, 200, { deviceId, deviceToken: token, serverName, version, chunkSize });
  }

  /**
   * 同一台手机免配对重连：手机本地保存了稳定的设备标识（Android ID），
   * 只要电脑端还保留着这台手机的配对记录，即使 App 重装/Token 丢失也能直接换发新 Token。
   * 从未配对过的设备返回 401 REAUTH_UNKNOWN，仍需输入电脑端配对码。
   */
  async function handleReauth(req: http.IncomingMessage, res: http.ServerResponse): Promise<void> {
    let body: any;
    try {
      body = await readJsonBody(req, 16 * 1024);
    } catch (err) {
      sendJson(res, err.status || 400, { error: err.message, code: 'BAD_REQUEST' });
      return;
    }
    const deviceUid = cleanDeviceUid(body?.deviceUid);
    if (!deviceUid) {
      sendJson(res, 400, { error: '缺少设备标识', code: 'BAD_REQUEST' });
      return;
    }
    const uidHash = sha256Hex(`uid:${deviceUid}`);
    const device = devices.find((d) => d.uidHash && d.uidHash === uidHash);
    if (!device) {
      sendJson(res, 401, {
        error: '这台手机还没有与当前电脑配对，请在电脑端生成配对码后输入',
        code: 'REAUTH_UNKNOWN',
      });
      return;
    }
    const now = Date.now();
    const deviceName = cleanDeviceName(body?.deviceName || device.name);
    const deviceModel = cleanDeviceModel(body?.deviceModel) || device.model || '';
    const token = crypto.randomBytes(32).toString('base64url');
    device.name = deviceName;
    device.model = deviceModel;
    device.lastSeenAt = now;
    device.tokenHash = sha256Hex(token);
    persistDevices();
    onLog(`[sync] 已识别同一台手机，免配对重连: ${deviceName}${deviceModel ? `（${deviceModel}）` : ''}`);
    onChange();
    sendJson(res, 200, { deviceId: device.id, deviceToken: token, serverName, version, chunkSize });
  }

  async function handleInit(req: http.IncomingMessage, res: http.ServerResponse, device: SyncDeviceRecord): Promise<void> {
    let body: any;
    try {
      body = await readJsonBody(req, 16 * 1024);
    } catch (err) {
      sendJson(res, err.status || 400, { error: err.message, code: 'BAD_REQUEST' });
      return;
    }
    const sha256 = String(body?.sha256 ?? '').trim().toLowerCase();
    const size = Number(body?.size);
    const name = String(body?.name ?? '').trim();
    const mtime = Number(body?.mtime);
    const mime = String(body?.mime ?? '').slice(0, 120);
    if (!/^[a-f0-9]{64}$/.test(sha256)) {
      sendJson(res, 400, { error: 'sha256 格式无效', code: 'BAD_SHA256' });
      return;
    }
    if (!Number.isInteger(size) || size <= 0 || size > MAX_FILE_SIZE) {
      sendJson(res, 400, { error: '文件大小无效', code: 'BAD_SIZE' });
      return;
    }
    if (!name) {
      sendJson(res, 400, { error: '文件名不能为空', code: 'BAD_NAME' });
      return;
    }

    // 去重：已备份过同一内容直接秒回
    const existed = store.findBySha(sha256);
    if (existed) {
      sendJson(res, 200, { existed: true, file: publicFile(existed) });
      return;
    }

    // 续传：同一设备对同一文件的未完成会话直接复用
    for (const s of sessions.values()) {
      if (s.deviceId === device.id && s.sha256 === sha256 && s.size === size && s.received <= s.size) {
        sendJson(res, 200, {
          existed: false,
          sessionId: s.id,
          offset: s.received,
          size: s.size,
          chunkSize,
        });
        return;
      }
    }

    const session: UploadSession = {
      id: crypto.randomUUID(),
      sha256,
      size,
      name: name.slice(0, 255),
      mime,
      mtime: Number.isFinite(mtime) ? mtime : Date.now(),
      deviceId: device.id,
      deviceName: device.name,
      deviceModel: device.model || '',
      received: 0,
      createdAt: Date.now(),
    };
    sessions.set(session.id, session);
    persistSession(session);
    sendJson(res, 200, { existed: false, sessionId: session.id, offset: 0, size, chunkSize });
  }

  async function handleChunk(
    req: http.IncomingMessage,
    res: http.ServerResponse,
    session: UploadSession,
    offset: number
  ): Promise<void> {
    if (!Number.isInteger(offset) || offset < 0 || offset > session.size) {
      await drain(req);
      sendJson(res, 409, { error: '分片偏移量无效', code: 'BAD_OFFSET', received: session.received });
      return;
    }
    if (session.busy) {
      await drain(req);
      sendJson(res, 409, { error: '该文件有分片正在写入，请稍后重试', code: 'BUSY', received: session.received });
      return;
    }
    session.busy = true;
    let fh: fs.promises.FileHandle | null = null;
    try {
      if (offset < session.received) {
        // 重复分片（上次响应丢失后的重试）：完全落在已接收范围内视为幂等成功
        const count = await drain(req);
        if (offset + count <= session.received) {
          sendJson(res, 200, { received: session.received });
        } else {
          sendJson(res, 409, { error: '分片与已接收范围重叠', code: 'OFFSET_MISMATCH', received: session.received });
        }
        return;
      }
      if (offset !== session.received) {
        await drain(req);
        sendJson(res, 409, { error: '分片偏移量不连续', code: 'OFFSET_MISMATCH', received: session.received });
        return;
      }

      const partPath = partPathOf(session.id);
      fh = await fs.promises.open(partPath, fs.constants.O_RDWR | fs.constants.O_CREAT);
      let written = 0;
      for await (const chunk of req) {
        const buf = chunk as Buffer;
        if (written + buf.length > maxChunkSize || offset + written + buf.length > session.size) {
          await fh.close();
          fh = null;
          res.shouldKeepAlive = false;
          sendJson(res, 413, { error: '分片过大或超出文件长度', code: 'CHUNK_TOO_LARGE', received: session.received });
          return;
        }
        await fh.write(buf, 0, buf.length, offset + written);
        written += buf.length;
      }
      await fh.close();
      fh = null;
      if (written === 0) {
        sendJson(res, 400, { error: '分片内容为空', code: 'EMPTY_CHUNK', received: session.received });
        return;
      }
      session.received = offset + written;
      persistSession(session);
      onChange();
      sendJson(res, 200, { received: session.received });
    } catch {
      // 客户端中断等：不推进 received，下次从原偏移重传即可（文件按偏移写入，覆盖残留字节）
      try {
        await fh?.close();
      } catch {
        /* ignore */
      }
      if (!res.headersSent && !res.writableEnded) {
        res.shouldKeepAlive = false;
        sendJson(res, 400, { error: '上传中断', code: 'ABORTED', received: session.received });
      }
    } finally {
      session.busy = false;
    }
  }

  function sendCompleteOk(res: http.ServerResponse, entry: SyncFileInfo, existed: boolean): void {
    sendJson(res, 200, {
      verified: true,
      existed,
      fileId: entry.id,
      name: entry.name,
      relPath: entry.relPath,
      size: entry.size,
      sha256: entry.sha256,
      backedUpAt: entry.backedUpAt,
    });
  }

  /** 临时文件已被并发的另一次 complete 收走时，按 sha256 幂等返回 */
  async function completeFallback(res: http.ServerResponse, session: UploadSession): Promise<boolean> {
    const existing = store.findBySha(session.sha256);
    if (!existing) return false;
    await removeSession(session);
    sendCompleteOk(res, existing, true);
    return true;
  }

  async function handleComplete(
    req: http.IncomingMessage,
    res: http.ServerResponse,
    session: UploadSession
  ): Promise<void> {
    await drain(req);
    if (session.busy) {
      sendJson(res, 409, { error: '分片仍在写入，请稍后重试', code: 'BUSY', received: session.received });
      return;
    }
    if (session.received !== session.size) {
      sendJson(res, 409, {
        error: '文件尚未上传完整',
        code: 'INCOMPLETE',
        received: session.received,
        size: session.size,
      });
      return;
    }
    session.busy = true;
    try {
      const partPath = partPathOf(session.id);
      let stat: fs.Stats;
      try {
        stat = await fs.promises.stat(partPath);
      } catch {
        if (await completeFallback(res, session)) return;
        await removeSession(session);
        sendJson(res, 409, { error: '临时文件丢失，请重新上传', code: 'INCOMPLETE', received: 0, size: session.size });
        return;
      }
      if (stat.size !== session.size) {
        sendJson(res, 409, { error: '临时文件长度不一致，请重新上传', code: 'INCOMPLETE', received: 0, size: session.size });
        return;
      }
      let digest: string;
      try {
        digest = await sha256File(partPath);
      } catch (err) {
        if ((err as NodeJS.ErrnoException).code === 'ENOENT' && (await completeFallback(res, session))) return;
        throw err;
      }
      if (digest !== session.sha256) {
        await removeSession(session);
        onLog(`[sync] 校验失败 ${session.name}: 期望 ${session.sha256.slice(0, 8)} 实际 ${digest.slice(0, 8)}`);
        sendJson(res, 409, { error: '文件校验失败（SHA-256 不一致），请重新上传', code: 'CHECKSUM_MISMATCH' });
        return;
      }
      let finalized: { existed: boolean; entry: SyncFileInfo };
      try {
        finalized = await store.finalize(partPath, {
          sha256: session.sha256,
          size: session.size,
          name: session.name,
          mime: session.mime,
          mtime: session.mtime,
          deviceId: session.deviceId,
          deviceName: session.deviceName,
          deviceModel: session.deviceModel || '',
        });
      } catch (err) {
        if ((err as NodeJS.ErrnoException).code === 'ENOENT' && (await completeFallback(res, session))) return;
        throw err;
      }
      const { existed, entry } = finalized;
      await removeSession(session);
      if (!existed) {
        onLog(`[sync] 已备份 ${entry.relPath} (${(entry.size / 1024 / 1024).toFixed(2)} MB)`);
        onFileUploaded(entry);
      }
      onChange();
      sendCompleteOk(res, entry, existed);
    } finally {
      session.busy = false;
    }
  }

  async function handle(req: http.IncomingMessage, res: http.ServerResponse): Promise<void> {
    const method = (req.method || 'GET').toUpperCase();
    let url: URL;
    try {
      url = new URL(req.url || '/', 'http://127.0.0.1');
    } catch {
      sendJson(res, 400, { error: '无效的请求地址', code: 'BAD_URL' });
      return;
    }
    // 兼容两种转发方式：代理 stripPrefix 后路径就是 /api/...；若隧道把 /__tunwell/sync
    // 前缀原样转发过来（例如 Public Hostname 直接指向备份服务端口），这里同样能识别
    let p = url.pathname;
    if (p === INTERNAL_SYNC_PATH) {
      p = '/';
    } else if (p.startsWith(`${INTERNAL_SYNC_PATH}/`)) {
      p = p.slice(INTERNAL_SYNC_PATH.length);
    }

    // ---- 公开接口 ----
    if (method === 'GET' && p === '/api/health') {
      sendJson(res, 200, { ok: true, service: 'tunwell-sync', version });
      return;
    }
    if (method === 'POST' && p === '/api/pair') {
      await handlePair(req, res);
      return;
    }
    if (method === 'POST' && p === '/api/reauth') {
      await handleReauth(req, res);
      return;
    }
    if (!p.startsWith('/api/')) {
      sendJson(res, 404, { error: 'Not Found', code: 'NOT_FOUND' });
      return;
    }

    // ---- 以下全部需要设备 Token ----
    const device = authenticate(req);
    if (!device) {
      await drain(req);
      sendJson(res, 401, { error: '未授权：设备 Token 无效或已被移除，请重新配对', code: 'UNAUTHORIZED' });
      return;
    }

    if (method === 'GET' && p === '/api/me') {
      // 手机每次连接时顺带上报型号，已配对的老设备无需重新配对也能补全型号
      const reportedModel = cleanDeviceModel(req.headers['x-device-model']);
      if (reportedModel && reportedModel !== device.model) {
        device.model = reportedModel;
        try {
          persistDevices();
        } catch {
          /* ignore */
        }
        onChange();
      }
      const stats = store.stats();
      sendJson(res, 200, {
        serverName,
        version,
        chunkSize,
        maxChunkSize,
        fileCount: stats.fileCount,
        totalBytes: stats.totalBytes,
        freeBytes: freeBytes(),
      });
      return;
    }

    if (method === 'POST' && p === '/api/upload/init') {
      await handleInit(req, res, device);
      return;
    }

    if (method === 'GET' && p === '/api/files') {
      const limitRaw = Number(url.searchParams.get('limit') || 20);
      const limit = Number.isFinite(limitRaw) ? Math.max(1, Math.min(100, Math.floor(limitRaw))) : 20;
      const offsetRaw = Number(url.searchParams.get('offset') || 0);
      const offset = Number.isFinite(offsetRaw) ? Math.max(0, Math.floor(offsetRaw)) : 0;
      const deviceId = String(url.searchParams.get('deviceId') || '').trim();
      const typeParam = String(url.searchParams.get('type') || '').trim().toLowerCase();
      const type: MediaKind | undefined = typeParam === 'image' || typeParam === 'video' ? typeParam : undefined;
      const model = url.searchParams.has('model') ? String(url.searchParams.get('model') || '').trim() : undefined;
      const listed = store.listFiles({
        deviceId: deviceId || undefined,
        model,
        type,
        limit,
        offset,
        resolve: withDeviceInfo,
      });
      sendJson(res, 200, {
        files: listed.items.map(publicFile),
        total: listed.total,
        offset,
        limit,
        sources: sourcesFor(type),
      });
      return;
    }

    // 删除一个已备份文件（原文件 + 索引 + 缩略图缓存）；重复删除按 404 处理，手机端视为已删除
    const fileDelete = /^\/api\/files\/([A-Za-z0-9-]+)$/.exec(p);
    if (fileDelete && method === 'DELETE') {
      await drain(req);
      const entry = store.getById(fileDelete[1]);
      if (!entry) {
        sendJson(res, 404, { error: '文件不存在或已删除', code: 'FILE_NOT_FOUND' });
        return;
      }
      const removed = await store.deleteById(entry.id);
      if (!removed.ok) {
        sendJson(res, 500, { error: removed.error, code: removed.code });
        return;
      }
      onChange();
      sendJson(res, 200, {
        ok: true,
        fileId: entry.id,
        name: entry.name,
        relPath: entry.relPath,
      });
      return;
    }

    // 缩略图 / 原文件（供手机端首页画廊与恢复下载）
    let fm = /^\/api\/files\/([A-Za-z0-9-]+)\/(content|thumb)$/.exec(p);
    if (fm) {
      const entry = store.getById(fm[1]);
      if (!entry) {
        await drain(req);
        sendJson(res, 404, { error: '文件不存在或索引已更新', code: 'FILE_NOT_FOUND' });
        return;
      }
      if (!store.isAvailable(entry)) {
        await drain(req);
        sendJson(res, 404, { error: '文件已不在磁盘上（可能被移动或删除）', code: 'FILE_MISSING' });
        return;
      }
      if (fm[2] === 'thumb') {
        if (method === 'GET' || method === 'HEAD') {
          const thumbPath = store.thumbPathOf(entry.id);
          if (!thumbPath || !fs.existsSync(thumbPath)) {
            sendJson(res, 404, { error: '该文件还没有缩略图', code: 'THUMB_NOT_FOUND' });
            return;
          }
          const st = fs.statSync(thumbPath);
          res.writeHead(200, {
            'Content-Type': 'image/jpeg',
            'Content-Length': st.size,
            'Cache-Control': 'private, max-age=86400',
            'X-Content-Type-Options': 'nosniff',
          });
          if (method === 'HEAD') res.end();
          else fs.createReadStream(thumbPath).on('error', () => res.destroy()).pipe(res);
          return;
        }
        if (method === 'PUT') {
          let buf: Buffer;
          try {
            buf = await readBodyBuffer(req, MAX_THUMB_BYTES);
          } catch (err) {
            const status = (err as { status?: number }).status || 400;
            sendJson(res, status, {
              error: status === 413 ? '缩略图过大（上限 50KB）' : '读取缩略图失败',
              code: status === 413 ? 'THUMB_TOO_LARGE' : 'BAD_REQUEST',
            });
            return;
          }
          if (!buf.length) {
            sendJson(res, 400, { error: '缩略图内容为空', code: 'BAD_REQUEST' });
            return;
          }
          if (!store.writeThumb(entry.id, buf)) {
            sendJson(res, 400, { error: '文件 ID 无效', code: 'BAD_REQUEST' });
            return;
          }
          sendJson(res, 200, { ok: true });
          return;
        }
        await drain(req);
        sendJson(res, 405, { error: '不支持的请求方法', code: 'METHOD_NOT_ALLOWED' });
        return;
      }

      // 原文件：支持 Range（视频播放拖动进度 / 断点下载）
      if (method !== 'GET' && method !== 'HEAD') {
        await drain(req);
        sendJson(res, 405, { error: '不支持的请求方法', code: 'METHOD_NOT_ALLOWED' });
        return;
      }
      const abs = store.filePathOf(entry);
      if (!abs) {
        sendJson(res, 400, { error: '文件路径无效', code: 'BAD_PATH' });
        return;
      }
      let st: fs.Stats;
      try {
        st = fs.statSync(abs);
      } catch {
        sendJson(res, 404, { error: '文件已不在磁盘上（可能被移动或删除）', code: 'FILE_MISSING' });
        return;
      }
      const range = parseRange(String(req.headers.range || ''), st.size);
      const mime = entry.mime || 'application/octet-stream';
      const baseHeaders: Record<string, string | number> = {
        'Content-Type': mime,
        'Accept-Ranges': 'bytes',
        'Cache-Control': 'private, max-age=3600',
        'Content-Disposition': `inline; filename*=UTF-8''${encodeURIComponent(entry.name || 'file')}`,
        'X-Content-Type-Options': 'nosniff',
      };
      if (range) {
        res.writeHead(206, {
          ...baseHeaders,
          'Content-Range': `bytes ${range.start}-${range.end}/${st.size}`,
          'Content-Length': range.end - range.start + 1,
        });
        if (method === 'HEAD') res.end();
        else fs.createReadStream(abs, { start: range.start, end: range.end }).on('error', () => res.destroy()).pipe(res);
        return;
      }
      res.writeHead(200, { ...baseHeaders, 'Content-Length': st.size });
      if (method === 'HEAD') res.end();
      else fs.createReadStream(abs).on('error', () => res.destroy()).pipe(res);
      return;
    }

    let m = /^\/api\/upload\/([A-Za-z0-9-]+)\/chunk$/.exec(p);
    if (m && method === 'PUT') {
      const session = sessions.get(m[1]);
      if (!session || session.deviceId !== device.id) {
        await drain(req);
        sendJson(res, 404, { error: '上传会话不存在或已过期', code: 'SESSION_NOT_FOUND' });
        return;
      }
      const offset = Number(url.searchParams.get('offset'));
      await handleChunk(req, res, session, offset);
      return;
    }

    m = /^\/api\/upload\/([A-Za-z0-9-]+)\/complete$/.exec(p);
    if (m && method === 'POST') {
      const session = sessions.get(m[1]);
      if (!session || session.deviceId !== device.id) {
        // 会话可能已因上一次 complete 成功而被清理（例如响应丢失后的重试）：按 sha256 幂等返回
        let body: any = null;
        try {
          body = await readJsonBody(req);
        } catch {
          /* 请求体非法时按会话不存在处理 */
        }
        const sha = typeof body?.sha256 === 'string' ? body.sha256.toLowerCase() : '';
        const existing = /^[0-9a-f]{64}$/.test(sha) ? store.findBySha(sha) : null;
        if (existing) {
          sendCompleteOk(res, existing, true);
          return;
        }
        sendJson(res, 404, { error: '上传会话不存在或已过期', code: 'SESSION_NOT_FOUND' });
        return;
      }
      await handleComplete(req, res, session);
      return;
    }

    m = /^\/api\/upload\/([A-Za-z0-9-]+)$/.exec(p);
    if (m) {
      const session = sessions.get(m[1]);
      if (!session || session.deviceId !== device.id) {
        await drain(req);
        sendJson(res, 404, { error: '上传会话不存在或已过期', code: 'SESSION_NOT_FOUND' });
        return;
      }
      if (method === 'GET') {
        sendJson(res, 200, {
          sessionId: session.id,
          received: session.received,
          size: session.size,
          chunkSize,
        });
        return;
      }
      if (method === 'DELETE') {
        await removeSession(session);
        onChange();
        sendJson(res, 200, { ok: true });
        return;
      }
    }

    await drain(req);
    sendJson(res, 404, { error: 'Not Found', code: 'NOT_FOUND' });
  }

  function freeBytes(): number | null {
    try {
      const st = fs.statfsSync(root);
      return Number(st.bavail) * Number(st.bsize);
    } catch {
      return null;
    }
  }

  const server = http.createServer((req, res) => {
    handle(req, res).catch((err) => {
      onLog(`[sync] 处理请求失败 ${req.method} ${req.url}: ${err.message}`);
      if (!res.headersSent) sendJson(res, 500, { error: '服务器内部错误', code: 'INTERNAL' });
      else res.end();
    });
  });
  // 手机在弱网下上传 8MB 分片可能耗时较久，关闭 Node 默认的整请求超时
  server.requestTimeout = 0;
  server.headersTimeout = 60_000;

  const actualPort = await listenWithRetry(server, opts.port, host, MAX_PORT_ATTEMPTS);
  onLog(`[sync] 手机备份服务已启动 http://${host}:${actualPort}，备份目录 ${root}`);

  let closed = false;
  const close = () => {
    if (closed) return;
    closed = true;
    clearInterval(sweeper);
    try {
      server.closeAllConnections?.();
      server.close();
    } catch {
      /* ignore */
    }
    onLog('[sync] 手机备份服务已停止');
  };

  return {
    port: actualPort,
    host,
    newPairCode,
    clearPairCode,
    getPairCode,
    getDevices: () => devices.map(({ tokenHash: _t, ...info }) => ({ ...info })),
    removeDevice: (id: string) => {
      const before = devices.length;
      devices = devices.filter((d) => d.id !== id);
      if (devices.length === before) return false;
      persistDevices();
      onLog(`[sync] 已移除配对设备 ${id}`);
      onChange();
      return true;
    },
    getRecent: (limit = 20) => store.listRecent(limit),
    listFiles: (opts = {}) => {
      const listed = store.listFiles({ ...opts, resolve: withDeviceInfo });
      return { total: listed.total, items: listed.items, sources: sourcesFor(opts.type) };
    },
    getFileById: (id: string) => store.getById(id),
    getStats: () => ({ ...store.stats(), freeBytes: freeBytes() }),
    close,
  };
}

export { startSyncService, INTERNAL_SYNC_PATH, DEFAULT_SYNC_PORT, DEFAULT_CHUNK_SIZE };
