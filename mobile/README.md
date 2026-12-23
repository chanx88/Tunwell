# 相坞手机备份（Android）

把 Android 相册里的照片和视频备份到家里旧电脑上的相坞（Dockwell）桌面端，解决手机内存不足；也可以随时在手机上浏览电脑端已备份的相册，把指定文件恢复到手机，或同时删除手机原片与电脑端备份并清理本机缓存。

> 品牌已更名为「相坞 · Dockwell」；为保证覆盖安装与免配对兼容，Android 包名（`com.tunwell.tunwell_mobile`）、原生通道（`tunwell/native`）与协议前缀（`/__tunwell/sync`）保持不变。

- 技术栈：Flutter / Dart（`material_ui`、`photo_manager`、`dio`、`video_player`、`flutter_foreground_task`、`flutter_secure_storage`、`connectivity_plus`）
- 删除同时删手机和电脑：备份过程不会自动删除或修改手机里的照片和视频；手动进入「清理已备份原片」或首页多选删除时，会同时删除手机原片和电脑上的对应备份（见下）
- 备份前选择文件：每次点「备份」先进入「选择要备份的文件」页，勾选照片/视频后开始备份，或直接「备份全部」；不再持久化「备份范围」设置（自动备份仍备份全部，已备份的自动跳过）
- 连接方式：粘贴电脑端/飞书/微信推送的公网地址（经 Cloudflare 隧道，自动补 `/__tunwell/sync` 前缀），或同一 Wi-Fi 下的局域网地址 `http://<电脑IP>:9527`
- 配对码只在首次配对时使用：配对后手机保存设备 Token，同时上报设备标识 `deviceUid`（Android ID 的哈希）；之后同一台手机换地址、重装 App 都无需再输配对码，自动免配对重连（`POST /api/reauth`）
- 首页即相册：按手机型号筛选，默认展示「图片」缩略图（每张压缩到 50KB 以内），3 列网格；点击进入查看页先显缩略图再加载原图，视频可直接播放；长按进入多选，可把选中文件恢复到手机相册，或同时删除手机原片与电脑端备份（同时清理本机对应缓存）
- 设置页集中管理：连接状态与检测、服务器地址、自动备份 / 仅 Wi-Fi / 仅充电时、后台保活、立即备份、清除缓存数据、本机信息、重新配对 / 解除配对
- 缩略图 ≤50KB：备份上传图片/视频时，后台 isolate 用 `image` 包把系统缩略图重新压缩到 50KB 以内（逐档降质量、必要时缩小尺寸）再 `PUT /api/files/:id/thumb`，原图完整保留；列表页只加载压缩图，点击查看时再下载原图
- 固定域名隧道被分流返回网页时自动重试：缩略图 / 原文件下载 / 缩略图上传都会校验响应（非图片或 HTML 网页视为被分流并重试 5~6 次），并校验本地缓存文件头，旧版本误缓存的网页会自动清除重下
- 旧备份缩略图自动补全：没有缩略图时先下载原图（后台 isolate 压缩为 ≤50KB 的 JPEG）显示并缓存，同时把生成的缩略图 `PUT /api/files/:id/thumb` 回传电脑端；旧版本上传的超大缩略图也会重新压缩到 50KB 以内并回传替换；缩略图加载失败不会永久缓存，刷新或稍后自动重试
- 缓存与清除：首页缩略图缓存在手机临时目录 `tunwell_cache/thumbs/`，点进查看/恢复时原图或原视频缓存在 `tunwell_cache/originals/`；「设置 → 清除缓存数据」二次确认后清空整个缓存目录和内存图片缓存，之后重新从电脑加载。清除缓存不影响配对、本地已备份记录、电脑端备份和手机相册
- 删除备份（手机 + 电脑）：首页长按进入多选，点「删除」并二次确认后，先按本地备份记录（SHA-256 精确匹配；旧记录按规范化文件名 + 大小）在手机相册里找出对应原片，调用系统删除（Android 11+ 弹系统确认框；取消则整体中止，不删电脑端），再逐个调用 `DELETE /api/files/:id` 从电脑端删除选中文件，并清除本机对应缓存与本地备份记录。手机里找不到对应原片（或未授权相册）时只删除电脑端；部分电脑端删除失败时保留失败文件和缓存并提示；电脑端文件已不存在时按已删除处理
- 电脑端手动删除文件：直接在电脑磁盘上删掉备份原文件后，列表和来源统计会隐藏这些缺失文件，缩略图接口返回 404；手机端刷新列表后不再显示，清除缓存也不会重新下载到已删除文件
- 自动上报手机型号：配对时随 `deviceModel` 上报，之后每次连接带 `X-Device-Model` 请求头（已配对的老设备自动补全）
- 清理已备份原片：从「设置 → 清理已备份原片」或「选择要备份的文件」页右上角进入。只列出本地备份记录里已有、并且与电脑端 `GET /api/files` 全部条目核对通过的原片（新备份记录按 SHA-256 精确匹配，旧记录按去掉重名后缀的文件名 + 大小匹配，只认本机设备的备份）；核对不上或连不上电脑时禁止删除。勾选/全选后二次确认，再调用系统删除（Android 11+ 会弹系统确认框）；手机实际删除成功后，再逐个调用 `DELETE /api/files/:id` 删除电脑上对应的备份，并清理本地备份记录。取消系统确认时电脑端不做任何删除；电脑端部分失败时会提示可在首页重试。

## 开发

```bash
flutter pub get
flutter analyze
flutter test
flutter build apk --release   # 产物 build/app/outputs/flutter-apk/app-release.apk
```

需要 Flutter 3.50+、JDK 17+、Android SDK。协议见 [../docs/sync-protocol.md](../docs/sync-protocol.md)。

## 代码结构

| 路径 | 说明 |
| --- | --- |
| `lib/core/server_url.dart` | 地址归一化、从飞书/微信推送文案提取地址（纯函数，有单测） |
| `lib/api/sync_api.dart` | 配对 / 免配对重连 `reauth` / 设备信息 / 分片上传 / 文件列表 / 删除文件 / 缩略图 / 原文件流式下载与 Range、异常分类 |
| `lib/models.dart` | 数据模型：`BackedUpFile`、`FilePage`、`DeviceSource`、`ModelGroup`（按型号分组合并）等 |
| `lib/services/backup_engine.dart` | 相册扫描、本地已备份跳过、SHA-256、8MB 分片断点续传、并发 2 路、失败重试、上传 ≤50KB 压缩缩略图 |
| `lib/services/backup_repository.dart` | 已备份画廊数据源：主/备地址回退、401 自动 `reauth`、分页加载（含 `fetchAllFiles` 全量拉取）、图片/视频与型号筛选、缩略图与原图缓存、清除缓存、删除电脑端文件并清理本机缓存、恢复文件到相册 |
| `lib/services/cleanup_service.dart` | 清理已备份原片：`RemoteBackupIndex` 电脑端备份核对索引（SHA-256 / 规范化文件名+大小、按设备过滤，返回匹配的电脑端文件）、`scanBackedUpAssets` 扫描并核对本地已备份原片、`matchLocalRecords` / `matchLocalAssets` 反向匹配手机原片（供首页删除联动）、`deleteLocalAssets` / `deleteLocalAssetIds` 调用系统删除 |
| `lib/services/thumb_codec.dart` | 缩略图编码：把图片缩放并逐档压缩为 ≤50KB 的 JPEG（`encodeThumbJpeg`、`kThumbMaxBytes`） |
| `lib/services/device_identity.dart` | 读取并缓存本机型号 `deviceModel` 与设备标识 `deviceUid` |
| `lib/services/settings_store.dart` | 设置与已备份清单（SharedPreferences，含已备份文件 SHA-256 `backed_up_sha`）+ 设备 Token（系统安全存储） |
| `lib/services/foreground_service.dart` | 备份期间前台服务保活与通知栏进度 |
| `lib/pages/home_page.dart` | 首页「我的备份」：连接状态、图片/视频分段、型号 chips、缩略图网格、多选恢复到手机/同时删除手机原片与电脑备份、备份进度与自动备份触发 |
| `lib/pages/media_viewer_page.dart` | 查看页：图片（缩略图占位→原图、双指缩放）、视频播放（`video_player`）、恢复到手机相册 |
| `lib/pages/settings_page.dart` | 设置页：首次配对 / 免配对连接、连接检测与刷新、服务器地址、自动备份开关、清除缓存数据、本机信息、重新配对 / 解除配对 |
| `lib/pages/select_page.dart` | 选择要备份的文件：相册筛选、逐张勾选 / 全选 / 清空、标注已备份，返回 `BackupPick`（备份全部或所选文件）；右上角可进入清理已备份原片 |
| `lib/pages/cleanup_page.dart` | 清理已备份原片：核对电脑端备份、网格多选/全选、大小统计、二次确认、系统删除手机原片后同步删除电脑备份与结果提示 |
| `android/app/src/main/kotlin/.../MainActivity.kt` | 原生通道 `tunwell/native`：充电状态 `isCharging`、手机型号 `deviceModel`、设备标识 `deviceUid` |
