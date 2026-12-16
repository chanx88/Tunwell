'use strict';

import http from 'node:http';
import httpProxy from 'http-proxy';
import type { Route } from './types';

const MAX_PORT_ATTEMPTS = 20;

function splitUrl(url: string) {
  const i = url.indexOf('?');
  if (i === -1) return [url, ''];
  return [url.slice(0, i), url.slice(i)];
}

/**
 * 按最长前缀匹配路由。
 * 返回 { route, prefix }，prefix 为命中时被消耗掉的路由前缀（'/' 路由为空串）。
 */
function matchRoute(url: string, routes: Route[]): { route: Route; prefix: string; pathname: string; search: string } | null {
  const [pathname, search] = splitUrl(url);
  for (const route of routes) {
    if (route.path === '/') return { route, prefix: '', pathname, search };
    const p = route.path;
    if (pathname === p || pathname.startsWith(p + '/')) {
      return { route, prefix: p, pathname, search };
    }
  }
  return null;
}

function rewriteUrl(req: http.IncomingMessage, match: NonNullable<ReturnType<typeof matchRoute>>) {
  if (!match.route.stripPrefix || !match.prefix) return;
  const rest = match.pathname.slice(match.prefix.length) || '/';
  req.url = rest + match.search;
}

function listenWithRetry(server: http.Server, port: number, attemptsLeft: number): Promise<number> {
  return new Promise((resolve, reject) => {
    const onError = (err: NodeJS.ErrnoException) => {
      if (err.code === 'EADDRINUSE' && attemptsLeft > 0) {
        resolve(listenWithRetry(server, port + 1, attemptsLeft - 1));
      } else {
        reject(err);
      }
    };
    server.once('error', onError);
    server.listen(port, '127.0.0.1', () => {
      server.removeListener('error', onError);
      resolve(port);
    });
  });
}

/**
 * 启动本地反向代理
 * @param {{ port: number, routes: Array<{path:string,target:string,stripPrefix:boolean}>, onLog?: (msg: string) => void }} opts
 * @returns {Promise<{ port: number, close: () => void }>}
 */
async function startProxy({ port, routes, onLog }: { port: number; routes: Route[]; onLog?: (msg: string) => void }): Promise<{ port: number; close: () => void }> {
  const sorted = [...routes]
    .filter((r) => r.path && r.target)
    .sort((a, b) => b.path.length - a.path.length);

  const proxy = httpProxy.createProxyServer({
    xfwd: true,
    ws: true,
    // 把 Host 改写为目标服务地址（原始 Host 仍通过 X-Forwarded-Host 传递）。
    // 否则 Vite dev server / Next.js / Django 等会因 Host 校验拦截 *.trycloudflare.com 域名。
    changeOrigin: true,
    proxyTimeout: 0,
    timeout: 0,
  });

  proxy.on('error', (err: NodeJS.ErrnoException, req: any, res: any) => {
    onLog?.(`[proxy] ${req?.url || ''} -> ${err.code || err.message}`);
    if (res && typeof res.writeHead === 'function' && !res.headersSent) {
      res.writeHead(502, { 'Content-Type': 'text/plain; charset=utf-8' });
      res.end(`502 Bad Gateway: ${err.code || err.message}`);
    } else if (res && typeof res.destroy === 'function') {
      res.destroy();
    }
  });

  const server = http.createServer((req, res) => {
    const match = matchRoute(req.url || '/', sorted);
    if (!match) {
      res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
      res.end(`404 Not Found: no route for ${req.url}`);
      return;
    }
    rewriteUrl(req, match);
    proxy.web(req, res, { target: match.route.target });
  });

  // WebSocket 透传（Vite HMR / 实时推送）
  server.on('upgrade', (req, socket, head) => {
    const match = matchRoute(req.url || '/', sorted);
    if (!match) {
      socket.destroy();
      return;
    }
    rewriteUrl(req, match);
    proxy.ws(req, socket, head, { target: match.route.target });
  });

  server.on('clientError', (err: Error, socket: import('node:net').Socket) => {
    if (socket.writable) socket.end('HTTP/1.1 400 Bad Request\r\n\r\n');
  });

  const actualPort = await listenWithRetry(server, port, MAX_PORT_ATTEMPTS);
  onLog?.(`[proxy] 本地反代已启动 http://127.0.0.1:${actualPort}，共 ${sorted.length} 条路由`);

  let closed = false;
  const close = () => {
    if (closed) return;
    closed = true;
    try {
      server.closeAllConnections?.();
      server.close();
      proxy.close();
    } catch {
      /* ignore */
    }
    onLog?.(`[proxy] 本地反代已停止`);
  };

  return { port: actualPort, close };
}

export { startProxy, matchRoute };
