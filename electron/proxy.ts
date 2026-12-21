'use strict';

import http from 'node:http';
import path from 'node:path';
import httpProxy from 'http-proxy';
import sirv from 'sirv';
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

/**
 * 静态目录路由：把请求路径映射到目录内相对路径，交给 sirv 处理。
 * - 路由前缀总是被剥离（静态目录不存在“前缀穿透”语义），访问 /dist/a.png 对应 dir/a.png
 * - single: index.html 提供 SPA history fallback
 * - 目录穿越检测：规范化后若逃逸到根目录之外直接 403（sirv 自身也有 startsWith 校验，这里再兜一层）
 */
function serveStatic(
  req: http.IncomingMessage,
  res: http.ServerResponse,
  match: NonNullable<ReturnType<typeof matchRoute>>,
  handler: ReturnType<typeof sirv>,
  onLog?: (msg: string) => void
) {
  let rest = match.pathname;
  if (match.prefix && (match.pathname === match.prefix || match.pathname.startsWith(match.prefix + '/'))) {
    rest = match.pathname.slice(match.prefix.length) || '/';
  }
  // 先解码（%2e%2e 等编码穿越在此暴露），再把 Windows 反斜杠统一成 '/'
  let decoded: string;
  try {
    decoded = decodeURIComponent(rest).replace(/\\/g, '/');
  } catch {
    res.writeHead(400, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('400 Bad Request: invalid path encoding');
    return;
  }
  // 任何 '..' 路径段都拒绝——静态资源不需要向上跳转，杜绝一切目录穿越
  if (decoded.split('/').includes('..')) {
    res.writeHead(403, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('403 Forbidden');
    onLog?.(`[static] 拒绝目录穿越: ${req.url}`);
    return;
  }
  const normalized = path.posix.normalize(decoded || '/');
  req.url = normalized + match.search;
  handler(req, res, () => {
    res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
    res.end(`404 Not Found: ${req.url}`);
  });
}

function listenWithRetry(server: http.Server, port: number, attemptsLeft: number): Promise<number> {
  return new Promise((resolve, reject) => {
    const onError = (err: NodeJS.ErrnoException) => {
      if (err.code === 'EADDRINUSE' && port !== 0 && attemptsLeft > 0) {
        resolve(listenWithRetry(server, port + 1, attemptsLeft - 1));
      } else {
        reject(err);
      }
    };
    server.once('error', onError);
    server.listen(port, '127.0.0.1', () => {
      server.removeListener('error', onError);
      const addr = server.address();
      resolve(typeof addr === 'object' && addr ? addr.port : port);
    });
  });
}

/**
 * 启动本地反向代理
 * @param {{ port: number, routes: Array<Route>, onLog?: (msg: string) => void }} opts
 * @returns {Promise<{ port: number, close: () => void }>}
 */
async function startProxy({ port, routes, onLog }: { port: number; routes: Route[]; onLog?: (msg: string) => void }): Promise<{ port: number; close: () => void }> {
  const sorted = [...routes]
    .filter((r) => r.enabled !== false && r.path && (r.type === 'static' ? !!r.dir : !!r.target))
    .sort((a, b) => b.path.length - a.path.length);

  // 每条静态路由预创建一个 sirv handler（含 SPA fallback 与 etag）
  const staticHandlers = new Map<string, ReturnType<typeof sirv>>();
  for (const r of sorted) {
    if (r.type === 'static' && r.dir) {
      staticHandlers.set(
        r.path,
        sirv(r.dir, { single: 'index.html', etag: true, maxAge: 0 })
      );
    }
  }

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
    if (match.route.type === 'static') {
      const handler = staticHandlers.get(match.route.path);
      if (!handler) {
        res.writeHead(404, { 'Content-Type': 'text/plain; charset=utf-8' });
        res.end(`404 Not Found: static dir missing for ${match.route.path}`);
        return;
      }
      serveStatic(req, res, match, handler, onLog);
      return;
    }
    rewriteUrl(req, match);
    proxy.web(req, res, { target: match.route.target });
  });

  // WebSocket 透传（Vite HMR / 实时推送）；静态目录路由无 WS 目标，直接断开
  server.on('upgrade', (req, socket, head) => {
    const match = matchRoute(req.url || '/', sorted);
    if (!match || match.route.type === 'static') {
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
  const staticCount = sorted.filter((r) => r.type === 'static').length;
  onLog?.(`[proxy] 本地反代已启动 http://127.0.0.1:${actualPort}，共 ${sorted.length} 条路由${staticCount ? `（含 ${staticCount} 条静态目录）` : ''}`);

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
