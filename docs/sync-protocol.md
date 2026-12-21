# Tunwell 手机备份协议（v1）

桌面端 `electron/sync-service.ts` 与 Android 客户端 `mobile/` 之间的 HTTP 协议。服务端为纯 Node HTTP 实现，不依赖 Electron，可用 `scripts/test-sync.ts` 离线验证。

## 访问入口

| 场景 | 手机填写的地址 | 实际 API 根地址 |
| --- | --- | --- |
| 同一 Wi-Fi 局域网直连 | `http://192.168.1.5:9527` | 同左（备份服务直接监听 9527，开启局域网访问时绑 `0.0.0.0`） |
| Cloudflare 临时域名（Quick Tunnel） | `https://xxx.trycloudflare.com` | `https://xxx.trycloudflare.com/__tunwell/sync` |
| 固定域名（Named Tunnel） | `https://tunwell.example.com` | `https://tunwell.example.com/__tunwell/sync` |

- 隧道转发到本地代理，代理里有一条内部路由 `/__tunwell/sync` → `http://127.0.0.1:<syncPort>`（`stripPrefix: true`），因最长前缀优先，不会被用户自定义路由覆盖。
- 备份服务本身也兼容带前缀的路径：即使固定域名的 Public Hostname 直接指向备份服务端口（9527）而不是代理端口（8080），带 `/__tunwell/sync` 前缀的配对、上传等请求同样会被识别。
- 客户端 `mobile/lib/core/server_url.dart` 的 `tryNormalizeServerUrl()` 负责自动归一化：公网域名未带路径时自动补 `/__tunwell/sync`，私有地址（`127.*`、`10.*`、`172.16-31.*`、`192.168.*`、`*.local`）保持根路径。
- 临时域名每次重启隧道都会变化；设备 Token 不变，App 只需更新地址，无需重新配对。

## 鉴权

- 除 `GET /api/health` 与 `POST /api/pair` 外，所有接口要求 `Authorization: Bearer <deviceToken>`。
- 配对码：桌面端生成的 6 位数字，5 分钟有效、仅可使用一次；连续输错 5 次锁定 5 分钟。
- 配对成功后下发 32 字节随机 Token（base64url）；服务端只保存 `sha256(token)`（`sync-devices.json`，存放在 Electron `userData` 目录），不保存明文。
- 移除设备后其 Token 立即失效（返回 401）。

## 接口

### `GET /api/health`（公开）

```json
{ "ok": true, "service": "tunwell-sync", "version": "0.0.9" }
```

### `POST /api/pair`（公开）

请求：`{ "code": "123456", "deviceName": "我的 Android 手机", "deviceModel": "Xiaomi 14" }`

- `deviceModel` 可选：手机型号（如 `Build.MANUFACTURER + Build.MODEL`），服务端清洗控制字符并截断到 60 字符后存入设备记录，用于电脑端按手机名/型号筛选已备份文件。

响应 200：

```json
{ "deviceId": "uuid", "deviceToken": "…", "serverName": "OldPC", "version": "0.0.9", "chunkSize": 8388608 }
```

错误：401 `PAIR_INVALID` / `PAIR_EXPIRED`，429 `PAIR_LOCKED`（带 `retryAfter` 秒数）。

### `GET /api/me`（鉴权）

请求头可带 `X-Device-Model: <手机型号>`：非空且与设备记录不同时，服务端更新该设备的型号（旧版本配对、未上报型号的设备无需重新配对即可补全）。

```json
{ "serverName": "OldPC", "version": "0.0.9", "chunkSize": 8388608, "maxChunkSize": 16777216,
  "fileCount": 12, "totalBytes": 123456789, "freeBytes": 98765432100 }
```

### `POST /api/upload/init`（鉴权）

请求：`{ "sha256": "<64位hex>", "size": 12345, "name": "IMG_0001.jpg", "mtime": 1700000000000, "mime": "image/jpeg" }`

- 若 `sha256` 已存在于索引：`{ "existed": true, "file": { "fileId", "name", "relPath", "size", "sha256", "mime", "backedUpAt" } }`，客户端直接视为成功（秒传去重）。
- 若同一设备存在相同 `sha256 + size` 的未完成会话：返回该会话与 `offset`（服务重启后仍可续传）。
- 否则新建会话：`{ "existed": false, "sessionId": "uuid", "offset": 0, "size": 12345, "chunkSize": 8388608 }`。

### `PUT /api/upload/:sid/chunk?offset=N`（鉴权，二进制请求体）

- 分片大小默认 8MB（`chunkSize`），上限 16MB；`offset` 必须等于服务端当前 `received`。
- 成功：`200 { "received": N + len }`。
- `offset` 落后且整个分片落在已接收范围内：幂等返回 `200 { "received": 当前值 }`（响应丢失后的重试安全）。
- 其它偏移不一致：`409 { "code": "OFFSET_MISMATCH", "received": … }`，客户端按 `received` 续传。
- 会话正在写入：`409 BUSY`；分片过大：`413 CHUNK_TOO_LARGE`。
- 客户端中断不会推进 `received`，下次从原偏移重传覆盖残留字节。

### `GET /api/upload/:sid`（鉴权）

`{ "sessionId", "received", "size", "chunkSize" }`

### `POST /api/upload/:sid/complete`（鉴权）

请求：`{ "sha256": "<64位hex>" }`

- 未传完：`409 { "code": "INCOMPLETE", "received": …, "size": … }`。
- 服务端流式计算临时文件 SHA-256 不一致：清理临时文件，`409 { "code": "CHECKSUM_MISMATCH" }`。
- 成功：原子 `rename` 到 `年/月` 目录并更新索引：

```json
{ "verified": true, "existed": false, "fileId": "uuid", "name": "IMG_0001.jpg",
  "relPath": "2025/05/IMG_0001.jpg", "size": 12345, "sha256": "…", "backedUpAt": 1700000000000 }
```

- 幂等：同一文件重复 `complete`（例如响应丢失后重试，此时会话已清理）会按请求体里的 `sha256` 命中已有文件，返回 `200 { "verified": true, "existed": true, … }`；同一会话正在完成时并发请求返回 `409 { "code": "BUSY" }`，客户端会稍后重试。

### `DELETE /api/upload/:sid`（鉴权）

取消会话并清理临时文件。

### `GET /api/files?limit=20&offset=0&deviceId=…`（鉴权）

返回已备份文件列表（按 `backedUpAt` 倒序）。查询参数：`limit` 1~100（默认 20）、`offset` 起始偏移（默认 0）、`deviceId` 只看某台手机的备份（省略为全部）。

```json
{ "files": [ { "fileId": "uuid", "name": "IMG_0001.jpg", "relPath": "2025/05/IMG_0001.jpg",
               "size": 12345, "sha256": "…", "mime": "image/jpeg", "mtime": 1700000000000,
               "deviceId": "uuid", "deviceName": "我的 Android 手机", "deviceModel": "Xiaomi 14",
               "backedUpAt": 1700000000000 } ],
  "total": 28, "offset": 0, "limit": 20 }
```

- `total` 为满足过滤条件的总数（用于分页）。
- 旧索引条目缺少 `deviceModel` 时用当前设备记录补全，仍为空则为空串。
- 桌面端本地 IPC `sync:files` 在此基础上额外返回 `sources`（按 `deviceId` 聚合的文件数/手机名/型号），供界面筛选按钮使用；`sync:file:open` 用于打开文件或定位到文件夹（校验路径必须在备份目录内）。

## 存储布局

```text
<备份目录>/                      默认 ~/TunwellBackup（可配置）
  2025/05/IMG_0001.jpg           按手机文件修改时间（mtime）归入 年/月；同名不同内容自动加 " (1)"
  .tunwell/index.json            已备份索引（sha256 → 条目），临时文件 + rename 原子写入
  .tunwell/uploads/<sid>.part    上传中的分片临时文件
  .tunwell/uploads/<sid>.json    上传会话（断点续传），24 小时过期自动清理
<Electron userData>/
  sync-devices.json              已配对设备（id/name/model/tokenHash），切换备份目录无需重新配对
  feishu-webhook.dat             飞书机器人 Webhook（safeStorage 加密；不可用时 Base64 混淆）
```

文件名清洗：同时按 `/`、`\` 取 basename 防路径穿越；替换控制字符与 Windows 非法字符；去掉结尾点/空格；规避 Windows 保留设备名（CON/PRN/NUL/COM1 等）；超长截断并保留扩展名。

## 错误格式

所有错误响应为 JSON：`{ "error": "中文提示", "code": "MACHINE_CODE" }`，409 的 `INCOMPLETE` / `OFFSET_MISMATCH` 额外带 `received`。

非 JSON 响应（Cloudflare 错误页 / 404 文本 / 其他服务的网页）客户端会先重试 2 次，仍失败再按状态码与响应体分类提示：

| 现象 | 客户端提示 | 常见原因 |
| --- | --- | --- |
| 200 且响应体是 HTML | 该地址返回的是网页而不是 Tunwell 备份服务 | 同一个固定域名隧道在其他电脑/容器上还有 `cloudflared` 在线（Cloudflare 会把请求随机转发到那台机器）；或 Public Hostname 没指向本机代理端口 |
| 404 `NOT_FOUND` / 纯文本 | 地址路径不正确 / 找不到备份服务接口 | 地址没带 `/__tunwell/sync`（App 会自动补全，手动拼地址时注意） |
| 502 / 503 / 504 / 530 | 电脑端隧道当前不可用 | 电脑端离线或隧道未启动 |
| 连接超时 / 网络错误 | 连不上服务器（`NetworkException`） | 断网、地址填错；客户端会改试备用地址 |

客户端探测与电脑端自检：电脑端隧道启动后会从公网侧连续探测 `GET /__tunwell/sync/api/health` 6 次，只要有一次没拿到 `tunwell-sync` 的 JSON 就在「手机备份」卡片给出告警（提示可能被其他 `cloudflared` 分流）。

## 首版范围

只做备份：不提供删除手机原片、删除电脑端文件、浏览/下载等接口；「备份后删原片」留待后续版本。
