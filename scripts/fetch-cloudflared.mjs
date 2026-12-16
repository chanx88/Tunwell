#!/usr/bin/env node
/**
 * 下载 cloudflared 二进制（支持 macOS / Windows / Linux）
 * 产物: resources/bin/<platform>-<arch>/cloudflared[.exe]
 *
 * 用法:
 *   node scripts/fetch-cloudflared.mjs                    # 当前平台 + 架构
 *   node scripts/fetch-cloudflared.mjs --force            # 强制重新下载
 *   node scripts/fetch-cloudflared.mjs --all              # 下载全部支持的平台（跨平台打包用）
 *   node scripts/fetch-cloudflared.mjs --platform=win32 --arch=x64
 *   node scripts/fetch-cloudflared.mjs --skip-download    # 不下载，仅校验本地已有文件
 */
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync } from 'node:child_process';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const BIN_ROOT = path.join(ROOT, 'resources', 'bin');

const argv = process.argv.slice(2);
const flags = new Set(argv.filter((a) => a.startsWith('--') && !a.includes('=')));
const opts = Object.fromEntries(
  argv
    .filter((a) => a.startsWith('--') && a.includes('='))
    .map((a) => {
      const i = a.indexOf('=');
      return [a.slice(2, i), a.slice(i + 1)];
    })
);
const FORCE = flags.has('--force');
const SKIP_DOWNLOAD = flags.has('--skip-download');
const ALL = flags.has('--all');

const API_URL = 'https://api.github.com/repos/cloudflare/cloudflared/releases/latest';
// 国内直连 GitHub 下载经常超时，按顺序尝试镜像前缀
const MIRRORS = [
  process.env.CLOUDFLARED_MIRROR,
  'https://gh-proxy.com/',
  'https://ghfast.top/',
  'https://ghproxy.net/',
].filter(Boolean);

/**
 * 平台 + 架构 → release 资源名
 * tgz 资源需要解压，其余为可直接使用的原始二进制
 */
const TARGETS = {
  'darwin-arm64': { asset: 'cloudflared-darwin-arm64.tgz', archive: true },
  'darwin-x64': { asset: 'cloudflared-darwin-amd64.tgz', archive: true },
  'linux-x64': { asset: 'cloudflared-linux-amd64', archive: false },
  'linux-arm64': { asset: 'cloudflared-linux-arm64', archive: false },
  'linux-arm': { asset: 'cloudflared-linux-arm', archive: false },
  'linux-ia32': { asset: 'cloudflared-linux-386', archive: false },
  'win32-x64': { asset: 'cloudflared-windows-amd64.exe', archive: false },
  'win32-ia32': { asset: 'cloudflared-windows-386.exe', archive: false },
  'win32-arm64': { asset: 'cloudflared-windows-arm64.exe', archive: false },
};

function log(msg) {
  console.log(`[setup] ${msg}`);
}

function exeName(platform) {
  return platform === 'win32' ? 'cloudflared.exe' : 'cloudflared';
}

function targetDir(platform, arch) {
  return path.join(BIN_ROOT, `${platform}-${arch}`);
}

function binaryPath(platform, arch) {
  return path.join(targetDir(platform, arch), exeName(platform));
}

function verifyBinary(file, platform) {
  if (!fs.existsSync(file)) return null;
  const size = fs.statSync(file).size;
  if (size < 1024 * 1024) return null;
  // 只有当前平台的二进制才能在本机执行校验
  if (platform !== process.platform) return `size ${(size / 1024 / 1024).toFixed(1)}MB（跨平台文件，未执行校验）`;
  try {
    const out = execFileSync(file, ['--version'], { encoding: 'utf8', timeout: 10000 });
    return out.trim().split('\n')[0];
  } catch {
    return null;
  }
}

function printManualHelp(platform, arch, reason) {
  const target = TARGETS[`${platform}-${arch}`];
  const url = `https://github.com/cloudflare/cloudflared/releases/latest/download/${target.asset}`;
  console.error(`[setup] ${reason}`);
  console.error('[setup] 手动兜底方案：');
  console.error(`[setup]   1. 下载: ${url}`);
  console.error(`[setup]   2. 放置到: ${binaryPath(platform, arch)}`);
  if (platform !== 'win32') console.error(`[setup]   3. 执行: chmod +x "${binaryPath(platform, arch)}"`);
  console.error('[setup]   4. 执行: node scripts/fetch-cloudflared.mjs --skip-download');
}

async function downloadBuffer(url, timeoutMs) {
  const res = await fetch(url, {
    headers: { 'User-Agent': 'tunwell-setup' },
    redirect: 'follow',
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (!res.ok) throw new Error(`HTTP ${res.status}`);
  const buf = Buffer.from(await res.arrayBuffer());
  if (buf.length < 1024 * 1024) throw new Error(`下载内容过小 (${buf.length} bytes)`);
  return buf;
}

async function downloadWithFallback(assetUrl) {
  const candidates = [
    { name: 'GitHub 直连', url: assetUrl, timeout: 25000 },
    ...MIRRORS.map((m) => ({ name: `镜像 ${m}`, url: `${m}${assetUrl}`, timeout: 10 * 60 * 1000 })),
  ];
  const errors = [];
  for (const c of candidates) {
    try {
      log(`尝试下载: ${c.name}`);
      const buf = await downloadBuffer(c.url, c.timeout);
      log(`下载成功 (${c.name}): ${(buf.length / 1024 / 1024).toFixed(1)} MB`);
      return buf;
    } catch (err) {
      const reason = err.name === 'TimeoutError' ? '超时' : err.message;
      log(`  ${c.name} 失败: ${reason}`);
      errors.push(`${c.name}: ${reason}`);
    }
  }
  throw new Error(`所有下载源均失败 -> ${errors.join('; ')}`);
}

async function fetchOne(platform, arch, release) {
  const key = `${platform}-${arch}`;
  const target = TARGETS[key];
  if (!target) {
    log(`跳过不支持的平台组合: ${key}`);
    return { ok: false, skipped: true };
  }

  const dest = binaryPath(platform, arch);
  const dir = targetDir(platform, arch);
  const versionFile = path.join(dir, '.cloudflared-version');

  // 已有且可用 → 跳过
  const existing = verifyBinary(dest, platform);
  if (existing && !FORCE) {
    log(`[${key}] 已安装: ${existing}`);
    return { ok: true };
  }

  if (SKIP_DOWNLOAD) {
    if (existing) {
      log(`[${key}] 校验通过: ${existing}`);
      return { ok: true };
    }
    printManualHelp(platform, arch, `[${key}] 未找到可用的 cloudflared 二进制。`);
    return { ok: false };
  }

  // release 为 null 时（API 限流/不可用）退化为 latest/download 直链
  let assetUrl;
  let tagName = release?.tag_name || null;
  if (release) {
    const asset = (release.assets || []).find((a) => a.name === target.asset);
    if (!asset) {
      printManualHelp(platform, arch, `[${key}] Release ${release.tag_name} 中未找到 ${target.asset}`);
      return { ok: false };
    }
    assetUrl = asset.browser_download_url;
    log(`[${key}] 最新版本 ${release.tag_name}，开始下载 ${target.asset} (${(asset.size / 1024 / 1024).toFixed(1)} MB) ...`);
  } else {
    assetUrl = `https://github.com/cloudflare/cloudflared/releases/latest/download/${target.asset}`;
    log(`[${key}] 使用直链下载 ${target.asset} ...`);
  }

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'cloudflared-'));
  try {
    const buf = await downloadWithFallback(assetUrl);
    fs.mkdirSync(dir, { recursive: true });

    if (target.archive) {
      const tgzPath = path.join(tmpDir, target.asset);
      fs.writeFileSync(tgzPath, buf);
      execFileSync('tar', ['-xzf', tgzPath, '-C', tmpDir]);
      const extracted = path.join(tmpDir, 'cloudflared');
      if (!fs.existsSync(extracted)) throw new Error('解压后未找到 cloudflared 文件');
      fs.copyFileSync(extracted, dest);
    } else {
      fs.writeFileSync(dest, buf);
    }
    if (platform !== 'win32') fs.chmodSync(dest, 0o755);

    const version = verifyBinary(dest, platform);
    if (!version) throw new Error('二进制校验失败');
    if (!tagName) {
      // 从 "cloudflared version 2026.12.0 (built ...)" 里提取版本号
      const m = version.match(/version\s+([0-9][^\s(]*)/i);
      if (m) tagName = m[1];
    }
    fs.writeFileSync(versionFile, `${tagName || 'unknown'}\n`);
    log(`[${key}] 安装成功: ${version}`);
    log(`[${key}] 路径: ${dest}`);
    return { ok: true };
  } catch (err) {
    printManualHelp(platform, arch, `[${key}] ${err.message}`);
    return { ok: false };
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

async function main() {
  let wanted;
  if (ALL) {
    wanted = Object.keys(TARGETS).map((k) => {
      const [platform, ...rest] = k.split('-');
      return { platform, arch: rest.join('-') };
    });
  } else if (opts.platform && opts.arch) {
    wanted = [{ platform: opts.platform, arch: opts.arch }];
  } else {
    wanted = [{ platform: process.platform, arch: process.arch }];
  }

  const needNetwork = wanted.some(({ platform, arch }) => FORCE || !verifyBinary(binaryPath(platform, arch), platform));

  let release = null;
  if (needNetwork && !SKIP_DOWNLOAD) {
    log('查询最新版本 ...');
    try {
      const res = await fetch(API_URL, {
        headers: { 'User-Agent': 'tunwell-setup', Accept: 'application/vnd.github+json' },
      });
      if (!res.ok) throw new Error(`GitHub API HTTP ${res.status}`);
      release = await res.json();
      log(`最新版本: ${release.tag_name}`);
    } catch (err) {
      // 匿名 API 有 60 次/小时限制（CI 共享 IP 常被限流），失败时改用 latest/download 直链
      log(`获取版本信息失败（${err.message}），改用 releases/latest/download 直链`);
      release = null;
    }
  }

  const results = [];
  for (const { platform, arch } of wanted) {
    results.push(await fetchOne(platform, arch, release));
  }

  if (results.some((r) => !r.ok && !r.skipped)) process.exitCode = 1;
}

main();
