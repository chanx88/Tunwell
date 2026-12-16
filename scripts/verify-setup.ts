'use strict';
/**
 * 校验 cloudflared 二进制能被正确解析并执行（CI 与本地排障用）
 * 用法: npm run verify
 */
import { execFileSync } from 'node:child_process';
import { resolveBinary, resourceRoot } from '../dist-electron/tunnel';

const bin = resolveBinary();
if (!bin) {
  console.error('[verify] 未找到 cloudflared，请先运行: npm run setup');
  process.exit(1);
}

try {
  const out = execFileSync(bin, ['--version'], { encoding: 'utf8', timeout: 15000 }).trim();
  console.log('[verify] resourceRoot:', resourceRoot());
  console.log('[verify] binary:', bin);
  console.log('[verify] version:', out.split(/\r?\n/)[0]);
} catch (err) {
  console.error(`[verify] cloudflared 无法执行: ${err.message}`);
  process.exit(1);
}
