'use strict';
/**
 * 离线单元测试：本地反向代理路由逻辑（不依赖 cloudflared / 外网）
 * 用法: npm test
 */
import http from 'node:http';
import { startProxy, matchRoute } from '../dist-electron/proxy';

let failed = 0;
function check(cond, msg) {
  if (cond) {
    console.log(`  ✓ ${msg}`);
  } else {
    failed++;
    console.error(`  ✗ ${msg}`);
  }
}

function upstream(port, name) {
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

function get(url) {
  return new Promise<{ status: number; body: string }>((resolve, reject) => {
    const req = http.get(url, { timeout: 8000 }, (res) => {
      let body = '';
      res.on('data', (c) => (body += c));
      res.on('end', () => resolve({ status: res.statusCode, body }));
    });
    req.on('error', reject);
    req.on('timeout', () => req.destroy(new Error('timeout')));
  });
}

(async () => {
  console.log('matchRoute 纯函数:');
  const routes = [
    { path: '/', target: 'http://127.0.0.1:1', stripPrefix: false },
    { path: '/api', target: 'http://127.0.0.1:2', stripPrefix: false },
    { path: '/api/v2', target: 'http://127.0.0.1:3', stripPrefix: true },
  ].sort((a, b) => b.path.length - a.path.length);

  check(matchRoute('/api/v2/users', routes)?.route.target === 'http://127.0.0.1:3', '最长前缀优先：/api/v2 优先于 /api');
  check(matchRoute('/api/ping', routes)?.route.target === 'http://127.0.0.1:2', '/api/ping 命中 /api');
  check(matchRoute('/apix', routes)?.route.target === 'http://127.0.0.1:1', '/apix 不误命中 /api，回落到 /');
  check(matchRoute('/other', routes)?.route.target === 'http://127.0.0.1:1', '未匹配具体前缀时命中 /');
  check(matchRoute('/x', [{ path: '/only', target: 'http://127.0.0.1:9', stripPrefix: false }]) === null, '无 / 路由时不匹配返回 null');

  const site = await upstream(15181, 'site');
  const api = await upstream(13081, 'api');
  const proxy: any = await startProxy({
    port: 18081,
    routes: [
      { path: '/', target: 'http://127.0.0.1:15181', stripPrefix: false },
      { path: '/api', target: 'http://127.0.0.1:13081', stripPrefix: false },
      { path: '/strip', target: 'http://127.0.0.1:15181', stripPrefix: true },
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

    // 端口占用自动顺延
    const proxy2: any = await startProxy({
      port: 18081,
      routes: [{ path: '/', target: 'http://127.0.0.1:15181', stripPrefix: false }],
    });
    check(proxy2.port === 18082, `端口被占用自动顺延（${proxy2.port}）`);
    proxy2.close();
  } finally {
    proxy.close();
    site.close();
    api.close();
  }

  console.log(failed ? `\n失败 ${failed} 项` : '\n全部通过');
  setTimeout(() => process.exit(failed ? 1 : 0), 300);
})();
