'use strict';
/**
 * 离线单元测试：本地反向代理路由逻辑（不依赖 cloudflared / 外网）
 * 用法: npm test
 */
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import { startProxy, matchRoute } from '../dist-electron/proxy';
import type { Route } from '../dist-electron/types';

let failed = 0;
function check(cond: unknown, msg: string) {
  if (cond) {
    console.log(`  ✓ ${msg}`);
  } else {
    failed++;
    console.error(`  ✗ ${msg}`);
  }
}

function route(pathname: string, target: string, stripPrefix = false, enabled = true): Route {
  return { path: pathname, target, dir: '', type: 'proxy', stripPrefix, enabled };
}

function staticRoute(pathname: string, dir: string, enabled = true): Route {
  return { path: pathname, target: '', dir, type: 'static', stripPrefix: false, enabled };
}

function upstream(port: number, name: string) {
  return new Promise<any>((resolve) => {
    const server = http.createServer((req, res) => {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(
        JSON.stringify({
          service: name,
          url: req.url,
          host: req.headers.host,
          xff: req.headers['x-forwarded-for'] || null,
          xfh: req.headers['x-forwarded-host'] || null,
        })
      );
    });
    server.listen(port, '127.0.0.1', () => resolve(server));
  });
}

function get(url: string, headers?: http.OutgoingHttpHeaders) {
  return new Promise<{ status: number; body: string; headers: http.IncomingHttpHeaders }>((resolve, reject) => {
    const req = http.get(url, { timeout: 8000, headers }, (res) => {
      let body = '';
      res.on('data', (c) => (body += c));
      res.on('end', () => resolve({ status: res.statusCode ?? 0, body, headers: res.headers }));
    });
    req.on('error', reject);
    req.on('timeout', () => req.destroy(new Error('timeout')));
  });
}

// 使用原始请求路径（不经 WHATWG URL 规范化），用于验证编码穿越拦截
function getRaw(port: number, rawPath: string, headers?: http.OutgoingHttpHeaders) {
  return new Promise<{ status: number; body: string }>((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, path: rawPath, timeout: 8000, headers }, (res) => {
      let body = '';
      res.on('data', (c) => (body += c));
      res.on('end', () => resolve({ status: res.statusCode ?? 0, body }));
    });
    req.on('error', reject);
    req.on('timeout', () => req.destroy(new Error('timeout')));
    req.end();
  });
}

(async () => {
  console.log('matchRoute 纯函数:');
  const routes = [
    route('/', 'http://127.0.0.1:1'),
    route('/api', 'http://127.0.0.1:2'),
    route('/api/v2', 'http://127.0.0.1:3', true),
  ].sort((a, b) => b.path.length - a.path.length);

  check(matchRoute('/api/v2/users', routes)?.route.target === 'http://127.0.0.1:3', '最长前缀优先：/api/v2 优先于 /api');
  check(matchRoute('/api/ping', routes)?.route.target === 'http://127.0.0.1:2', '/api/ping 命中 /api');
  check(matchRoute('/apix', routes)?.route.target === 'http://127.0.0.1:1', '/apix 不误命中 /api，回落到 /');
  check(matchRoute('/other', routes)?.route.target === 'http://127.0.0.1:1', '未匹配具体前缀时命中 /');
  check(matchRoute('/x', [route('/only', 'http://127.0.0.1:9')]) === null, '无 / 路由时不匹配返回 null');

  const site = await upstream(15181, 'site');
  const api = await upstream(13081, 'api');

  // 准备一个临时静态目录，模拟前端 build 产物
  const staticDir = fs.mkdtempSync(path.join(os.tmpdir(), 'tunwell-static-'));
  fs.writeFileSync(path.join(staticDir, 'index.html'), '<h1>SPA HOME</h1>');
  fs.mkdirSync(path.join(staticDir, 'assets'));
  fs.writeFileSync(path.join(staticDir, 'assets', 'app.js'), 'console.log("ok")');
  fs.mkdirSync(path.join(staticDir, 'sub'));
  fs.writeFileSync(path.join(staticDir, 'sub', 'page.txt'), 'sub page');

  const proxy: any = await startProxy({
    port: 18081,
    routes: [
      route('/', 'http://127.0.0.1:15181'),
      route('/api', 'http://127.0.0.1:13081'),
      route('/strip', 'http://127.0.0.1:15181', true),
      staticRoute('/site', staticDir),
      staticRoute('/static-root', staticDir),
      route('/disabled', 'http://127.0.0.1:13081', false, false),
      staticRoute('/disabled-site', staticDir, false),
    ],
  });

  try {
    console.log('HTTP 转发:');
    const base = `http://127.0.0.1:${proxy.port}`;

    let r = await get(`${base}/hello`);
    let j = JSON.parse(r.body);
    check(r.status === 200 && j.service === 'site', '/ → 网站服务');
    check(j.xff && j.xff.includes('127.0.0.1'), '附加 X-Forwarded-For');
    check(j.host === '127.0.0.1:15181', `Host 改写为目标地址（${j.host}）`);
    check(j.xfh === `127.0.0.1:${proxy.port}`, `原始 Host 保留在 X-Forwarded-Host（${j.xfh}）`);

    r = await get(`${base}/api/ping?x=1`);
    j = JSON.parse(r.body);
    check(j.service === 'api' && j.url === '/api/ping?x=1', '/api → 后端，保留前缀与 query');

    r = await get(`${base}/strip/a/b?k=v`);
    j = JSON.parse(r.body);
    check(j.service === 'site' && j.url === '/a/b?k=v', 'stripPrefix 剥离前缀并保留 query');

    console.log('禁用路由:');
    r = await get(`${base}/disabled/ping`);
    j = JSON.parse(r.body);
    check(j.service === 'site' && j.url === '/disabled/ping', '禁用的 proxy 路由不参与匹配，回落到 /');
    r = await get(`${base}/disabled-site/index.html`);
    check(r.status === 200 && JSON.parse(r.body).service === 'site', '禁用的 static 路由不参与匹配，回落到 /');

    console.log('静态目录:');
    r = await get(`${base}/site/index.html`);
    check(r.status === 200 && r.body.includes('SPA HOME'), '/site/index.html → 静态文件内容');
    check(String(r.headers['content-type'] || '').includes('html'), `静态文件 MIME 正确（${r.headers['content-type']}）`);

    r = await get(`${base}/site/assets/app.js`);
    check(r.status === 200 && r.body.includes('console.log'), '/site/assets/app.js → 子目录静态资源');

    r = await get(`${base}/site/sub/page.txt`);
    check(r.status === 200 && r.body.includes('sub page'), '/site 下多级子目录可访问');

    // SPA fallback：不存在的 html 路由回退到 index.html
    r = await get(`${base}/site/foo/bar`, { accept: 'text/html' });
    check(r.status === 200 && r.body.includes('SPA HOME'), 'SPA history fallback 到 index.html');

    // 目录穿越：用原始请求行发送编码路径（避免 http 客户端 URL 规范化）验证服务端拦截
    let raw = await getRaw(proxy.port, '/site/%2e%2e/%2e%2e/etc/passwd', { accept: 'text/html' });
    check(raw.status === 403, `编码目录穿越被拒绝（status=${raw.status}）`);

    // Windows 反斜杠穿越（%5C = 反斜杠）也应被拦截
    raw = await getRaw(proxy.port, '/site/%2e%2e%5cetc%5cpasswd', { accept: 'text/html' });
    check(raw.status === 403, `反斜杠目录穿越被拒绝（status=${raw.status}）`);

    // 静态目录后缀为未知资源时（非 html）返回 404，不误回退
    r = await get(`${base}/site/no-such.js`);
    check(r.status === 404, `缺失的静态资源返回 404（status=${r.status}）`);

    // 端口占用自动顺延
    const proxy2: any = await startProxy({
      port: 18081,
      routes: [route('/', 'http://127.0.0.1:15181')],
    });
    check(proxy2.port === 18082, `端口被占用自动顺延（${proxy2.port}）`);
    proxy2.close();
  } finally {
    proxy.close();
    site.close();
    api.close();
    try {
      fs.rmSync(staticDir, { recursive: true, force: true });
    } catch {
      /* ignore */
    }
  }

  console.log(failed ? `\n失败 ${failed} 项` : '\n全部通过');
  setTimeout(() => process.exit(failed ? 1 : 0), 300);
})();
