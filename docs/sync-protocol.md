# 相坞（Dockwell）手机备份协议（v1）

桌面端 `electron/sync-service.ts` 与 Android 客户端 `mobile/` 之间的 HTTP 协议。服务端为纯 Node HTTP 实现，不依赖 Electron，可用 `scripts/test-sync.ts` 离线验证。

> 品牌已更名为「相坞 · Dockwell」；为兼容已配对设备与旧备份，协议内部标识（`/__tunwell/sync`、`tunwell-sync`、`.tunwell`、`TunwellBackup`、`com.tunwell.*`）保持不变。

## 访问入口

| 场景 | 手机填写的地址 | 实际 API 根地址 |
| --- | --- | --- |
| 同一 Wi-Fi 局域网直连 | `http://192.168.1.5:9527` | 同左（备份服务直接监听 9527，开启局域网访问时绑 `0.0.0.0`） |
| Cloudflare 临时域名（Quick Tunnel） | `https://xxx.trycloudflare.com` | `https://xxx.trycloudflare.com/__tunwell/sync` |
| 固定域名（Named Tunnel） | `https://dockwell.example.com` | `https://dockwell.example.com/__tunwell/sync` |

- 隧道转发到本地代理，代理里有一条内部路由 `/__tunwell/sync` → `http://127.0.0.1:<syncPort>`（`stripPrefix: true`），因最长前缀优先，不会被用户自定义路由覆盖。
- 备份服务本身也兼容带前缀的路径：即使固定域名的 Public Hostname 直接指向备份服务端口（9527）而不是代理端口（8080），带 `/__tunwell/sync` 前缀的配对、上传等请求同样会被识别。
- 客户端 `mobile/lib/core/server_url.dart` 的 `tryNormalizeServerUrl()` 负责自动归一化：公网域名未带路径时自动补 `/__tunwell/sync`，私有地址（`127.*`、`10.*`、`172.16-31.*`、`192.168.*`、`*.local`）保持根路径。
- 临时域名每次重启隧道都会变化；设备 Token 不变，App 只需更新地址，无需重新配对。

## 鉴权

- 除 `GET /api/health`、`POST /api/pair`、`POST /api/reauth` 外，所有接口要求 `Authorization: Bearer <deviceToken>`。
- 配对码：桌面端生成的 6 位数字，5 分钟有效、仅可使用一次；连续输错 5 次锁定 5 分钟。**只在首次配对时使用**，同一台手机之后不再需要配对码。
- 配对成功后下发 32 字节随机 Token（base64url）；服务端只保存 `sha256(token)`（`sync-devices.json`，存放在 Electron `userData` 目录），不保存明文。
- 设备稳定标识 `deviceUid`（Android `Settings.Secure.ANDROID_ID`）：客户端在配对与免配对重连时上报，服务端只保存 `sha256("uid:" + deviceUid)`（设备记录的 `uidHash`），不保存明文；同一 `uidHash` 视为同一台手机（重复配对复用原设备 ID，不产生重复设备）。
- 移除设备后其 Token 立即失效（返回 401），该设备的 `uidHash` 记录也一并删除，需要重新配对。

## 接口

### `GET /api/health`（公开）

```json
{ "ok": true, "service": "tunwell-sync", "version": "0.0.9" }
```

### `POST /api/pair`（公开）

请求：`{ "code": "123456", "deviceName": "我的 Android 手机", "deviceModel": "Xiaomi 14", "deviceUid": "<android_id>" }`

- `deviceModel` 可选：手机型号（如 `Build.MANUFACTURER + Build.MODEL`），服务端清洗控制字符并截断到 60 字符后存入设备记录，用于移动端按手机型号分组浏览备份。
- `deviceUid` 可选：设备稳定标识，服务端去空白/控制字符后截断到 128 字符并哈希为 `uidHash`。若已有相同 `uidHash` 的设备记录，则复用该设备 ID、更新名称/型号/Token（旧 Token 失效），不会新增设备。

响应 200：

```json
{ "deviceId": "uuid", "deviceToken": "…", "serverName": "OldPC", "version": "0.0.9", "chunkSize": 8388608 }
```

错误：401 `PAIR_INVALID` / `PAIR_EXPIRED`，429 `PAIR_LOCKED`（带 `retryAfter` 秒数）。

### `POST /api/reauth`（公开，免配对重连）

同一台手机已经配对过、但本机 Token 丢失（如重装 App）或地址变化时使用，不再需要配对码。

请求：`{ "deviceUid": "<android_id>", "deviceName": "我的 Android 手机", "deviceModel": "Xiaomi 14" }`

- 缺少 `deviceUid`：`400 { "code": "BAD_REQUEST" }`。
- 未找到对应设备（从未配对，或已在电脑端移除）：`401 { "code": "REAUTH_UNKNOWN" }`，客户端应回退到输入配对码。
- 成功：换发新 Token（旧 Token 立即失效），更新名称/型号/最近在线时间，返回与 `/api/pair` 相同结构：

```json
{ "deviceId": "uuid", "deviceToken": "…", "serverName": "OldPC", "version": "0.0.9", "chunkSize": 8388608 }
```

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

### `GET /api/files?limit=20&offset=0&deviceId=…&type=image|video&model=…`（鉴权）

返回已备份文件列表（按 `backedUpAt` 倒序）。查询参数：

| 参数 | 说明 |
| --- | --- |
| `limit` / `offset` | 分页，`limit` 1~100（默认 20） |
| `deviceId` | 只看某台手机（省略为全部） |
| `type` | `image` 或 `video`（按 mime / 扩展名判断，省略为全部） |
| `model` | 手机型号精确过滤；传空串 `model=` 只匹配未上报型号的文件；省略为不过滤 |

```json
{ "files": [ { "fileId": "uuid", "name": "IMG_0001.jpg", "relPath": "2025/05/IMG_0001.jpg",
               "size": 12345, "sha256": "…", "mime": "image/jpeg", "mtime": 1700000000000,
               "deviceId": "uuid", "deviceName": "我的 Android 手机", "deviceModel": "Xiaomi 14",
               "backedUpAt": 1700000000000, "hasThumb": true } ],
  "total": 28, "offset": 0, "limit": 20,
  "sources": [ { "deviceId": "uuid", "deviceName": "我的 Android 手机", "deviceModel": "Xiaomi 14",
                 "fileCount": 12, "imageCount": 10, "videoCount": 2 } ] }
```

- `total` 为满足过滤条件的总数（用于分页）。
- `sources` 为当前 `type` 条件下的全部来源设备（不受 `model` / 分页影响），供移动端按手机型号分组；`fileCount/imageCount/videoCount` 为该设备的文件数。
- `hasThumb` 表示电脑端是否已有该文件的缩略图。
- 旧索引条目缺少 `deviceModel` 时用当前设备记录补全，仍为空则为空串。

### `GET|HEAD /api/files/:id/content`（鉴权）

读取已备份原文件，支持 `Range` 断点续传（`bytes=start-end` / `bytes=-N` / 开放区间）。

- 200：`Content-Type` 按 mime，`Content-Disposition: inline; filename*=UTF-8''…`，`Accept-Ranges: bytes`。
- 206：带 `Content-Range: bytes start-end/size`。
- 文件不存在：`404 FILE_NOT_FOUND`；索引有记录但磁盘文件缺失：`404 FILE_MISSING`。

### `PUT /api/files/:id/thumb`（鉴权，二进制 JPEG）

上传缩略图（≤ 50KB 的 JPEG），成功 `200 { "ok": true }`；空请求体 `400`；超过 50KB `413 THUMB_TOO_LARGE`。文件不存在 `404 FILE_NOT_FOUND`。缓存在 `<备份目录>/.tunwell/thumbs/<fileId>.jpg`。手机端上传前会把缩略图自动压缩到 50KB 以内，原图仍完整上传、不压缩。

### `GET|HEAD /api/files/:id/thumb`（鉴权）

返回 JPEG 缩略图（`Cache-Control: private, max-age=86400`）；未上传缩略图：`404 THUMB_NOT_FOUND`；原文件已不在电脑磁盘上：`404 FILE_MISSING`（不会再从旧缩略图缓存里返回）。客户端收到 404 或旧版本留下的 >50KB 缩略图时，回退到下载原图（或重新压缩旧缩略图）生成 ≤50KB 的缩略图并回传电脑端（视频无原图可解码时显示占位）。

### `DELETE /api/files/:id`（鉴权）

手机端删除一个电脑端已备份文件：删除原文件、`<备份目录>/.tunwell/thumbs/<fileId>.jpg` 缩略图缓存，并从 `index.json` 移除条目（同步更新去重索引和 `/api/me` 文件数）。

- 成功：`200 { "ok": true, "fileId": "…", "name": "…", "relPath": "…" }`。
- 文件不存在或已删除：`404 { "code": "FILE_NOT_FOUND" }`。手机端把 404 `FILE_NOT_FOUND` 视为“已经删除”，所以重复删除是幂等成功的。
- 删除磁盘原文件或写入索引失败：`500 { "code": "DELETE_FAILED", "error": "…" }`；手机端保留本地缓存和列表条目并提示失败。
- 删除成功后，同一 SHA-256 的内容可以重新上传（索引条目已移除）；该文件在手机端对应的缩略图和原图缓存也会被清理。

### 电脑上手动删除原文件（不经过接口）

如果直接在电脑磁盘上删除备份原文件、但没有删索引：`GET /api/files`、`sources`、`GET /api/me` 的统计会跳过原文件已不存在的条目，缩略图接口返回 `404 FILE_MISSING`。索引条目不会被主动删除（文件恢复后还能重新出现）；手机端清缓存并刷新列表后不会再看到这些条目。若之后重新上传相同 SHA-256，`complete` 会用新文件替换失效条目。

### 手机端删除电脑端备份文件

首页长按缩略图进入多选，点「删除」并二次确认后，手机端先在本地备份记录里找出与选中电脑端文件对应的手机原片（按 `backed_up_sha` 的 SHA-256 精确匹配；旧记录无 SHA 时按规范化文件名 + 大小匹配，并校验相册原片的 `assetId:modifiedMillis` 未变化），调用系统删除（Android 11+ 弹系统确认框；用户取消则整体中止，不删电脑端）；手机原片实际删除后再逐个调用 `DELETE /api/files/:id`，成功后删除本机对应的缩略图/原图缓存、从列表和来源统计中移除该条目并提示，同时清理已删除手机原片对应的 `backed_up` / `backed_up_sha` 记录。手机里找不到对应原片（或未授权相册）时只删除电脑端；电脑端部分失败时保留失败条目与缓存，可重试。

### 手机端缓存与「清除缓存数据」

- 缩略图缓存：`<手机临时目录>/tunwell_cache/thumbs/<fileId>.jpg`；点击查看/恢复时下载的原图或原视频：`.../originals/<fileId>_<文件名>`（下载中的临时文件带 `.part` 后缀）。
- 「设置 → 清除缓存数据」二次确认后清空整个 `tunwell_cache` 目录和 Flutter 内存图片缓存；不影响配对 Token、本地已备份记录、电脑端备份或手机相册，之后从电脑重新加载。
- 删除电脑端文件成功时会同步清理该文件的缩略图与原图缓存；清理过程中正在进行的缩略图/原图请求不会把旧文件写回缓存。
- 若电脑端文件已被手动删除，手机端刷新列表时服务端不再返回该条目，清缓存后也不会重新下载到已删除文件。

### 手机端清理已备份原片（同时删除手机原片与电脑端备份）

清理页删除的是**已备份到电脑的原片**，并会同步删除电脑端对应的备份文件（调用上面的 `DELETE /api/files/:id`）。

- 本地备份记录 `backed_up`（`assetId:modifiedMillis` → 备份时间）之外，新增 `backed_up_sha`（同上 key → 备份时的 SHA-256），由备份引擎在 `complete` 成功后写入，存于 SharedPreferences。
- 清理前手机端分页拉取 `GET /api/files?limit=100&offset=…` 全部条目建立核对索引：
  - 本地记录有 SHA-256 时按 SHA-256 精确匹配（电脑端重名追加 ` (1)` 后缀也能对上；哈希不匹配时不回退到文件名）；
  - 旧记录没有 SHA-256 时按去掉 ` (n)` 后缀的文件名 + 文件大小匹配；
  - 只认可 `deviceId` 等于本机设备 ID 的备份（本机 `deviceId` 为空时不过滤，兼容旧配对数据）。
- 只列出核对通过的原片；核对不上（电脑端找不到对应备份或文件读不到）或连不上电脑时不允许删除。连不上电脑时页面提示「无法核对电脑端备份」并禁止删除。
- 核对索引同时保存每个匹配键对应的电脑端文件（`fileId`），用于删除时同步删除电脑端备份。
- 勾选/全选后二次确认，再调用 Android 系统删除（`MediaStore.createDeleteRequest`，Android 11+ 弹系统确认框；用户在系统弹窗取消则返回空列表，不删任何记录，也不删电脑端文件）。
- 手机原片实际删除成功后，再逐个调用 `DELETE /api/files/:id` 删除对应电脑端备份（与手机实际删除的原片一一对应）；电脑端部分失败时保留失败文件并提示可在首页「我的备份」重试。
- 实际删除成功后清理本地 `backed_up` / `backed_up_sha` 记录；相册里已不存在但仍有本地记录的残留 key 会在下次进入清理页扫描时自动清理。
- 删除同时影响手机相册和电脑备份，操作不可恢复。

### 桌面端本地 IPC（不走 HTTP）

- `sync:open-dir`：在系统文件管理器中打开备份目录（`fs.mkdirSync` 后 `shell.openPath`），返回 `{ ok, error? }`。桌面端不再展示已备份文件列表，只提供「打开备份目录 / 复制路径」快速定位。
- `sync:pairing-code` / `sync:devices` 等配对管理接口保持不变。

## 存储布局

```text
<备份目录>/                      默认 ~/TunwellBackup（可配置）
  2025/05/IMG_0001.jpg           按手机文件修改时间（mtime）归入 年/月；同名不同内容自动加 " (1)"
  .tunwell/index.json            已备份索引（sha256 → 条目），临时文件 + rename 原子写入
  .tunwell/uploads/<sid>.part    上传中的分片临时文件
  .tunwell/uploads/<sid>.json    上传会话（断点续传），24 小时过期自动清理
  .tunwell/thumbs/<fileId>.jpg   移动端上传的缩略图缓存（临时文件 + rename 原子写入）
<Electron userData>/
  sync-devices.json              已配对设备（id/name/model/tokenHash/uidHash），切换备份目录无需重新配对
  feishu-webhook.dat             飞书机器人 Webhook（safeStorage 加密；不可用时 Base64 混淆）
  wechat-push.dat                微信模板消息配置（AppID/AppSecret/OpenID/模板 ID，safeStorage 加密；不可用时 Base64 混淆）
```

文件名清洗：同时按 `/`、`\` 取 basename 防路径穿越；替换控制字符与 Windows 非法字符；去掉结尾点/空格；规避 Windows 保留设备名（CON/PRN/NUL/COM1 等）；超长截断并保留扩展名。

## 错误格式

所有错误响应为 JSON：`{ "error": "中文提示", "code": "MACHINE_CODE" }`，409 的 `INCOMPLETE` / `OFFSET_MISMATCH` 额外带 `received`。

非 JSON 响应（Cloudflare 错误页 / 404 文本 / 其他服务的网页）客户端会先重试 2 次，仍失败再按状态码与响应体分类提示：

| 现象 | 客户端提示 | 常见原因 |
| --- | --- | --- |
| 200 且响应体是 HTML | 该地址返回的是网页而不是相坞备份服务 | 同一个固定域名隧道在其他电脑/容器上还有 `cloudflared` 在线（Cloudflare 会把请求随机转发到那台机器）；或 Public Hostname 没指向本机代理端口 |
| 404 `NOT_FOUND` / 纯文本 | 地址路径不正确 / 找不到备份服务接口 | 地址没带 `/__tunwell/sync`（App 会自动补全，手动拼地址时注意） |
| 502 / 503 / 504 / 530 | 电脑端隧道当前不可用 | 电脑端离线或隧道未启动 |
| 连接超时 / 网络错误 | 连不上服务器（`NetworkException`） | 断网、地址填错；客户端会改试备用地址 |

二进制接口（`/api/files/:id/thumb` 的 GET/PUT、`/api/files/:id/content` 的 GET）同样做分流防护：响应不是预期的图片/文件（`Content-Type` 为 HTML/JSON、内容以 `<` 开头、缩略图不是合法图片头、下载长度与 `Content-Length` 不一致）时按可重试错误处理，重试 5~6 次后再切换备用地址；服务端明确返回 `404 FILE_NOT_FOUND / FILE_MISSING / THUMB_NOT_FOUND` 时立即按业务结果处理（不重试）。手机端本地缓存缩略图/原图时会校验文件头，发现旧版本误存的网页会自动删除重下。

客户端探测与电脑端自检：电脑端隧道启动后会从公网侧连续探测 `GET /__tunwell/sync/api/health` 6 次，只要有一次没拿到 `tunwell-sync` 的 JSON 就在「手机备份」卡片给出告警（提示可能被其他 `cloudflared` 分流）。

## 范围

- 备份：手机 → 电脑，8MB 分片 + 断点续传 + SHA-256 去重。
- 浏览与恢复：移动端可浏览电脑端已备份的图片/视频缩略图、点击加载原图、从电脑恢复指定文件到手机相册。
- 删除备份（手机 + 电脑）：移动端可在首页长按多选后同时删除电脑端备份文件与手机相册里对应的原片（同时清理本机对应缓存；手机里找不到对应原片时只删电脑端）；电脑端手动删除的文件也不再出现在手机列表。
- 缓存管理：移动端可清除缩略图与原图缓存；设置页有「清除缓存数据」入口。
- 清理已备份原片：移动端可手动勾选删除已备份到电脑的手机原片，并同步删除电脑端对应备份（删除前与电脑端备份核对；取消系统确认时不删任何文件）。
