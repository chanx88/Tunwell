# Tunwell 手机备份（Android）

把 Android 相册里的照片和视频备份到家里旧电脑上的 Tunwell 桌面端，解决手机内存不足。

- 技术栈：Flutter / Dart（`material_ui`、`photo_manager`、`dio`、`flutter_foreground_task`、`flutter_secure_storage`、`connectivity_plus`）
- 首版只做备份：不会删除或修改手机里的照片和视频
- 支持选择备份范围：默认备份全部照片和视频，也可只勾选部分文件或整本相册备份（设置持久化，自动备份同样生效）
- 连接方式：粘贴电脑端/飞书推送的公网地址（经 Cloudflare 隧道，自动补 `/__tunwell/sync` 前缀），或同一 Wi-Fi 下的局域网地址 `http://<电脑IP>:9527`
- 自动上报手机型号：配对时随 `deviceModel` 上报，之后每次连接带 `X-Device-Model` 请求头（已配对的老设备自动补全），电脑端据此按手机名/型号筛选已备份文件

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
| `lib/core/server_url.dart` | 地址归一化、从飞书推送文案提取地址（纯函数，有单测） |
| `lib/api/sync_api.dart` | 配对 / 设备信息 / 分片上传 / 校验完成客户端与异常分类 |
| `lib/services/backup_engine.dart` | 相册扫描、本地已备份跳过、SHA-256、8MB 分片断点续传、并发 2 路、失败重试 |
| `lib/services/settings_store.dart` | 设置与已备份清单（SharedPreferences）+ 设备 Token（系统安全存储） |
| `lib/services/foreground_service.dart` | 备份期间前台服务保活与通知栏进度 |
| `lib/pages/connect_page.dart` | 连接设置：粘贴地址、备用地址、配对码、解除配对 |
| `lib/pages/select_page.dart` | 备份范围：全部 / 仅勾选（按文件或按相册勾选，支持筛选与全选） |
| `lib/pages/home_page.dart` | 首页：连接状态、进度与速度、自动备份条件、失败列表 |
| `android/app/src/main/kotlin/.../MainActivity.kt` | 原生通道 `tunwell/native`：充电状态 `isCharging`、手机型号 `deviceModel` |
