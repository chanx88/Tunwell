'use strict';
/**
 * 生成应用图标资源（纯 Node 绘制，无第三方依赖）
 * 用法: node scripts/gen-tray-icon.cjs   （或 npm run icons）
 * 产出（resources/icons/）:
 *   trayTemplate.png / trayTemplate@2x.png  macOS 菜单栏模板图（黑色 + alpha，自动适配浅/深色）
 *   tray.png / tray@2x.png                  Windows / Linux 托盘彩色图标
 *   icon.png                                512x512 应用图标（electron-builder 自动转 icns/ico）
 */
const fs = require('node:fs');
const path = require('node:path');
const zlib = require('node:zlib');

const ROOT = path.resolve(__dirname, '..');
const OUT_DIR = path.join(ROOT, 'resources', 'icons');

const CRC_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[n] = c >>> 0;
  }
  return t;
})();

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

function chunk(type, data) {
  const len = Buffer.alloc(4);
  len.writeUInt32BE(data.length, 0);
  const typeBuf = Buffer.from(type, 'ascii');
  const crcBuf = Buffer.alloc(4);
  crcBuf.writeUInt32BE(crc32(Buffer.concat([typeBuf, data])), 0);
  return Buffer.concat([len, typeBuf, data, crcBuf]);
}

function encodePng(width, height, rgba) {
  const sig = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 6; // RGBA
  ihdr[10] = 0;
  ihdr[11] = 0;
  ihdr[12] = 0;

  const stride = width * 4;
  const raw = Buffer.alloc((stride + 1) * height);
  for (let y = 0; y < height; y++) {
    raw[y * (stride + 1)] = 0; // filter: none
    rgba.copy(raw, y * (stride + 1) + 1, y * stride, (y + 1) * stride);
  }
  const idat = zlib.deflateSync(raw, { level: 9 });
  return Buffer.concat([sig, chunk('IHDR', ihdr), chunk('IDAT', idat), chunk('IEND', Buffer.alloc(0))]);
}

// 向上箭头（单位坐标 0..1），寓意"出站隧道"
function insideArrow(x, y) {
  const stem = Math.abs(x - 0.5) <= 0.085 && y >= 0.44 && y <= 0.72;
  const headHalf = 0.2;
  const apex = 0.24;
  const base = 0.48;
  const head = y >= apex && y <= base && Math.abs(x - 0.5) <= ((y - apex) / (base - apex)) * headHalf;
  return stem || head;
}

function insideRoundedRect(x, y, radius) {
  const dx = Math.max(radius - x, 0, x - (1 - radius));
  const dy = Math.max(radius - y, 0, y - (1 - radius));
  return dx * dx + dy * dy <= radius * radius;
}

/**
 * 绘制图标
 * @param {number} size 边长
 * @param {{ shape: 'circle'|'rounded', bg: [r,g,b]|null, fg: [r,g,b] }} style bg 为 null 时只输出黑色模板
 */
function drawIcon(size, style) {
  const SS = size >= 256 ? 4 : 8;
  const rgba = Buffer.alloc(size * size * 4);
  const [fr, fg, fb] = style.fg;
  const [br, bg, bb] = style.bg || [0, 0, 0];
  const radius = 0.46;

  for (let py = 0; py < size; py++) {
    for (let px = 0; px < size; px++) {
      let cover = 0;
      let fgHit = 0;
      for (let sy = 0; sy < SS; sy++) {
        for (let sx = 0; sx < SS; sx++) {
          const x = (px + (sx + 0.5) / SS) / size;
          const y = (py + (sy + 0.5) / SS) / size;
          const inside =
            style.shape === 'circle'
              ? (x - 0.5) ** 2 + (y - 0.5) ** 2 <= radius * radius
              : insideRoundedRect(x, y, 0.22);
          if (!inside) continue;
          cover++;
          if (insideArrow(x, y)) fgHit++;
        }
      }
      const total = SS * SS;
      const alpha = Math.round((cover / total) * 255);
      const fgRatio = cover ? fgHit / cover : 0;
      const off = (py * size + px) * 4;
      // 颜色按箭头覆盖率在背景色/前景色之间混合
      rgba[off] = Math.round(br + (fr - br) * fgRatio);
      rgba[off + 1] = Math.round(bg + (fg - bg) * fgRatio);
      rgba[off + 2] = Math.round(bb + (fb - bb) * fgRatio);
      rgba[off + 3] = alpha;
    }
  }
  return encodePng(size, size, rgba);
}

fs.mkdirSync(OUT_DIR, { recursive: true });

const TEMPLATE = { shape: 'circle', bg: null, fg: [0, 0, 0] };
const COLORED = { shape: 'circle', bg: [47, 111, 237], fg: [255, 255, 255] };
const APP_ICON = { shape: 'rounded', bg: [47, 111, 237], fg: [255, 255, 255] };

const files = [
  ['trayTemplate.png', 16, TEMPLATE],
  ['trayTemplate@2x.png', 32, TEMPLATE],
  ['tray.png', 32, COLORED],
  ['tray@2x.png', 64, COLORED],
  ['icon.png', 512, APP_ICON],
];

for (const [name, size, style] of files) {
  fs.writeFileSync(path.join(OUT_DIR, name), drawIcon(size, style));
  console.log('生成', path.join('resources/icons', name), `${size}x${size}`);
}

/* ---------- Windows .ico（PNG 压缩条目，electron-builder 无需在线转换） ---------- */
function buildIco(pngList) {
  const count = pngList.length;
  const header = Buffer.alloc(6);
  header.writeUInt16LE(0, 0);
  header.writeUInt16LE(1, 2);
  header.writeUInt16LE(count, 4);
  const entries = [];
  let offset = 6 + 16 * count;
  for (const { size, data } of pngList) {
    const e = Buffer.alloc(16);
    e[0] = size >= 256 ? 0 : size;
    e[1] = size >= 256 ? 0 : size;
    e[2] = 0;
    e[3] = 0;
    e.writeUInt16LE(1, 4);
    e.writeUInt16LE(32, 6);
    e.writeUInt32LE(data.length, 8);
    e.writeUInt32LE(offset, 12);
    offset += data.length;
    entries.push(e);
  }
  return Buffer.concat([header, ...entries, ...pngList.map((p) => p.data)]);
}

const icoSizes = [16, 24, 32, 48, 64, 128, 256];
const ico = buildIco(icoSizes.map((size) => ({ size, data: drawIcon(size, APP_ICON) })));
fs.writeFileSync(path.join(OUT_DIR, 'icon.ico'), ico);
console.log('生成', path.join('resources/icons', 'icon.ico'), `(${icoSizes.join('/')})`);

/* ---------- macOS .icns（用系统自带 iconutil；非 macOS 或缺少工具时跳过） ---------- */
const { execFileSync } = require('node:child_process');
const os = require('node:os');

function buildIcns() {
  if (process.platform !== 'darwin') return false;
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'tunwell-icns-'));
  try {
    const iconset = path.join(tmp, 'AppIcon.iconset');
    fs.mkdirSync(iconset, { recursive: true });
    const specs = [
      ['icon_16x16.png', 16],
      ['icon_16x16@2x.png', 32],
      ['icon_32x32.png', 32],
      ['icon_32x32@2x.png', 64],
      ['icon_128x128.png', 128],
      ['icon_128x128@2x.png', 256],
      ['icon_256x256.png', 256],
      ['icon_256x256@2x.png', 512],
      ['icon_512x512.png', 512],
      ['icon_512x512@2x.png', 1024],
    ];
    for (const [name, size] of specs) {
      fs.writeFileSync(path.join(iconset, name), drawIcon(size, APP_ICON));
    }
    execFileSync('iconutil', ['-c', 'icns', iconset, '-o', path.join(OUT_DIR, 'icon.icns')], { stdio: 'ignore' });
    return true;
  } catch (err) {
    console.warn('跳过 icon.icns 生成（iconutil 不可用）:', err.message);
    return false;
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

if (buildIcns()) console.log('生成', path.join('resources/icons', 'icon.icns'));
