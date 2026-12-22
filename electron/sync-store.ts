'use strict';

/**
 * 手机备份的落盘与索引管理（纯 Node，不依赖 Electron，便于离线单测）。
 *
 * 目录结构（backupRoot 由用户配置）：
 *   <backupRoot>/2026/12/IMG_0001.jpg      按手机文件时间（mtime）归入 年/月 目录
 *   <backupRoot>/.tunwell/index.json        已备份文件索引（按 sha256 去重）
 *   <backupRoot>/.tunwell/uploads/<sid>.part  上传中的临时文件
 *   <backupRoot>/.tunwell/uploads/<sid>.json  上传会话（断点续传）
 *   <backupRoot>/.tunwell/devices.json      已配对设备（仅存 Token 的 sha256）
 *
 * 所有索引写入都走「临时文件 + rename」原子替换，避免断电留下半截 JSON 被误判为已备份。
 */
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import type { SyncFileInfo, SyncFileSource } from './types';

const META_DIR = '.tunwell';

interface SyncIndexFile {
  version: 1;
  files: Record<string, SyncFileInfo>;
}

function metaDir(root: string): string {
  return path.join(root, META_DIR);
}

function indexPath(root: string): string {
  return path.join(metaDir(root), 'index.json');
}

function uploadsDir(root: string): string {
  return path.join(metaDir(root), 'uploads');
}

function thumbsDir(root: string): string {
  return path.join(metaDir(root), 'thumbs');
}

export type MediaKind = 'image' | 'video';

/** 按 MIME 区分图片/视频；未知 MIME 时按扩展名兜底 */
function mediaKindOf(entry: SyncFileInfo): MediaKind {
  const mime = String(entry.mime || '').toLowerCase();
  if (mime.startsWith('video/')) return 'video';
  if (mime.startsWith('image/')) return 'image';
  const ext = path.extname(entry.name || entry.relPath || '').toLowerCase();
  return ['.mp4', '.m4v', '.mov', '.mkv', '.webm', '.3gp', '.avi'].includes(ext) ? 'video' : 'image';
}

function atomicWriteJson(file: string, data: unknown): void {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${crypto.randomBytes(4).toString('hex')}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2), 'utf8');
  fs.renameSync(tmp, file);
}

const WINDOWS_RESERVED = /^(con|prn|aux|nul|com[1-9]|lpt[1-9])$/i;

/**
 * 清理手机端传来的文件名：
 * - 同时按 / 和 \ 取 basename，杜绝路径穿越
 * - 去掉控制字符与 Windows 非法字符，去掉结尾的点/空格（Windows 不允许）
 * - 规避 Windows 保留设备名；空名回退 file；限制长度并保留扩展名
 */
function sanitizeFileName(input: string): string {
  let name = String(input || '');
  name = name.replace(/\\/g, '/');
  const parts = name.split('/');
  name = parts[parts.length - 1] || '';
  // eslint-disable-next-line no-control-regex
  name = name.replace(/[\u0000-\u001f\u007f<>:"|?*]/g, '_').trim();
  name = name.replace(/[. ]+$/g, '');
  if (!name || name === '.' || name === '..') name = 'file';
  const ext = path.extname(name);
  const stem = ext ? name.slice(0, -ext.length) : name;
  if (WINDOWS_RESERVED.test(stem)) name = `_${name}`;
  const MAX = 150;
  if (name.length > MAX) {
    const e = path.extname(name).slice(0, 20);
    name = name.slice(0, MAX - e.length) + e;
  }
  return name;
}

function dateFolder(mtime: number, now = Date.now()): string {
  const t = Number.isFinite(mtime) && mtime > 0 ? mtime : now;
  const d = new Date(t);
  if (Number.isNaN(d.getTime())) return '';
  const y = String(d.getFullYear()).padStart(4, '0');
  const m = String(d.getMonth() + 1).padStart(2, '0');
  return `${y}/${m}`;
}

function sha256File(file: string): Promise<string> {
  return new Promise((resolve, reject) => {
    const hash = crypto.createHash('sha256');
    const rs = fs.createReadStream(file);
    rs.on('data', (c) => hash.update(c));
    rs.on('error', reject);
    rs.on('end', () => resolve(hash.digest('hex')));
  });
}

class BackupStore {
  readonly root: string;
  private files = new Map<string, SyncFileInfo>();
  private saveChain: Promise<void> = Promise.resolve();

  constructor(root: string) {
    this.root = path.resolve(root);
  }

  /** 创建目录并加载索引；索引损坏时降级为空索引（文件仍在磁盘上，只是去重信息丢失） */
  init(): void {
    fs.mkdirSync(uploadsDir(this.root), { recursive: true });
    fs.mkdirSync(thumbsDir(this.root), { recursive: true });
    const idx = indexPath(this.root);
    this.files.clear();
    try {
      if (fs.existsSync(idx)) {
        const raw = JSON.parse(fs.readFileSync(idx, 'utf8')) as Partial<SyncIndexFile>;
        if (raw && raw.files && typeof raw.files === 'object') {
          for (const [k, v] of Object.entries(raw.files)) {
            if (v && typeof v === 'object' && typeof (v as SyncFileInfo).relPath === 'string') {
              const entry = v as SyncFileInfo;
              // 兼容旧索引：补齐手机型号字段
              if (typeof entry.deviceModel !== 'string') entry.deviceModel = '';
              if (typeof entry.deviceName !== 'string') entry.deviceName = '';
              this.files.set(k, entry);
            }
          }
        }
      }
    } catch {
      /* 索引损坏：从空索引开始，不阻塞备份 */
    }
  }

  findBySha(sha256: string): SyncFileInfo | null {
    const found = this.files.get(sha256) || null;
    return found && this.isAvailable(found) ? found : null;
  }

  listRecent(limit = 20): SyncFileInfo[] {
    return [...this.files.values()]
      .filter((f) => this.isAvailable(f))
      .sort((a, b) => b.backedUpAt - a.backedUpAt)
      .slice(0, Math.max(0, limit));
  }

  /**
   * 按条件过滤并分页列出已备份文件（按备份时间倒序）
   * - deviceId: 来源设备 ID
   * - model: 手机型号（空串表示未上报型号的设备）
   * - type: image / video
   * - resolve: 用当前设备记录补全旧条目的设备名/型号
   */
  listFiles(
    opts: {
      deviceId?: string;
      model?: string;
      type?: MediaKind;
      limit?: number;
      offset?: number;
      resolve?: (entry: SyncFileInfo) => SyncFileInfo;
    } = {}
  ): { items: SyncFileInfo[]; total: number } {
    const resolve = opts.resolve || ((f: SyncFileInfo) => f);
    const all = [...this.files.values()]
      .filter((f) => this.isAvailable(f))
      .map(resolve)
      .filter((f) => !opts.deviceId || f.deviceId === opts.deviceId)
      .filter((f) => opts.model === undefined || (f.deviceModel || '') === opts.model)
      .filter((f) => !opts.type || mediaKindOf(f) === opts.type)
      .sort((a, b) => b.backedUpAt - a.backedUpAt);
    const offset = Math.max(0, Math.floor(opts.offset ?? 0));
    const limit = Math.max(1, Math.min(500, Math.floor(opts.limit ?? 50)));
    return { total: all.length, items: all.slice(offset, offset + limit) };
  }

  /** 汇总每个来源设备的文件数（包括已移除配对但文件仍在磁盘上的设备） */
  listSources(
    opts: { type?: MediaKind; resolve?: (entry: SyncFileInfo) => SyncFileInfo } = {}
  ): SyncFileSource[] {
    const resolve = opts.resolve || ((f: SyncFileInfo) => f);
    const map = new Map<string, SyncFileSource>();
    for (const raw of this.files.values()) {
      if (!this.isAvailable(raw)) continue;
      const f = resolve(raw);
      if (opts.type && mediaKindOf(f) !== opts.type) continue;
      const key = f.deviceId || 'unknown';
      const cur = map.get(key);
      if (cur) {
        cur.fileCount += 1;
        cur.lastBackedUpAt = Math.max(cur.lastBackedUpAt, f.backedUpAt);
        if (!cur.deviceModel && f.deviceModel) cur.deviceModel = f.deviceModel;
        if (f.deviceName && (!cur.deviceName || cur.deviceName === '未知设备')) cur.deviceName = f.deviceName;
      } else {
        map.set(key, {
          deviceId: key,
          deviceName: f.deviceName || '未知设备',
          deviceModel: f.deviceModel || '',
          fileCount: 1,
          lastBackedUpAt: f.backedUpAt,
        });
      }
    }
    return [...map.values()].sort((a, b) => b.lastBackedUpAt - a.lastBackedUpAt);
  }

  /** 备份文件在磁盘上的绝对路径；relPath 非法（越出备份目录）时返回 null */
  filePathOf(entry: SyncFileInfo): string | null {
    if (!entry || typeof entry.relPath !== 'string' || !entry.relPath) return null;
    const abs = path.resolve(this.root, ...entry.relPath.split('/'));
    if (abs !== this.root && !abs.startsWith(this.root + path.sep)) return null;
    return abs;
  }

  /** 缩略图路径（按文件 ID 存放 JPEG；文件名仅允许安全字符） */
  thumbPathOf(id: string): string | null {
    if (!/^[A-Za-z0-9-]+$/.test(id)) return null;
    return path.join(thumbsDir(this.root), `${id}.jpg`);
  }

  hasThumb(id: string): boolean {
    const p = this.thumbPathOf(id);
    if (!p) return false;
    try {
      return fs.statSync(p).size > 0;
    } catch {
      return false;
    }
  }

  /**
   * 备份原文件是否仍在备份目录中。用户在电脑上直接删除文件后目录会被保留，
   * 这类条目不应再出现在手机列表或提供缩略图；索引不主动删除，文件恢复后即可重新出现。
   */
  isAvailable(entry: SyncFileInfo): boolean {
    const abs = this.filePathOf(entry);
    if (!abs) return false;
    try {
      return fs.statSync(abs).isFile();
    } catch {
      return false;
    }
  }

  /** 删除一个已备份文件：原文件、缩略图缓存与索引条目；索引落盘失败时返回失败。 */
  async deleteById(
    id: string
  ): Promise<{ ok: true; entry: SyncFileInfo } | { ok: false; code: 'FILE_NOT_FOUND' | 'DELETE_FAILED'; error: string }> {
    const entry = this.getById(id);
    if (!entry) return { ok: false, code: 'FILE_NOT_FOUND', error: '文件不存在或已删除' };
    const abs = this.filePathOf(entry);
    if (!abs) return { ok: false, code: 'DELETE_FAILED', error: '文件路径无效，无法删除' };
    try {
      fs.rmSync(abs, { force: true });
    } catch (err) {
      return {
        ok: false,
        code: 'DELETE_FAILED',
        error: `删除电脑端文件失败：${err instanceof Error ? err.message : String(err)}`,
      };
    }
    const thumb = this.thumbPathOf(entry.id);
    if (thumb) {
      try {
        fs.rmSync(thumb, { force: true });
      } catch {
        /* thumbnail is derived cache; the file and index are already gone */
      }
    }
    this.files.delete(entry.sha256);
    try {
      await this.persistIndex();
    } catch (err) {
      return {
        ok: false,
        code: 'DELETE_FAILED',
        error: `更新备份索引失败：${err instanceof Error ? err.message : String(err)}`,
      };
    }
    return { ok: true, entry };
  }

  /** 原子写入缩略图（先写临时文件再 rename） */
  writeThumb(id: string, data: Buffer): boolean {
    const p = this.thumbPathOf(id);
    if (!p) return false;
    fs.mkdirSync(path.dirname(p), { recursive: true });
    const tmp = `${p}.${process.pid}.${crypto.randomBytes(4).toString('hex')}.tmp`;
    fs.writeFileSync(tmp, data);
    fs.renameSync(tmp, p);
    return true;
  }

  getById(id: string): SyncFileInfo | null {
    for (const f of this.files.values()) {
      if (f.id === id) return f;
    }
    return null;
  }

  stats(): { fileCount: number; totalBytes: number } {
    let fileCount = 0;
    let totalBytes = 0;
    for (const f of this.files.values()) {
      if (!this.isAvailable(f)) continue;
      fileCount += 1;
      totalBytes += f.size || 0;
    }
    return { fileCount, totalBytes };
  }

  /** 在年/月目录下为文件名找一个不冲突的相对路径（统一 / 分隔） */
  private allocateRelPath(name: string, mtime: number): string {
    const folder = dateFolder(mtime);
    const safe = sanitizeFileName(name);
    const ext = path.extname(safe);
    const stem = ext ? safe.slice(0, -ext.length) : safe;
    const taken = new Set([...this.files.values()].map((f) => f.relPath));
    for (let i = 0; i < 10000; i += 1) {
      const candidate = `${stem}${i === 0 ? '' : ` (${i})`}${ext}`;
      const rel = folder ? `${folder}/${candidate}` : candidate;
      if (!taken.has(rel) && !fs.existsSync(path.join(this.root, ...rel.split('/')))) return rel;
    }
    return `${folder ? `${folder}/` : ''}${crypto.randomBytes(6).toString('hex')}${ext}`;
  }

  private persistIndex(): Promise<void> {
    const snapshot: SyncIndexFile = { version: 1, files: Object.fromEntries(this.files) };
    this.saveChain = this.saveChain
      .catch(() => undefined)
      .then(() => {
        atomicWriteJson(indexPath(this.root), snapshot);
      });
    return this.saveChain;
  }

  /**
   * 把上传完成的临时文件归档为正式备份。
   * - 若 sha256 已存在：丢弃临时文件，直接返回已有条目（existed=true）
   * - 否则在同文件系统内 rename 到 年/月 目录，更新索引并落盘
   */
  async finalize(partPath: string, meta: Omit<SyncFileInfo, 'id' | 'relPath' | 'backedUpAt'>): Promise<{ existed: boolean; entry: SyncFileInfo }> {
    const existing = this.files.get(meta.sha256);
    if (existing && this.isAvailable(existing)) {
      try {
        fs.rmSync(partPath, { force: true });
      } catch {
        /* ignore */
      }
      return { existed: true, entry: existing };
    }
    if (existing) {
      // A previously indexed file was removed from disk directly: drop the stale
      // index entry and thumbnail so this upload can restore the content.
      this.files.delete(existing.sha256);
      const staleThumb = this.thumbPathOf(existing.id);
      if (staleThumb) {
        try {
          fs.rmSync(staleThumb, { force: true });
        } catch {
          /* ignore */
        }
      }
      try {
        await this.persistIndex();
      } catch {
        /* the new finalize below persists the index again */
      }
    }

    const relPath = this.allocateRelPath(meta.name, meta.mtime);
    const dest = path.join(this.root, ...relPath.split('/'));
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    try {
      fs.renameSync(partPath, dest);
    } catch (err) {
      // 跨设备（备份目录与临时目录理论上同目录，这里只兜底 EXDEV）改为复制后删除
      if ((err as NodeJS.ErrnoException).code === 'EXDEV') {
        fs.copyFileSync(partPath, dest);
        fs.rmSync(partPath, { force: true });
      } else {
        throw err;
      }
    }

    const entry: SyncFileInfo = {
      ...meta,
      name: sanitizeFileName(meta.name),
      id: crypto.randomUUID(),
      relPath,
      backedUpAt: Date.now(),
    };
    this.files.set(entry.sha256, entry);
    await this.persistIndex();
    return { existed: false, entry };
  }
}

export { BackupStore, sanitizeFileName, dateFolder, sha256File, atomicWriteJson, metaDir, uploadsDir, thumbsDir, indexPath, mediaKindOf, META_DIR };
