'use strict';
/**
 * 演示用本地服务：网站 :5173、API :3000
 * 用法: node scripts/demo-services.cjs
 */
const http = require('node:http');

const site = http.createServer((req, res) => {
  res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
  res.end(`<!doctype html><html><head><meta charset="utf-8"><title>Demo Site</title>
<style>body{font-family:-apple-system,sans-serif;background:#0f1115;color:#e7eaf1;display:flex;height:100vh;margin:0;align-items:center;justify-content:center;flex-direction:column}
h1{font-size:28px;margin:0 0 8px}p{color:#8b93a7}</style></head>
<body><h1>🏠 家庭服务器 · 网站服务</h1><p>通过 Cloudflare Quick Tunnel 从公网访问成功</p>
<p>当前时间: ${new Date().toLocaleString('zh-CN')}</p></body></html>`);
});

const api = http.createServer((req, res) => {
  res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(
    JSON.stringify(
      {
        ok: true,
        service: 'api',
        path: req.url,
        time: new Date().toISOString(),
        forwardedFor: req.headers['x-forwarded-for'] || null,
      },
      null,
      2
    )
  );
});

site.listen(5173, '127.0.0.1', () => console.log('网站服务: http://127.0.0.1:5173'));
api.listen(3000, '127.0.0.1', () => console.log('API 服务: http://127.0.0.1:3000/api'));
