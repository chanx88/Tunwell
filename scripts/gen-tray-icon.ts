'use strict';
/**
 * 生成「相坞 · Dockwell」品牌图标资源（纯 Node，无第三方依赖）
 * 用法: npm run icons
 *
 * 源图: resources/dockwell-icon-1024.png（暖橙渐变圆角方块 + 房子/照片/港湾图形）
 * 产出:
 *   resources/icons/icon.png                512x512 应用图标（Linux / 窗口）
 *   resources/icons/icon.icns               macOS 应用图标（需 macOS iconutil）
 *   resources/icons/icon.ico                Windows 应用图标（多尺寸 PNG 内嵌）
 *   resources/icons/tray.png / tray@2x.png  Windows / Linux 托盘彩色图标
 *   resources/icons/trayTemplate*.png       macOS 菜单栏模板图（黑色 + alpha）
 *   mobile/android/app/src/main/res/mipmap-*\/ic_launcher.png  Android 各密度图标
 */
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import os from 'node:os';
import { execFileSync } from 'node:child_process';

const ROOT = path.resolve(__dirname, '..');
const OUT_DIR = path.join(ROOT, 'resources', 'icons');
const SRC_ICON = path.join(ROOT, 'resources', 'dockwell-icon-1024.png');
const ANDROID_RES = path.join(ROOT, 'mobile', 'android', 'app', 'src', 'main', 'res');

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
    Buffer.from(rgba.buffer, rgba.byteOffset + y * stride, stride).copy(raw, y * (stride + 1) + 1);
  }
  const idat = zlib.deflateSync(raw, { level: 9 });
  return Buffer.concat([sig, chunk('IHDR', ihdr), chunk('IDAT', idat), chunk('IEND', Buffer.alloc(0))]);
}

function paeth(a, b, c) {
  const p = a + b - c;
  const pa = Math.abs(p - a);
  const pb = Math.abs(p - b);
  const pc = Math.abs(p - c);
  if (pa <= pb && pa <= pc) return a;
  if (pb <= pc) return b;
  return c;
}

/** 解码 8-bit RGB / RGBA / 灰度 PNG（非隔行），返回 RGBA 字节数组 */
function decodePng(buf) {
  const sig = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
  for (let i = 0; i < sig.length; i++) {
    if (buf[i] !== sig[i]) throw new Error('不是有效的 PNG 文件');
  }
  let width = 0;
  let height = 0;
  let bitDepth = 8;
  let colorType = 6;
  let interlace = 0;
  const idats = [];
  let off = 8;
  while (off + 8 <= buf.length) {
    const len = buf.readUInt32BE(off);
    const type = buf.toString('ascii', off + 4, off + 8);
    const data = buf.subarray(off + 8, off + 8 + len);
    if (type === 'IHDR') {
      width = data.readUInt32BE(0);
      height = data.readUInt32BE(4);
      bitDepth = data[8];
      colorType = data[9];
      interlace = data[12];
    } else if (type === 'IDAT') {
      idats.push(data);
    } else if (type === 'IEND') {
      break;
    }
    off += 12 + len;
  }
  if (bitDepth !== 8 || interlace !== 0) throw new Error(`暂不支持 bitDepth=${bitDepth} interlace=${interlace} 的 PNG`);
  const channels = colorType === 6 ? 4 : colorType === 2 ? 3 : colorType === 4 ? 2 : colorType === 0 ? 1 : 0;
  if (!channels) throw new Error(`不支持的 PNG colorType=${colorType}`);
  const raw = zlib.inflateSync(Buffer.concat(idats));
  const bpp = channels;
  const stride = width * bpp;
  const pixels = new Uint8Array(width * height * bpp);
  let pos = 0;
  for (let y = 0; y < height; y++) {
    const filter = raw[pos++];
    const rowStart = y * stride;
    const prevStart = (y - 1) * stride;
    for (let x = 0; x < stride; x++) {
      const rawByte = raw[pos++];
      const a = x >= bpp ? pixels[rowStart + x - bpp] : 0;
      const b = y > 0 ? pixels[prevStart + x] : 0;
      const c = x >= bpp && y > 0 ? pixels[prevStart + x - bpp] : 0;
      let val;
      if (filter === 0) val = rawByte;
      else if (filter === 1) val = rawByte + a;
      else if (filter === 2) val = rawByte + b;
      else if (filter === 3) val = rawByte + ((a + b) >> 1);
      else if (filter === 4) val = rawByte + paeth(a, b, c);
      else throw new Error(`未知 PNG filter=${filter}`);
      pixels[rowStart + x] = val & 0xff;
    }
  }
  const rgba = new Uint8Array(width * height * 4);
  for (let i = 0; i < width * height; i++) {
    const o = i * 4;
    if (channels === 4) {
      rgba[o] = pixels[i * 4];
      rgba[o + 1] = pixels[i * 4 + 1];
      rgba[o + 2] = pixels[i * 4 + 2];
      rgba[o + 3] = pixels[i * 4 + 3];
    } else if (channels === 3) {
      rgba[o] = pixels[i * 3];
      rgba[o + 1] = pixels[i * 3 + 1];
      rgba[o + 2] = pixels[i * 3 + 2];
      rgba[o + 3] = 255;
    } else if (channels === 2) {
      rgba[o] = rgba[o + 1] = rgba[o + 2] = pixels[i * 2];
      rgba[o + 3] = pixels[i * 2 + 1];
    } else {
      rgba[o] = rgba[o + 1] = rgba[o + 2] = pixels[i];
      rgba[o + 3] = 255;
    }
  }
  return { width, height, data: rgba };
}

/** 高质量面积平均缩放（预乘 alpha，避免透明边缘发黑） */
function resize(src, sw, sh, dw, dh) {
  const out = new Uint8Array(dw * dh * 4);
  const scaleX = sw / dw;
  const scaleY = sh / dh;
  for (let y = 0; y < dh; y++) {
    const y0 = y * scaleY;
    const y1 = Math.min(sh, (y + 1) * scaleY);
    for (let x = 0; x < dw; x++) {
      const x0 = x * scaleX;
      const x1 = Math.min(sw, (x + 1) * scaleX);
      let r = 0;
      let g = 0;
      let b = 0;
      let a = 0;
      let wsum = 0;
      for (let sy = Math.floor(y0); sy < Math.ceil(y1); sy++) {
        const wy = Math.min(sy + 1, y1) - Math.max(sy, y0);
        if (wy <= 0) continue;
        for (let sx = Math.floor(x0); sx < Math.ceil(x1); sx++) {
          const wx = Math.min(sx + 1, x1) - Math.max(sx, x0);
          if (wx <= 0) continue;
          const w = wx * wy;
          const i = (sy * sw + sx) * 4;
          const al = src[i + 3] / 255;
          r += src[i] * al * w;
          g += src[i + 1] * al * w;
          b += src[i + 2] * al * w;
          a += al * w;
          wsum += w;
        }
      }
      const o = (y * dw + x) * 4;
      if (a > 0 && wsum > 0) {
        out[o] = Math.round(r / a);
        out[o + 1] = Math.round(g / a);
        out[o + 2] = Math.round(b / a);
        out[o + 3] = Math.round((a / wsum) * 255);
      }
    }
  }
  return out;
}

/** 裁掉源图四周白边（按高饱和橙色方块定界），并把圆角外的白底变成透明 */
function prepareMaster(src) {
  const { width, height, data } = src;
  let minX = width;
  let minY = height;
  let maxX = -1;
  let maxY = -1;
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const i = (y * width + x) * 4;
      const r = data[i];
      const g = data[i + 1];
      const b = data[i + 2];
      const sat = Math.max(r, g, b) - Math.min(r, g, b);
      if (sat > 40 && Math.min(r, g, b) < 235) {
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
      }
    }
  }
  if (maxX < 0) throw new Error('未能识别源图图标边界');
  const w = maxX - minX + 1;
  const h = maxY - minY + 1;
  const side = Math.max(w, h);
  const cx = (minX + maxX + 1) / 2;
  const cy = (minY + maxY + 1) / 2;
  const left = Math.round(cx - side / 2);
  const top = Math.round(cy - side / 2);
  const out = new Uint8Array(side * side * 4);
  for (let y = 0; y < side; y++) {
    for (let x = 0; x < side; x++) {
      const sx = left + x;
      const sy = top + y;
      const o = (y * side + x) * 4;
      if (sx < 0 || sy < 0 || sx >= width || sy >= height) {
        out[o] = out[o + 1] = out[o + 2] = 255;
        out[o + 3] = 255;
      } else {
        const i = (sy * width + sx) * 4;
        out[o] = data[i];
        out[o + 1] = data[i + 1];
        out[o + 2] = data[i + 2];
        out[o + 3] = 255;
      }
    }
  }
  // 从四角 flood fill：与边缘连通的近白像素（圆角外的白底）变透明
  const visited = new Uint8Array(side * side);
  const stack = [0, side - 1, (side - 1) * side, side * side - 1];
  const isWhite = (idx) => {
    const o = idx * 4;
    return Math.min(out[o], out[o + 1], out[o + 2]) >= 236;
  };
  while (stack.length) {
    const idx = stack.pop();
    if (idx < 0 || idx >= side * side || visited[idx]) continue;
    if (!isWhite(idx)) continue;
    visited[idx] = 1;
    out[idx * 4 + 3] = 0;
    const x = idx % side;
    const y = (idx - x) / side;
    if (x > 0) stack.push(idx - 1);
    if (x < side - 1) stack.push(idx + 1);
    if (y > 0) stack.push(idx - side);
    if (y < side - 1) stack.push(idx + side);
  }
  // 圆角边缘抗锯齿：紧邻透明区的浅色像素按亮度做半透明过渡
  for (let y = 0; y < side; y++) {
    for (let x = 0; x < side; x++) {
      const idx = y * side + x;
      if (visited[idx]) continue;
      const o = idx * 4;
      const min = Math.min(out[o], out[o + 1], out[o + 2]);
      if (min < 205) continue;
      let touches = false;
      if (x > 0 && visited[idx - 1]) touches = true;
      if (x < side - 1 && visited[idx + 1]) touches = true;
      if (y > 0 && visited[idx - side]) touches = true;
      if (y < side - 1 && visited[idx + side]) touches = true;
      if (touches) {
        out[o + 3] = Math.max(0, Math.min(255, Math.round(((236 - min) / 31) * 255)));
      }
    }
  }
  return { side, data: out };
}

/** 从彩色图提取 macOS 菜单栏模板图（黑色 + alpha：保留奶油色亮部图形） */
function makeTemplate(side, data) {
  const out = new Uint8Array(side * side * 4);
  for (let i = 0; i < side * side; i++) {
    const o = i * 4;
    if (data[o + 3] === 0) continue;
    const min = Math.min(data[o], data[o + 1], data[o + 2]);
    const alpha = Math.max(0, Math.min(1, (min - 150) / 90));
    out[o] = 0;
    out[o + 1] = 0;
    out[o + 2] = 0;
    out[o + 3] = Math.round(alpha * data[o + 3]);
  }
  return out;
}

function writePng(file, width, height, rgba) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, encodePng(width, height, rgba));
}

function writeIco(file, pngEntries) {
  const header = Buffer.alloc(6);
  header.writeUInt16LE(0, 0);
  header.writeUInt16LE(1, 2);
  header.writeUInt16LE(pngEntries.length, 4);
  const dir = Buffer.alloc(16 * pngEntries.length);
  let offset = 6 + dir.length;
  pngEntries.forEach((entry, i) => {
    const base = i * 16;
    dir[base] = entry.size >= 256 ? 0 : entry.size;
    dir[base + 1] = entry.size >= 256 ? 0 : entry.size;
    dir[base + 2] = 0;
    dir[base + 3] = 0;
    dir.writeUInt16LE(1, base + 4);
    dir.writeUInt16LE(32, base + 6);
    dir.writeUInt32LE(entry.png.length, base + 8);
    dir.writeUInt32LE(offset, base + 12);
    offset += entry.png.length;
  });
  fs.writeFileSync(file, Buffer.concat([header, dir, ...pngEntries.map((e) => e.png)]));
}

function writeIcns(file, master) {
  if (process.platform !== 'darwin') {
    console.log('跳过 icon.icns（仅 macOS 可用 iconutil 生成）');
    return;
  }
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'dockwell-iconset-'));
  const iconset = path.join(tmp, 'icon.iconset');
  fs.mkdirSync(iconset, { recursive: true });
  const specs: [string, number][] = [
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
    const rgba = size === master.side ? master.data : resize(master.data, master.side, master.side, size, size);
    writePng(path.join(iconset, name), size, size, rgba);
  }
  execFileSync('iconutil', ['-c', 'icns', iconset, '-o', file]);
  fs.rmSync(tmp, { recursive: true, force: true });
}

function main() {
  if (!fs.existsSync(SRC_ICON)) throw new Error(`找不到品牌源图：${SRC_ICON}`);
  const src = decodePng(fs.readFileSync(SRC_ICON));
  const master = prepareMaster(src);
  const at = (size) => (size === master.side ? master.data : resize(master.data, master.side, master.side, size, size));
  fs.mkdirSync(OUT_DIR, { recursive: true });

  // 桌面端应用图标
  writePng(path.join(OUT_DIR, 'icon.png'), 512, 512, at(512));
  writeIcns(path.join(OUT_DIR, 'icon.icns'), master);
  writeIco(
    path.join(OUT_DIR, 'icon.ico'),
    [16, 32, 48, 64, 128, 256].map((size) => ({ size, png: encodePng(size, size, at(size)) }))
  );

  // 托盘图标：Windows / Linux 用彩色，macOS 用单色模板
  writePng(path.join(OUT_DIR, 'tray.png'), 32, 32, at(32));
  writePng(path.join(OUT_DIR, 'tray@2x.png'), 64, 64, at(64));
  const template = makeTemplate(master.side, master.data);
  const templateAt = (size) => resize(template, master.side, master.side, size, size);
  writePng(path.join(OUT_DIR, 'trayTemplate.png'), 16, 16, templateAt(16));
  writePng(path.join(OUT_DIR, 'trayTemplate@2x.png'), 32, 32, templateAt(32));

  // Android 启动图标
  const androidSpecs: [string, number][] = [
    ['mipmap-mdpi', 48],
    ['mipmap-hdpi', 72],
    ['mipmap-xhdpi', 96],
    ['mipmap-xxhdpi', 144],
    ['mipmap-xxxhdpi', 192],
  ];
  for (const [dir, size] of androidSpecs) {
    writePng(path.join(ANDROID_RES, dir, 'ic_launcher.png'), size, size, at(size));
  }

  console.log(`源图 ${src.width}x${src.height} → 裁出 ${master.side}x${master.side} 圆角透明母版`);
  console.log('已生成 resources/icons/{icon.png,icon.icns,icon.ico,tray*.png} 与 Android mipmap 图标');
}

main();
