'use strict';
/**
 * 离线单元测试：手机备份服务（同步协议 / 落盘 / 鉴权 / 推送文案），不依赖 cloudflared 与外网
 * 用法: npm test（在 test-proxy 之后执行）
 */
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import crypto from 'node:crypto';
import { startSyncService, INTERNAL_SYNC_PATH } from '../dist-electron/sync-service';
import { sanitizeFileName, dateFolder } from '../dist-electron/sync-store';
import {
  validateFeishuWebhook,
  buildTunnelMessage,
  validateWechatPushConfig,
  buildWechatTemplateData,
  buildWechatTemplateRequest,
  parseWechatTokenResponse,
  parseWechatTemplateSendResponse,
  resetWechatTokenCache,
  sendWechatPush,
} from '../dist-electron/notify';
import { startProxy } from '../dist-electron/proxy';
import { probePublicSync } from '../dist-electron/public-probe';

let failed = 0;
function check(cond: unknown, msg: string) {
  if (cond) {
    console.log(`  ✓ ${msg}`);
  } else {
    failed++;
    console.error(`  ✗ ${msg}`);
  }
}

function sha256(buf: Buffer): string {
  return crypto.createHash('sha256').update(buf).digest('hex');
}

interface Res {
  status: number;
  json: any;
  text: string;
}

function req(
  port: number,
  method: string,
  urlPath: string,
  opts: { token?: string; body?: Buffer | string | object; headers?: Record<string, string | number> } = {}
): Promise<Res> {
  return new Promise((resolve, reject) => {
    const headers: Record<string, string | number> = { ...(opts.headers || {}) };
    let payload: Buffer | null = null;
    if (opts.body !== undefined) {
      if (Buffer.isBuffer(opts.body)) payload = opts.body;
      else if (typeof opts.body === 'string') payload = Buffer.from(opts.body);
      else {
        payload = Buffer.from(JSON.stringify(opts.body));
        headers['Content-Type'] = 'application/json';
      }
      headers['Content-Length'] = payload.length;
    }
    if (opts.token) headers.Authorization = `Bearer ${opts.token}`;
    const r = http.request({ host: '127.0.0.1', port, method, path: urlPath, headers, timeout: 10000 }, (res) => {
      const chunks: Buffer[] = [];
      res.on('data', (c: Buffer) => chunks.push(c));
      res.on('end', () => {
        const text = Buffer.concat(chunks).toString('utf8');
        let json: any = null;
        try {
          json = JSON.parse(text);
        } catch {
          /* 非 JSON */
        }
        resolve({ status: res.statusCode || 0, json, text });
      });
    });
    r.on('error', reject);
    r.on('timeout', () => r.destroy(new Error('timeout')));
    if (payload) r.write(payload);
    r.end();
  });
}

interface RawRes {
  status: number;
  headers: http.IncomingHttpHeaders;
  body: Buffer;
}

/** 发请求并保留原始二进制响应（用于下载原文件 / 缩略图 / Range 测试） */
function reqRaw(
  port: number,
  method: string,
  urlPath: string,
  opts: { token?: string; body?: Buffer | string | object; headers?: Record<string, string | number> } = {}
): Promise<RawRes> {
  return new Promise((resolve, reject) => {
    const headers: Record<string, string | number> = { ...(opts.headers || {}) };
    let payload: Buffer | null = null;
    if (opts.body !== undefined) {
      if (Buffer.isBuffer(opts.body)) payload = opts.body;
      else if (typeof opts.body === 'string') payload = Buffer.from(opts.body);
      else {
        payload = Buffer.from(JSON.stringify(opts.body));
        headers['Content-Type'] = 'application/json';
      }
      headers['Content-Length'] = payload.length;
    }
    if (opts.token) headers.Authorization = `Bearer ${opts.token}`;
    const r = http.request({ host: '127.0.0.1', port, method, path: urlPath, headers, timeout: 10000 }, (res) => {
      const chunks: Buffer[] = [];
      res.on('data', (c: Buffer) => chunks.push(c));
      res.on('end', () => resolve({ status: res.statusCode || 0, headers: res.headers, body: Buffer.concat(chunks) }));
    });
    r.on('error', reject);
    r.on('timeout', () => r.destroy(new Error('timeout')));
    if (payload) r.write(payload);
    r.end();
  });
}

function makeBuffer(size: number, seed: number): Buffer {
  const buf = Buffer.alloc(size);
  for (let i = 0; i < size; i += 1) buf[i] = (i * 31 + seed * 17) & 0xff;
  return buf;
}

const CHUNK = 64 * 1024;

/** 走完整上传流程；返回 init / complete 的响应，便于断言 */
async function upload(
  port: number,
  base: string,
  token: string,
  name: string,
  content: Buffer,
  opts: { sha?: string; mime?: string; mtime?: number; chunk?: number } = {}
) {
  const chunk = opts.chunk ?? CHUNK;
  const sha = opts.sha || sha256(content);
  const init = await req(port, 'POST', `${base}/api/upload/init`, {
    token,
    body: { sha256: sha, size: content.length, name, mtime: opts.mtime ?? Date.UTC(2025, 4, 20, 10, 0, 0), mime: opts.mime || 'image/jpeg' },
  });
  if (init.status !== 200 || init.json.existed) return { init, complete: null as Res | null };
  const sid = init.json.sessionId as string;
  let offset = init.json.offset as number;
  while (offset < content.length) {
    const end = Math.min(content.length, offset + chunk);
    const r = await req(port, 'PUT', `${base}/api/upload/${sid}/chunk?offset=${offset}`, { token, body: content.subarray(offset, end) });
    if (r.status !== 200) throw new Error(`chunk failed at ${offset}: ${r.status} ${r.text}`);
    offset = r.json.received;
  }
  const complete = await req(port, 'POST', `${base}/api/upload/${sid}/complete`, { token, body: {} });
  return { init, complete };
}

(async () => {
  console.log('纯函数:');
  check(sanitizeFileName('../../etc/passwd') === 'passwd', '文件名去掉路径穿越（../../etc/passwd → passwd）');
  check(sanitizeFileName('..\\..\\win\\evil.jpg') === 'evil.jpg', '文件名处理 Windows 反斜杠路径');
  check(sanitizeFileName('a:b*c?.jpg') === 'a_b_c_.jpg', '文件名替换 Windows 非法字符');
  check(sanitizeFileName('CON.jpg') === '_CON.jpg', '文件名规避 Windows 保留设备名');
  check(sanitizeFileName('  ...  ') === 'file', '空文件名回退为 file');
  check(sanitizeFileName('x'.repeat(300) + '.jpg').length <= 150, '超长文件名被截断并保留扩展名');
  const d = dateFolder(Date.UTC(2025, 4, 20, 10, 0, 0));
  check(/^\d{4}\/\d{2}$/.test(d), `按 mtime 归入 年/月 目录（${d}）`);
  check(validateFeishuWebhook('https://open.feishu.cn/open-apis/bot/v2/hook/abc-123') === null, '合法飞书 Webhook 通过校验');
  check(validateFeishuWebhook('https://open.larksuite.com/open-apis/bot/v2/hook/abc-123') === null, '合法 Lark Webhook 通过校验');
  check(validateFeishuWebhook('http://open.feishu.cn/open-apis/bot/v2/hook/abc') !== null, '非 https 的 Webhook 被拒绝');
  check(validateFeishuWebhook('https://evil.example.com/open-apis/bot/v2/hook/abc') !== null, '非飞书域名的 Webhook 被拒绝');
  const msg = buildTunnelMessage({
    publicUrl: 'https://abc-def.trycloudflare.com',
    lanUrls: ['http://192.168.1.5:9527'],
    mode: 'quick',
    serverName: 'OldPC',
    now: Date.UTC(2025, 4, 20, 2, 0, 0),
  });
  check(msg.includes('https://abc-def.trycloudflare.com') && msg.includes('http://192.168.1.5:9527'), '推送文案包含公网与局域网地址');
  check(msg.includes('每次重启隧道都会变化'), '临时域名文案提示地址会变化');
  const msgNamed = buildTunnelMessage({ publicUrl: 'https://tunwell.example.com', lanUrls: [], mode: 'named', now: 0 });
  check(!msgNamed.includes('每次重启隧道都会变化'), '固定域名文案不提示地址变化');

  // 微信推送（个人微信：公众号模板消息，配置一次长期有效）
  const wechatCfg = {
    appId: 'wx1234567890abcdef',
    appSecret: '0123456789abcdef0123456789abcdef',
    openId: 'o6_bmjrPTlm6_2sgVt7hMZOPfL2M',
    templateId: 'abcdEFGH1234567890_-abcdEFGH1234567890',
  };
  check(validateWechatPushConfig(wechatCfg) === null, '合法微信模板消息配置通过校验');
  check(validateWechatPushConfig({ ...wechatCfg, appId: 'bad' }) !== null, 'AppID 格式错误被拒绝');
  check(validateWechatPushConfig({ ...wechatCfg, appSecret: '' }) !== null, '空 AppSecret 被拒绝');
  check(validateWechatPushConfig({ ...wechatCfg, openId: 'bad id' }) !== null, 'OpenID 含空格被拒绝');
  check(validateWechatPushConfig({ ...wechatCfg, templateId: '' }) !== null, '空模板 ID 被拒绝');
  const tplData = buildWechatTemplateData({
    publicUrl: 'https://abc-def.trycloudflare.com',
    lanUrls: ['http://192.168.1.5:9527'],
    mode: 'quick',
    now: Date.UTC(2025, 4, 20, 2, 0, 0),
  });
  check(
    tplData.first.value.includes('临时地址') &&
      tplData.keyword1.value === 'https://abc-def.trycloudflare.com' &&
      tplData.keyword2.value === 'http://192.168.1.5:9527' &&
      tplData.keyword3.value.length > 0 &&
      tplData.remark.value.includes('每次重启隧道都会变化'),
    '模板消息字段包含公网地址、局域网地址、时间与临时地址提示'
  );
  const tplNamed = buildWechatTemplateData({ publicUrl: 'https://tunwell.example.com', lanUrls: [], mode: 'named', now: 0 });
  check(
    !tplNamed.remark.value.includes('每次重启隧道都会变化') && tplNamed.keyword2.value === '未开启',
    '固定域名模板文案不提示地址变化'
  );
  const tplReq = buildWechatTemplateRequest(wechatCfg, 'ACCESS-TOKEN', tplData);
  check(
    tplReq.url === 'https://api.weixin.qq.com/cgi-bin/message/template/send?access_token=ACCESS-TOKEN' &&
      tplReq.body.includes('"touser":"o6_bmjrPTlm6_2sgVt7hMZOPfL2M"') &&
      tplReq.body.includes('"template_id":"abcdEFGH1234567890_-abcdEFGH1234567890"') &&
      tplReq.body.includes('"keyword1":{"value":"https://abc-def.trycloudflare.com"}'),
    '模板消息请求地址与 JSON 正文正确'
  );
  check(parseWechatTokenResponse(200, '{"access_token":"TOK","expires_in":7200}').ok === true, '微信 access_token 响应解析成功');
  const tokErr = parseWechatTokenResponse(200, '{"errcode":40125,"errmsg":"invalid appsecret"}');
  check(tokErr.ok === false && !!tokErr.error?.includes('AppSecret'), 'access_token 失败响应带中文提示');
  check(
    parseWechatTemplateSendResponse(200, '{"errcode":0,"errmsg":"ok","msgid":123}').ok === true,
    '模板消息 errcode=0 视为成功'
  );
  check(
    parseWechatTemplateSendResponse(200, '{"errcode":40001,"errmsg":"invalid credential"}').retryable === true,
    '模板消息 token 失效标记为可重试'
  );
  const sendErr = parseWechatTemplateSendResponse(200, '{"errcode":43004,"errmsg":"require subscribe"}');
  check(
    sendErr.ok === false && sendErr.retryable !== true && !!sendErr.error?.includes('关注'),
    '未关注公众号错误给出中文提示且不重试'
  );

  // mock fetch：验证 access_token 缓存与失效重试
  resetWechatTokenCache();
  const calls: { url: string; body?: string }[] = [];
  let tokenSeq = 0;
  let expiredOnce = false;
  let simulateExpired = false;
  const mockFetch = async (url: string, init?: { body?: string }) => {
    calls.push({ url, body: init?.body });
    if (url.includes('/cgi-bin/token')) {
      tokenSeq += 1;
      return { status: 200, text: async () => JSON.stringify({ access_token: `TOK${tokenSeq}`, expires_in: 7200 }) };
    }
    if (simulateExpired && !expiredOnce) {
      expiredOnce = true;
      return { status: 200, text: async () => JSON.stringify({ errcode: 40001, errmsg: 'invalid credential' }) };
    }
    return { status: 200, text: async () => JSON.stringify({ errcode: 0, errmsg: 'ok' }) };
  };
  const pushOpts = { publicUrl: 'https://abc.trycloudflare.com', lanUrls: [], mode: 'quick' as const, now: 0 };
  const r1 = await sendWechatPush(wechatCfg, pushOpts, mockFetch);
  check(
    r1.ok === true && calls.filter((c) => c.url.includes('/cgi-bin/token')).length === 1,
    '微信模板消息发送成功并获取 access_token'
  );
  const r2 = await sendWechatPush(wechatCfg, pushOpts, mockFetch);
  check(
    r2.ok === true && calls.filter((c) => c.url.includes('/cgi-bin/token')).length === 1,
    '再次发送复用缓存的 access_token（无需重复换取）'
  );
  resetWechatTokenCache();
  calls.length = 0;
  expiredOnce = false;
  simulateExpired = true;
  const r3 = await sendWechatPush(wechatCfg, pushOpts, mockFetch);
  check(
    r3.ok === true &&
      calls.filter((c) => c.url.includes('/cgi-bin/token')).length === 2 &&
      calls.filter((c) => c.url.includes('/message/template/send')).length === 2,
    'access_token 失效时自动重新获取并重试发送'
  );
  resetWechatTokenCache();

  const backupDir = fs.mkdtempSync(path.join(os.tmpdir(), 'tunwell-sync-'));
  const logs: string[] = [];
  const uploaded: string[] = [];
  let svc: any = await startSyncService({
    port: 0,
    host: '127.0.0.1',
    backupDir,
    serverName: 'TestPC',
    version: '1.2.3',
    chunkSize: CHUNK,
    maxChunkSize: CHUNK * 2,
    onLog: (m) => logs.push(m),
    onFileUploaded: (e) => uploaded.push(e.relPath),
  });
  const port: number = svc.port;
  let token = '';

  try {
    console.log('配对与鉴权:');
    let r = await req(port, 'GET', '/api/health');
    check(r.status === 200 && r.json.ok === true && r.json.service === 'tunwell-sync', '健康检查无需鉴权');

    r = await req(port, 'GET', '/api/me');
    check(r.status === 401, '未带 Token 访问 /api/me 返回 401');

    r = await req(port, 'GET', '/api/me', { token: 'not-a-real-token' });
    check(r.status === 401, '伪造 Token 返回 401');

    r = await req(port, 'POST', '/api/pair', { body: { code: '000000', deviceName: 'Pixel 8' } });
    check(r.status === 401 && r.json.code === 'PAIR_EXPIRED', '未生成配对码时配对失败');

    const pair = svc.newPairCode();
    check(/^\d{6}$/.test(pair.code) && pair.expiresAt > Date.now(), '生成 6 位配对码且带过期时间');

    r = await req(port, 'POST', '/api/pair', { body: { code: '000000', deviceName: 'Pixel 8' } });
    check(r.status === 401 && r.json.code === 'PAIR_INVALID', '错误配对码返回 401');

    r = await req(port, 'POST', '/api/pair', { body: { code: pair.code, deviceName: 'Pixel 8' } });
    check(r.status === 200 && typeof r.json.deviceToken === 'string' && r.json.deviceToken.length >= 40, '正确配对码返回设备 Token');
    check(r.json.serverName === 'TestPC' && r.json.chunkSize === CHUNK, '配对响应包含服务器名与分片大小');
    token = r.json.deviceToken;
    const deviceId = r.json.deviceId;

    r = await req(port, 'POST', '/api/pair', { body: { code: pair.code, deviceName: 'Another' } });
    check(r.status === 401, '配对码一次性使用，第二次失效');

    r = await req(port, 'GET', '/api/me', { token });
    check(r.status === 200 && r.json.serverName === 'TestPC' && r.json.version === '1.2.3', '带 Token 访问 /api/me 成功');

    r = await req(port, 'GET', `${INTERNAL_SYNC_PATH}/api/health`);
    check(r.status === 200 && r.json.service === 'tunwell-sync', '备份服务直接收到带 /__tunwell/sync 前缀的请求也能识别');
    r = await req(port, 'GET', `${INTERNAL_SYNC_PATH}/api/me`, { token });
    check(r.status === 200 && r.json.serverName === 'TestPC', '带前缀直接访问 /api/me 成功');
    const pairDirectPrefix = svc.newPairCode();
    r = await req(port, 'POST', `${INTERNAL_SYNC_PATH}/api/pair`, { body: { code: pairDirectPrefix.code, deviceName: 'DirectPrefix' } });
    check(r.status === 200 && typeof r.json.deviceToken === 'string', '隧道直连备份服务端口时带前缀也能配对成功');

    const devicesFile = path.join(backupDir, '.tunwell', 'devices.json');
    const devicesRaw = fs.readFileSync(devicesFile, 'utf8');
    check(!devicesRaw.includes(token), '设备文件不保存 Token 明文（仅存 sha256）');
    check(devicesRaw.includes(sha256(Buffer.from(token))), '设备文件保存的是 Token 的 sha256');

    console.log('分片上传与断点续传:');
    const fileA = makeBuffer(CHUNK * 3 + 1234, 1);
    const shaA = sha256(fileA);
    r = await req(port, 'POST', '/api/upload/init', { token, body: { sha256: 'bad', size: fileA.length, name: 'a.jpg' } });
    check(r.status === 400, '非法 sha256 被拒绝');

    r = await req(port, 'POST', '/api/upload/init', { token, body: { sha256: shaA, size: fileA.length, name: 'IMG_0001.jpg', mtime: Date.UTC(2025, 4, 20, 10, 0, 0), mime: 'image/jpeg' } });
    check(r.status === 200 && r.json.existed === false && r.json.offset === 0 && r.json.chunkSize === CHUNK, 'init 创建上传会话');
    const sidA = r.json.sessionId;

    r = await req(port, 'PUT', `/api/upload/${sidA}/chunk?offset=0`, { token, body: fileA.subarray(0, CHUNK) });
    check(r.status === 200 && r.json.received === CHUNK, '上传第 1 片成功');

    r = await req(port, 'PUT', `/api/upload/${sidA}/chunk?offset=0`, { token, body: fileA.subarray(0, CHUNK) });
    check(r.status === 200 && r.json.received === CHUNK, '重复上传同一分片幂等成功（响应丢失后的重试）');

    r = await req(port, 'PUT', `/api/upload/${sidA}/chunk?offset=${CHUNK * 2}`, { token, body: fileA.subarray(CHUNK * 2, CHUNK * 3) });
    check(r.status === 409 && r.json.received === CHUNK && r.json.code === 'OFFSET_MISMATCH', '跳过分片返回 409 并告知已接收偏移');

    r = await req(port, 'PUT', `/api/upload/${sidA}/chunk?offset=${CHUNK}`, { token, body: fileA.subarray(CHUNK, CHUNK * 2) });
    check(r.status === 200 && r.json.received === CHUNK * 2, '继续上传第 2 片成功');

    r = await req(port, 'POST', `/api/upload/${sidA}/complete`, { token, body: {} });
    check(r.status === 409 && r.json.code === 'INCOMPLETE' && r.json.received === CHUNK * 2, '未传完就 complete 返回 409 INCOMPLETE');

    r = await req(port, 'GET', `/api/upload/${sidA}`, { token });
    check(r.status === 200 && r.json.received === CHUNK * 2 && r.json.size === fileA.length, '查询会话返回断点偏移');

    r = await req(port, 'PUT', `/api/upload/${sidA}/chunk?offset=${CHUNK * 2}`, { token, body: fileA.subarray(CHUNK * 2, CHUNK * 3) });
    check(r.status === 200, '上传第 3 片成功');
    r = await req(port, 'PUT', `/api/upload/${sidA}/chunk?offset=${CHUNK * 3}`, { token, body: fileA.subarray(CHUNK * 3) });
    check(r.status === 200 && r.json.received === fileA.length, '上传最后一片成功');

    r = await req(port, 'POST', `/api/upload/${sidA}/complete`, { token, body: {} });
    check(r.status === 200 && r.json.verified === true && r.json.existed === false, 'complete 校验通过并归档');
    check(typeof r.json.relPath === 'string' && r.json.relPath.endsWith('IMG_0001.jpg'), `落盘路径正确（${r.json.relPath}）`);
    const savedA = path.join(backupDir, ...String(r.json.relPath).split('/'));
    check(fs.existsSync(savedA) && sha256(fs.readFileSync(savedA)) === shaA, '落盘文件内容与 SHA-256 一致');
    check(!fs.existsSync(path.join(backupDir, '.tunwell', 'uploads', `${sidA}.part`)), '完成后临时分片文件被清理');
    check(uploaded.length === 1, 'onFileUploaded 回调触发一次');

    // 响应丢失后的重试：会话已清理，但按 sha256 幂等返回成功，不重复回调、不报错
    r = await req(port, 'POST', `/api/upload/${sidA}/complete`, { token, body: { sha256: shaA } });
    check(r.status === 200 && r.json.verified === true && r.json.existed === true, '已完成文件重复 complete 幂等返回 existed=true');
    check(uploaded.length === 1, '幂等 complete 不重复触发 onFileUploaded');
    r = await req(port, 'POST', `/api/upload/${sidA}/complete`, { token, body: { sha256: 'f'.repeat(64) } });
    check(r.status === 404 && r.json.code === 'SESSION_NOT_FOUND', '会话不存在且 sha256 未命中时仍返回 404');

    r = await req(port, 'POST', '/api/upload/init', { token, body: { sha256: shaA, size: fileA.length, name: 'IMG_0001.jpg' } });
    check(r.status === 200 && r.json.existed === true && r.json.file.relPath.endsWith('IMG_0001.jpg'), '相同内容再次 init 直接命中已有文件（秒传去重）');

    console.log('校验失败与异常:');
    const wrongContent = makeBuffer(1000, 9);
    const fileBad = await upload(port, '', token, 'bad.jpg', wrongContent, { sha: sha256(Buffer.from('something else')) });
    check(fileBad.complete?.status === 409 && fileBad.complete?.json.code === 'CHECKSUM_MISMATCH', 'SHA-256 不一致返回 409 CHECKSUM_MISMATCH');
    check(!fs.existsSync(path.join(backupDir, '.tunwell', 'uploads', `${fileBad.init.json.sessionId}.part`)), '校验失败的临时文件被清理');
    r = await req(port, 'GET', '/api/me', { token });
    check(r.json.fileCount === 1, '校验失败的文件不计入索引');

    console.log('文件名安全与冲突处理:');
    const evil = await upload(port, '', token, '../../evil.jpg', makeBuffer(2000, 2));
    check(evil.complete?.status === 200 && evil.complete.json.relPath.endsWith('/evil.jpg') && !evil.complete.json.relPath.includes('..'), `路径穿越文件名被清洗（${evil.complete?.json.relPath}）`);
    const evilPath = path.resolve(backupDir, ...String(evil.complete.json.relPath).split('/'));
    check(evilPath.startsWith(path.resolve(backupDir) + path.sep), '清洗后的文件仍在备份目录内');

    const dup1 = await upload(port, '', token, 'same.jpg', makeBuffer(3000, 3));
    const dup2 = await upload(port, '', token, 'same.jpg', makeBuffer(3000, 4));
    check(dup1.complete?.status === 200 && dup2.complete?.status === 200, '同名不同内容均可上传');
    check(dup1.complete.json.relPath !== dup2.complete.json.relPath && dup2.complete.json.relPath.includes('same (1).jpg'), `同名文件自动改名（${dup2.complete.json.relPath}）`);

    r = await req(port, 'GET', '/api/files?limit=10', { token });
    check(r.status === 200 && Array.isArray(r.json.files) && r.json.files.length === 4, '文件列表返回全部已备份条目');
    check(r.json.files[0].backedUpAt >= r.json.files[r.json.files.length - 1].backedUpAt, '文件列表按备份时间倒序');

    console.log('经本地代理的内部路由（模拟隧道转发）:');
    const proxy: any = await startProxy({
      port: 0,
      routes: [
        { path: INTERNAL_SYNC_PATH, target: `http://127.0.0.1:${port}`, dir: '', type: 'proxy', stripPrefix: true, enabled: true },
        { path: '/', target: 'http://127.0.0.1:1', dir: '', type: 'proxy', stripPrefix: false, enabled: true },
      ],
    });
    try {
      r = await req(proxy.port, 'GET', `${INTERNAL_SYNC_PATH}/api/health`);
      check(r.status === 200 && r.json.service === 'tunwell-sync', '经代理访问 /__tunwell/sync/api/health 成功');
      r = await req(proxy.port, 'GET', `${INTERNAL_SYNC_PATH}/api/me`, { token });
      check(r.status === 200 && r.json.serverName === 'TestPC', '经代理携带 Token 访问 /api/me 成功');
      const pairViaProxy = svc.newPairCode();
      r = await req(proxy.port, 'POST', `${INTERNAL_SYNC_PATH}/api/pair`, { body: { code: pairViaProxy.code, deviceName: 'PrefixPhone' } });
      check(r.status === 200 && typeof r.json.deviceToken === 'string', '经代理用带 /__tunwell/sync 前缀的地址配对成功');
      const prefixToken = r.json.deviceToken;
      r = await req(proxy.port, 'GET', `${INTERNAL_SYNC_PATH}/api/me`, { token: prefixToken });
      check(r.status === 200 && r.json.serverName === 'TestPC', '前缀配对拿到的 Token 可正常鉴权');
      r = await req(proxy.port, 'POST', `${INTERNAL_SYNC_PATH}/api/upload/init`, { token: prefixToken, body: { sha256: sha256(makeBuffer(64, 9)), size: 64, name: 'prefix.jpg' } });
      check(r.status === 200 && typeof r.json.sessionId === 'string', '经代理用带前缀的地址创建上传会话成功');
      const viaProxy = await upload(proxy.port, INTERNAL_SYNC_PATH, token, 'proxy.jpg', makeBuffer(CHUNK + 500, 5));
      check(viaProxy.complete?.status === 200 && viaProxy.complete.json.verified === true, '经代理完成分片上传与校验');
    } finally {
      proxy.close();
    }

    console.log('服务重启后的断点续传与设备持久化:');
    const fileC = makeBuffer(CHUNK * 2 + 100, 6);
    r = await req(port, 'POST', '/api/upload/init', { token, body: { sha256: sha256(fileC), size: fileC.length, name: 'resume.jpg', mtime: Date.now() } });
    const sidC = r.json.sessionId;
    r = await req(port, 'PUT', `/api/upload/${sidC}/chunk?offset=0`, { token, body: fileC.subarray(0, CHUNK) });
    check(r.status === 200, '重启前上传第 1 片');

    svc.close();
    svc = await startSyncService({ port: 0, host: '127.0.0.1', backupDir, serverName: 'TestPC', version: '1.2.3', chunkSize: CHUNK, maxChunkSize: CHUNK * 2, onLog: (m) => logs.push(m) });
    const port2: number = svc.port;

    r = await req(port2, 'GET', '/api/me', { token });
    check(r.status === 200 && r.json.fileCount === 5, '重启后设备 Token 仍有效且索引已加载');

    r = await req(port2, 'POST', '/api/upload/init', { token, body: { sha256: sha256(fileC), size: fileC.length, name: 'resume.jpg' } });
    check(r.status === 200 && r.json.existed === false && r.json.offset === CHUNK && r.json.sessionId === sidC, '重启后 init 复用未完成会话并返回断点偏移');
    r = await req(port2, 'PUT', `/api/upload/${sidC}/chunk?offset=${CHUNK}`, { token, body: fileC.subarray(CHUNK, CHUNK * 2) });
    check(r.status === 200 && r.json.received === CHUNK * 2, '重启后继续上传第 2 片');
    r = await req(port2, 'PUT', `/api/upload/${sidC}/chunk?offset=${CHUNK * 2}`, { token, body: fileC.subarray(CHUNK * 2) });
    r = await req(port2, 'POST', `/api/upload/${sidC}/complete`, { token, body: {} });
    check(r.status === 200 && r.json.verified === true, '重启后续传完成并校验通过');

    r = await req(port2, 'DELETE', `/api/upload/${sidC}`, { token });
    check(r.status === 404, '已完成的会话被清理，无法再次操作');

    console.log('已备份文件按手机名/型号过滤与查看:');
    const pairB = svc.newPairCode();
    r = await req(port2, 'POST', '/api/pair', { body: { code: pairB.code, deviceName: '第二台手机', deviceModel: 'Xiaomi 14' } });
    check(r.status === 200 && typeof r.json.deviceToken === 'string', '带 deviceModel 的设备配对成功');
    const tokenB = r.json.deviceToken;
    const deviceIdB = r.json.deviceId;
    check(
      svc.getDevices().some((d: any) => d.id === deviceIdB && d.model === 'Xiaomi 14' && d.name === '第二台手机'),
      '设备记录保存手机名称与型号'
    );
    check(logs.some((m) => m.includes('新设备已配对: 第二台手机（Xiaomi 14）')), '配对日志包含手机型号');

    const cleanPair = svc.newPairCode();
    r = await req(port2, 'POST', '/api/pair', { body: { code: cleanPair.code, deviceName: 'Sanitize', deviceModel: `  ${'A'.repeat(80)}\n\t ` } });
    check(r.status === 200, '型号含控制字符/超长时仍可配对');
    const cleanDev = svc.getDevices().find((d: any) => d.id === r.json.deviceId);
    check(cleanDev?.model === 'A'.repeat(60), '手机型号被清洗并截断到 60 字符');

    const fileB1 = await upload(port2, '', tokenB, 'xiaomi1.jpg', makeBuffer(4000, 7));
    const fileB2 = await upload(port2, '', tokenB, 'xiaomi2.jpg', makeBuffer(4100, 8));
    check(fileB1.complete?.status === 200 && fileB2.complete?.status === 200, '第二台设备上传 2 个文件成功');

    r = await req(port2, 'GET', `/api/files?deviceId=${deviceIdB}`, { token });
    check(
      r.status === 200 &&
        r.json.total === 2 &&
        r.json.files.length === 2 &&
        r.json.files.every((f: any) => f.deviceId === deviceIdB && f.deviceName === '第二台手机' && f.deviceModel === 'Xiaomi 14'),
      '按设备过滤只返回该手机的文件并带手机名/型号'
    );
    check(r.json.files.every((f: any) => typeof f.mtime === 'number' && typeof f.fileId === 'string'), '文件条目包含修改时间与文件 ID');

    r = await req(port2, 'GET', `/api/files?deviceId=${deviceId}`, { token });
    check(r.status === 200 && r.json.total === 6 && r.json.files.every((f: any) => f.deviceId === deviceId), '另一台设备的文件数量正确');
    check(r.json.files.every((f: any) => f.deviceModel === ''), '未上报型号的旧设备文件型号为空串而不是 undefined');

    r = await req(port2, 'GET', '/api/files?limit=100', { token });
    const allFiles = r.json.files as any[];
    const page = await req(port2, 'GET', '/api/files?limit=1&offset=1', { token });
    check(
      allFiles.length === 8 &&
        page.status === 200 &&
        page.json.total === 8 &&
        page.json.limit === 1 &&
        page.json.offset === 1 &&
        page.json.files.length === 1,
      '/api/files 支持 limit/offset 分页并返回总数'
    );
    check(page.json.files[0].fileId === allFiles[1].fileId, '分页结果与完整列表顺序一致');

    const listed = svc.listFiles({});
    check(listed.total === 8 && listed.items.length === 8, 'listFiles 句柄返回总数与条目');
    const srcB = listed.sources.find((s: any) => s.deviceId === deviceIdB);
    const srcA = listed.sources.find((s: any) => s.deviceId === deviceId);
    check(
      !!srcB && srcB.deviceName === '第二台手机' && srcB.deviceModel === 'Xiaomi 14' && srcB.fileCount === 2,
      'sources 按设备聚合第二台手机的文件数与型号'
    );
    check(!!srcA && srcA.deviceName === 'Pixel 8' && srcA.fileCount === 6, 'sources 按设备聚合第一台手机的文件数');
    check(!listed.sources.some((s: any) => s.deviceId === cleanDev?.id), '没有备份文件的设备不出现在来源筛选中');

    const listedB = svc.listFiles({ deviceId: deviceIdB, limit: 1 });
    check(
      listedB.total === 2 && listedB.items.length === 1 && listedB.items[0].deviceId === deviceIdB && listedB.sources.length === 2,
      'listFiles 按设备过滤并分页，sources 仍返回全部来源'
    );
    check(svc.listFiles({ deviceId: 'not-exist' }).total === 0, '不存在的设备过滤返回空列表');

    const fileId = listed.items[0].id;
    check(svc.getFileById(fileId)?.id === fileId, 'getFileById 可按文件 ID 取到条目');
    check(svc.getFileById('not-exist') === null, 'getFileById 未知 ID 返回 null');

    // 老设备访问 /api/me 时顺带上报型号，无需重新配对
    r = await req(port2, 'GET', '/api/me', { token, headers: { 'x-device-model': 'Pixel 8 Pro' } });
    check(
      r.status === 200 && svc.getDevices().some((d: any) => d.id === deviceId && d.model === 'Pixel 8 Pro'),
      '旧设备携带 X-Device-Model 访问 /api/me 自动补全型号'
    );
    r = await req(port2, 'GET', `/api/files?deviceId=${deviceId}`, { token });
    check(r.status === 200 && r.json.files.every((f: any) => f.deviceModel === 'Pixel 8 Pro'), '旧文件展示时用当前设备型号补全');
    check(
      svc.listFiles({}).sources.find((s: any) => s.deviceId === deviceId)?.deviceModel === 'Pixel 8 Pro',
      '来源筛选中的旧设备型号同步更新'
    );

    console.log('同一台手机免配对重连与重新配对去重:');
    const pairC = svc.newPairCode();
    r = await req(port2, 'POST', '/api/pair', {
      body: { code: pairC.code, deviceName: '第三台手机', deviceModel: 'OPPO Find X7', deviceUid: 'android-id-abc' },
    });
    check(r.status === 200 && typeof r.json.deviceToken === 'string', '带 deviceUid 的设备首次配对成功');
    const tokenC = r.json.deviceToken;
    const deviceIdC = r.json.deviceId;
    const deviceCountAfterC = svc.getDevices().length;
    const devicesRawC = fs.readFileSync(devicesFile, 'utf8');
    check(!devicesRawC.includes('android-id-abc') && devicesRawC.includes(sha256(Buffer.from('uid:android-id-abc'))), '设备标识只保存 sha256，不存明文');

    r = await req(port2, 'POST', '/api/reauth', {
      body: { deviceUid: 'android-id-abc', deviceName: '第三台手机', deviceModel: 'OPPO Find X7' },
    });
    check(r.status === 200 && r.json.deviceId === deviceIdC && typeof r.json.deviceToken === 'string', '同一台手机免配对重连成功并返回原设备 ID');
    const tokenC2 = r.json.deviceToken;
    check(tokenC2 !== tokenC, '重连后换发新 Token');
    r = await req(port2, 'GET', '/api/me', { token: tokenC });
    check(r.status === 401, '重连后旧 Token 失效');
    r = await req(port2, 'GET', '/api/me', { token: tokenC2 });
    check(r.status === 200 && r.json.serverName === 'TestPC', '重连拿到的新 Token 可正常鉴权');

    r = await req(port2, 'POST', '/api/reauth', { body: { deviceUid: 'unknown-uid' } });
    check(r.status === 401 && r.json.code === 'REAUTH_UNKNOWN', '未配对过的设备免配对重连返回 401 REAUTH_UNKNOWN');
    r = await req(port2, 'POST', '/api/reauth', { body: {} });
    check(r.status === 400, '缺少设备标识返回 400');

    const pairC2 = svc.newPairCode();
    r = await req(port2, 'POST', '/api/pair', {
      body: { code: pairC2.code, deviceName: '第三台手机', deviceModel: 'OPPO Find X7', deviceUid: 'android-id-abc' },
    });
    check(r.status === 200 && r.json.deviceId === deviceIdC, '同一台手机再次输入配对码时复用原设备记录');
    check(svc.getDevices().length === deviceCountAfterC, '同一台手机重复配对不会产生重复设备');
    check(logs.some((m) => m.includes('同一台手机重新配对')), '重复配对日志提示同一台手机');
    const tokenC3 = r.json.deviceToken;
    r = await req(port2, 'GET', '/api/me', { token: tokenC2 });
    check(r.status === 401, '重复配对后之前的 Token 失效');

    console.log('图片/视频类型与手机型号过滤:');
    const videoBuf = makeBuffer(5000, 11);
    const vid = await upload(port2, '', tokenB, 'VID_0001.mp4', videoBuf, { mime: 'video/mp4' });
    check(vid.complete?.status === 200 && vid.complete.json.verified === true, '上传视频文件成功');

    r = await req(port2, 'GET', '/api/files?type=video', { token });
    check(
      r.status === 200 && r.json.total === 1 && r.json.files.length === 1 && r.json.files[0].name === 'VID_0001.mp4' && r.json.files[0].mime === 'video/mp4',
      'type=video 只返回视频文件'
    );
    check(r.json.sources.length === 1 && r.json.sources[0].deviceId === deviceIdB && r.json.sources[0].fileCount === 1, '视频来源统计按类型过滤');

    r = await req(port2, 'GET', '/api/files?type=image', { token });
    check(r.status === 200 && r.json.total === 8 && r.json.files.every((f: any) => !String(f.mime).startsWith('video/')), 'type=image 只返回图片文件');
    check(
      r.json.sources.length === 2 && r.json.sources.find((x: any) => x.deviceId === deviceIdB)?.fileCount === 2,
      '图片来源统计按类型过滤'
    );

    r = await req(port2, 'GET', `/api/files?model=${encodeURIComponent('Xiaomi 14')}`, { token });
    check(
      r.status === 200 && r.json.total === 3 && r.json.files.every((f: any) => f.deviceModel === 'Xiaomi 14'),
      '按手机型号过滤只返回该型号手机的备份（含图片与视频）'
    );
    r = await req(port2, 'GET', `/api/files?model=${encodeURIComponent('Xiaomi 14')}&type=image`, { token });
    check(r.status === 200 && r.json.total === 2, '手机型号与媒体类型可组合过滤');
    r = await req(port2, 'GET', '/api/files?model=NotExist', { token });
    check(r.status === 200 && r.json.total === 0 && r.json.files.length === 0, '不存在的手机型号返回空列表');
    r = await req(port2, 'GET', '/api/files?model=', { token });
    check(r.status === 200 && r.json.total === 0, 'model 为空串时筛选未上报型号的设备');

    r = await req(port2, 'GET', '/api/files?type=image&limit=2&offset=1', { token });
    check(r.status === 200 && r.json.total === 8 && r.json.files.length === 2 && r.json.offset === 1, '媒体类型与分页可组合');

    console.log('缩略图与原文件下载（画廊/恢复）:');
    r = await req(port2, 'GET', `/api/files?deviceId=${deviceIdB}&type=image`, { token });
    const imgB1 = r.json.files.find((f: any) => f.name === 'xiaomi1.jpg');
    const imgB2 = r.json.files.find((f: any) => f.name === 'xiaomi2.jpg');
    check(!!imgB1 && !!imgB2 && imgB1.hasThumb === false, '未上传缩略图时 hasThumb 为 false');
    const contentB1 = makeBuffer(4000, 7);

    const thumbBytes = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 4, 0xff, 0xd9]);
    r = await req(port2, 'PUT', `/api/files/${imgB1.fileId}/thumb`, { token, body: thumbBytes, headers: { 'Content-Type': 'image/jpeg' } });
    check(r.status === 200 && r.json.ok === true, '上传缩略图成功');
    let raw = await reqRaw(port2, 'GET', `/api/files/${imgB1.fileId}/thumb`, { token });
    check(raw.status === 200 && raw.body.equals(thumbBytes) && raw.headers['content-type'] === 'image/jpeg', '读取缩略图返回原字节与 image/jpeg');
    check(raw.headers['cache-control']?.includes('max-age') === true, '缩略图响应带缓存头');

    r = await req(port2, 'GET', `/api/files?deviceId=${deviceIdB}&type=image`, { token });
    check(r.json.files.find((f: any) => f.fileId === imgB1.fileId)?.hasThumb === true, '上传后文件条目 hasThumb 为 true');
    raw = await reqRaw(port2, 'GET', `/api/files/${imgB2.fileId}/thumb`, { token });
    check(raw.status === 404 && JSON.parse(raw.body.toString()).code === 'THUMB_NOT_FOUND', '没有缩略图时返回 404 THUMB_NOT_FOUND');
    raw = await reqRaw(port2, 'PUT', '/api/files/not-exist/thumb', { token, body: thumbBytes });
    check(raw.status === 404 && JSON.parse(raw.body.toString()).code === 'FILE_NOT_FOUND', '给不存在的文件上传缩略图返回 404');
    raw = await reqRaw(port2, 'PUT', `/api/files/${imgB2.fileId}/thumb`, { token, body: Buffer.alloc(0) });
    check(raw.status === 400, '空缩略图被拒绝');
    raw = await reqRaw(port2, 'PUT', `/api/files/${imgB2.fileId}/thumb`, { token, body: Buffer.alloc(50 * 1024 + 1) });
    check(raw.status === 413 && JSON.parse(raw.body.toString()).code === 'THUMB_TOO_LARGE', '超过 50KB 的缩略图被拒绝');
    raw = await reqRaw(port2, 'PUT', `/api/files/${imgB2.fileId}/thumb`, { token, body: Buffer.alloc(50 * 1024) });
    check(raw.status === 200 && JSON.parse(raw.body.toString()).ok === true, '正好 50KB 的缩略图允许上传');
    raw = await reqRaw(port2, 'GET', `/api/files/${imgB2.fileId}/thumb`, { token });
    check(raw.status === 200 && raw.body.length === 50 * 1024, '50KB 缩略图可完整读取');

    raw = await reqRaw(port2, 'GET', `/api/files/${imgB1.fileId}/content`, { token });
    check(
      raw.status === 200 &&
        raw.body.equals(contentB1) &&
        raw.headers['content-type'] === 'image/jpeg' &&
        raw.headers['accept-ranges'] === 'bytes' &&
        raw.headers['content-length'] === String(contentB1.length),
      '下载原文件返回完整内容与正确响应头'
    );
    raw = await reqRaw(port2, 'GET', `/api/files/${imgB1.fileId}/content`, { token, headers: { Range: 'bytes=0-9' } });
    check(
      raw.status === 206 && raw.body.equals(contentB1.subarray(0, 10)) && raw.headers['content-range'] === `bytes 0-9/${contentB1.length}`,
      'Range 请求返回 206 与指定字节区间'
    );
    raw = await reqRaw(port2, 'GET', `/api/files/${imgB1.fileId}/content`, { token, headers: { Range: 'bytes=-5' } });
    check(raw.status === 206 && raw.body.equals(contentB1.subarray(contentB1.length - 5)), 'Range 后缀请求返回最后 5 字节');
    raw = await reqRaw(port2, 'GET', `/api/files/${imgB1.fileId}/content`, { token, headers: { Range: 'bytes=3990-' } });
    check(raw.status === 206 && raw.body.equals(contentB1.subarray(3990)), 'Range 开放区间请求返回剩余字节');
    raw = await reqRaw(port2, 'HEAD', `/api/files/${imgB1.fileId}/content`, { token });
    check(raw.status === 200 && raw.body.length === 0 && raw.headers['content-length'] === String(contentB1.length), 'HEAD 请求返回文件长度但不返回内容');
    raw = await reqRaw(port2, 'GET', `/api/files/${vid.complete!.json.fileId}/content`, { token });
    check(raw.status === 200 && raw.body.equals(videoBuf) && raw.headers['content-type'] === 'video/mp4', '下载视频原文件返回 video/mp4');
    raw = await reqRaw(port2, 'GET', '/api/files/not-exist/content', { token });
    check(raw.status === 404 && JSON.parse(raw.body.toString()).code === 'FILE_NOT_FOUND', '下载不存在的文件返回 404');
    raw = await reqRaw(port2, 'GET', `/api/files/${imgB1.fileId}/content`);
    check(raw.status === 401, '未授权不能下载原文件');
    raw = await reqRaw(port2, 'GET', `/api/files/${imgB1.fileId}/thumb`);
    check(raw.status === 401, '未授权不能读取缩略图');

    console.log('删除备份文件与隐藏缺失文件:');
    r = await req(port2, 'DELETE', `/api/files/${imgB1.fileId}`);
    check(r.status === 401, '未授权不能删除备份文件');
    r = await req(port2, 'DELETE', '/api/files/not-exist', { token });
    check(r.status === 404 && r.json.code === 'FILE_NOT_FOUND', '删除不存在的文件返回 404');

    // 模拟用户在电脑上直接删掉备份文件（不经过接口）：列表隐藏，缩略图不再返回
    const missingB2 = path.join(backupDir, ...String(imgB2.relPath).split('/'));
    fs.rmSync(missingB2, { force: true });
    r = await req(port2, 'GET', '/api/files?limit=100', { token });
    check(
      r.status === 200 && r.json.total === 8 && !r.json.files.some((f: any) => f.fileId === imgB2.fileId),
      '电脑上手动删除原文件后，列表不再返回该条目'
    );
    raw = await reqRaw(port2, 'GET', `/api/files/${imgB2.fileId}/thumb`, { token });
    check(raw.status === 404 && JSON.parse(raw.body.toString()).code === 'FILE_MISSING', '原文件缺失时不再返回缩略图');
    r = await req(port2, 'GET', '/api/files?limit=100', { token });
    check(
      r.status === 200 && r.json.sources.find((x: any) => x.deviceId === deviceIdB && x.fileCount === 2),
      '手动删除后的来源统计也不再计入缺失文件'
    );

    const b1Abs = path.join(backupDir, ...String(imgB1.relPath).split('/'));
    r = await req(port2, 'DELETE', `/api/files/${imgB1.fileId}`, { token });
    check(r.status === 200 && r.json.ok === true && r.json.fileId === imgB1.fileId, '手机端删除备份文件成功');
    check(!fs.existsSync(b1Abs), '删除后电脑磁盘上的原文件被移除');
    check(
      !fs.existsSync(path.join(backupDir, '.tunwell', 'thumbs', `${imgB1.fileId}.jpg`)),
      '删除后电脑端缩略图缓存被清理'
    );
    raw = await reqRaw(port2, 'GET', `/api/files/${imgB1.fileId}/content`, { token });
    check(raw.status === 404 && JSON.parse(raw.body.toString()).code === 'FILE_NOT_FOUND', '删除后原文件接口返回 404');
    raw = await reqRaw(port2, 'GET', `/api/files/${imgB1.fileId}/thumb`, { token });
    check(raw.status === 404 && JSON.parse(raw.body.toString()).code === 'FILE_NOT_FOUND', '删除后缩略图接口返回 404');
    r = await req(port2, 'GET', '/api/files?limit=100', { token });
    check(
      r.status === 200 && r.json.total === 7 && !r.json.files.some((f: any) => f.fileId === imgB1.fileId),
      '删除后列表与总数同步减少'
    );
    check(svc.getFileById(imgB1.fileId) === null, '删除后索引条目被移除');
    r = await req(port2, 'GET', '/api/me', { token });
    check(r.status === 200 && r.json.fileCount === 7, '/api/me 的文件数排除缺失与已删除文件');
    r = await req(port2, 'DELETE', `/api/files/${imgB1.fileId}`, { token });
    check(r.status === 404 && r.json.code === 'FILE_NOT_FOUND', '重复删除返回 404（手机端视为已删除）');

    const reB2 = await upload(port2, '', tokenB, 'xiaomi2.jpg', makeBuffer(4100, 8));
    check(reB2.init.status === 200 && reB2.init.json.existed === false, '手动删除原文件后重新上传相同内容不会误判为已存在');
    const reB2Rel = String(reB2.complete?.json?.relPath ?? '');
    const reB2Path = reB2Rel ? path.join(backupDir, ...reB2Rel.split('/')) : '';
    check(reB2.complete?.status === 200 && reB2Path !== '' && fs.existsSync(reB2Path), '重新上传的相同内容按新文件落盘');

    console.log('设备移除与配对锁定:');
    check(svc.removeDevice(deviceId) === true, 'removeDevice 移除已配对设备');
    r = await req(port2, 'GET', '/api/me', { token });
    check(r.status === 401, '被移除设备的 Token 立即失效');

    const pair2 = svc.newPairCode();
    for (let i = 0; i < 5; i += 1) {
      const wrong = pair2.code === '000000' ? '111111' : '000000';
      r = await req(port2, 'POST', '/api/pair', { body: { code: wrong, deviceName: 'Brute' } });
    }
    check(r.status === 401, '连续输错配对码返回 401');
    r = await req(port2, 'POST', '/api/pair', { body: { code: pair2.code, deviceName: 'Brute' } });
    check(r.status === 429 && r.json.code === 'PAIR_LOCKED', '连续输错 5 次后配对锁定（即使配对码正确也返回 429）');
    check(svc.newPairCode().code === '', '锁定时不再生成新配对码');
  } catch (err) {
    failed++;
    console.error('  ✗ 测试异常:', err);
  } finally {
    try {
      svc.close();
    } catch {
      /* ignore */
    }
    try {
      fs.rmSync(backupDir, { recursive: true, force: true });
    } catch {
      /* ignore */
    }
  }

  console.log('公网地址探测（发现隧道被多台机器分流）:');
  {
    const makeRes = (status: number, body: string, contentType = 'application/json') =>
      ({
        ok: status >= 200 && status < 300,
        status,
        headers: new Headers({ 'content-type': contentType }),
        text: async () => body,
      }) as unknown as Response;
    const okRes = () => makeRes(200, JSON.stringify({ ok: true, service: 'tunwell-sync', version: '0.0.9' }));
    const htmlRes = () => makeRes(200, '<!DOCTYPE html><html lang="en"><head><title>RAGFlow</title></head></html>', 'text/html; charset=utf-8');
    const sleep = async () => {};

    let n = 0;
    const allOk = await probePublicSync({
      publicUrl: 'https://tunwell.example.com/',
      times: 3,
      intervalMs: 0,
      sleep,
      fetchImpl: (async () => okRes()) as unknown as typeof fetch,
    });
    check(allOk.ok === true && allOk.okCount === 3 && allOk.total === 3, '全部命中本机备份服务时探测正常');
    check(/检测正常/.test(allOk.detail), '正常时给出检测正常文案');

    n = 0;
    const mixed = await probePublicSync({
      publicUrl: 'https://tunwell.example.com',
      times: 4,
      intervalMs: 0,
      sleep,
      fetchImpl: (async () => (n++ % 2 === 0 ? okRes() : htmlRes())) as unknown as typeof fetch,
    });
    check(mixed.ok === false && mixed.okCount === 2 && mixed.total === 4, '一半请求返回网页时判定异常（okCount=2/4）');
    check(/返回了网页/.test(mixed.detail), '异常详情指出返回的是网页');
    check(/其他电脑|分流/.test(mixed.detail) && /cloudflared/.test(mixed.detail), '异常详情提示同一隧道有其他 cloudflared 在线');
    check(!/临时域名/.test(mixed.detail), '异常详情不再误导为临时域名变化');

    const down = await probePublicSync({
      publicUrl: 'https://tunwell.example.com',
      times: 2,
      intervalMs: 0,
      sleep,
      fetchImpl: (async () => {
        throw Object.assign(new Error('connect ECONNREFUSED'), { name: 'TypeError' });
      }) as unknown as typeof fetch,
    });
    check(down.ok === false && down.okCount === 0 && /暂时无法访问/.test(down.detail), '全部失败时提示公网地址暂时无法访问');
    check(/网络错误/.test(down.detail), '全部失败时带上具体原因');

    const notFound = await probePublicSync({
      publicUrl: 'https://tunwell.example.com',
      times: 1,
      intervalMs: 0,
      sleep,
      fetchImpl: (async () => makeRes(404, 'Not Found', 'text/plain')) as unknown as typeof fetch,
    });
    check(notFound.ok === false && /内部路由/.test(notFound.detail), '404 时提示未命中内部路由');

    const timeout = await probePublicSync({
      publicUrl: 'https://tunwell.example.com',
      times: 1,
      intervalMs: 0,
      sleep,
      fetchImpl: (async () => {
        throw Object.assign(new Error('aborted'), { name: 'AbortError' });
      }) as unknown as typeof fetch,
    });
    check(timeout.ok === false && /请求超时/.test(timeout.detail), '超时时提示请求超时');
  }

  console.log(failed ? `\n失败 ${failed} 项` : '\n全部通过');
  setTimeout(() => process.exit(failed ? 1 : 0), 200);
})();
