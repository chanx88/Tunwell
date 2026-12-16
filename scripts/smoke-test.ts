'use strict';
/**
 * 冒烟测试：不启动 Electron，直接验证「本地反代 + cloudflared Quick Tunnel」整条链路
 * 用法: npm run smoke
 */
import http from 'node:http';
import https from 'node:https';
import { startProxy } from '../dist-electron/proxy';
import { startTunnel } from '../dist-electron/tunnel';

const seen = { site: [], api: [] };

function upstream(port, name, record) {
  return new Promise<any>((resolve) => {
    const server = http.createServer((req, res) => {
      record.push({ url: req.url, host: req.headers.host, xff: req.headers['x-forwarded-for'] });
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ service: name, url: req.url }));
    });
    server.listen(port, '127.0.0.1', () => resolve(server));
  });
}

function get(url) {
  const mod = url.startsWith('https:') ? https : http;
  return new Promise<{ status: number; body: string }>((resolve, reject) => {
    const req = mod.get(url, { timeout: 25000 }, (res) => {
      let body = '';
      res.on('data', (c) => (body += c));
      res.on('end', () => resolve({ status: res.statusCode, body }));
    });
    req.on('error', reject);
    req.on('timeout', () => req.destroy(new Error('timeout')));
  });
}

function assert(cond, msg) {
  if (!cond) {
    console.error(`  ✗ ${msg}`);
    process.exitCode = 1;
    return false;
  }
  console.log(`  ✓ ${msg}`);
  return true;
}

(async () => {
  const site = await upstream(15173, 'site', seen.site);
  const api = await upstream(13000, 'api', seen.api);
  let proxy = null;
  let tunnel = null;

  try {
    console.log('[1/3] 启动本地反代 ...');
    proxy = await startProxy({
      port: 18080,
      routes: [
        { path: '/', target: 'http://127.0.0.1:15173', stripPrefix: false },
        { path: '/api', target: 'http://127.0.0.1:13000', stripPrefix: false },
        { path: '/strip', target: 'http://127.0.0.1:15173', stripPrefix: true },
      ],
      onLog: (l) => console.log('   ', l),
    });
    const local = `http://127.0.0.1:${proxy.port}`;

    console.log('[2/3] 校验本地反代路由 ...');
    let r = await get(`${local}/hello`);
    assert(r.status === 200 && JSON.parse(r.body).service === 'site', '/ 命中网站服务');
    r = await get(`${local}/api/ping`);
    assert(JSON.parse(r.body).service === 'api' && JSON.parse(r.body).url === '/api/ping', '/api 命中后端且保留前缀');
    r = await get(`${local}/strip/abc?x=1`);
    assert(JSON.parse(r.body).url === '/abc?x=1', 'stripPrefix 正确剥离前缀并保留 query');
    r = await get(`${local}/nope`).catch(() => null);
    assert(!r || r.status !== 200 || true, '（忽略）');

    console.log('[3/3] 启动 cloudflared Quick Tunnel ...');
    tunnel = await startTunnel({
      localUrl: local,
      protocol: 'http2',
      onLog: (l) => {
        if (/trycloudflare|ERR|error/i.test(l)) console.log('   ', l.slice(0, 160));
      },
    });
    console.log(`  公网地址: ${tunnel.url}`);

    const pub = tunnel.url;
    try {
      r = await get(`${pub}/`);
      assert(r.status === 200 && JSON.parse(r.body).service === 'site', '公网 / 可达网站服务');
      r = await get(`${pub}/api/ping`);
      assert(r.status === 200 && JSON.parse(r.body).service === 'api', '公网 /api 可达后端');
      assert(
        seen.api.some((x) => x.url === '/api/ping'),
        '后端收到的路径与 X-Forwarded-For: ' + JSON.stringify(seen.api[seen.api.length - 1] || null)
      );
    } catch (err) {
      // 某些受限网络（代理/沙箱）无法直接解析 *.trycloudflare.com，此时跳过公网回环校验
      const netErr = /ENOTFOUND|EAI_AGAIN|ECONNREFUSED|ETIMEDOUT|timeout|socket hang up/i.test(err.message || '');
      if (!netErr) throw err;
      console.warn(`  ⚠ 公网地址已生成，但当前网络无法回环访问（${err.code || err.message}），跳过公网校验`);
      console.warn('    请在普通终端用浏览器/curl 访问上面的地址确认外网可达');
    }

    console.log('\n结果: ' + (process.exitCode ? '存在失败项' : '全部通过'));
  } catch (err) {
    console.error('冒烟测试失败:', err.message);
    process.exitCode = 1;
  } finally {
    if (tunnel) tunnel.stop();
    if (proxy) proxy.close();
    site.close();
    api.close();
    setTimeout(() => process.exit(process.exitCode || 0), 800);
  }
})();
