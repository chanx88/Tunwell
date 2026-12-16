# Tunwell

把本机（macOS / Windows / Linux）上跑的网页、API、开发服务器，通过 Cloudflare Quick Tunnel 一键暴露成公网地址。不需要服务器、不需要公网 IP、不需要域名，也不需要 Cloudflare 账号。

> Quick Tunnel 是 Cloudflare 提供的临时隧道：地址随机、每次重启都会变，且没有可用性 SLA。适合自用、演示、临时调试，不适合生产环境长期服务。

## 功能

- 配置多条路由，最长前缀优先：既支持「路径前缀 → 本机服务地址」反向代理（可选剥离前缀、支持 WebSocket），也支持「路径前缀 → 本地文件夹」静态目录托管
- 静态目录托管：把前端 `dist` 等文件夹直接暴露成网站，支持 SPA `index.html` 回退、MIME/etag，并做了目录穿越防护
- 内置本地反向代理（默认 `127.0.0.1:8080`，端口占用自动顺延），自动改写 `Host` 头以兼容 Vite 等开发服务器的域名校验
- 两种隧道模式：**临时域名**（Quick Tunnel，返回 `https://xxx.trycloudflare.com`）与**固定域名**（Named Tunnel，用你自己的域名且重启不变）
- Token 经系统钥匙串加密保存（macOS Keychain / Windows DPAPI / Linux libsecret），不明文出现在配置文件或界面
- 托盘常驻、关闭窗口隐藏到托盘、开机自启、防休眠断线（macOS 用 `caffeinate`，其他平台用系统电源锁）
- 浅色/深色主题与 5 种主题色；顶部状态点、设置抽屉、可拉伸的运行日志弹窗
- Cloudflare 429 限流时自动退避重试（30s / 60s / 90s），可随时取消
- 每天自动检查 GitHub 新版本，发现更新后提示，用户点击后下载并安装

## 安装（普通用户）

在 [Releases 页面](https://github.com/dcc123456/Tunwell/releases) 下载**最新**版本：

| 系统 | 安装包 | 说明 |
| --- | --- | --- |
| macOS (Apple Silicon) | `Tunwell-<版本>-arm64.dmg` | 打开后拖入「应用程序」；未签名，首次可右键 → 打开 |
| Windows | `Tunwell-Setup-<版本>.exe` | 双击安装；SmartScreen 提示时选「仍要运行」 |
| Linux (x64) | `Tunwell-<版本>.AppImage` 或 `tunwell_<版本>_amd64.deb` | AppImage 需可执行权限；部分发行版需要 `libfuse2` |

首次打开后：

1. 在「服务路由」里把目标地址改成你本机实际在跑的服务，例如 `http://127.0.0.1:5173`、`http://127.0.0.1:3000/api`
2. 点击「启动隧道」，等待几秒，界面会显示公网地址
3. 复制公网地址到任意外网设备/浏览器即可访问；关闭窗口只会隐藏到托盘，隧道继续运行
4. 配置（主题、开机自启、防休眠、代理端口、协议）都在右上角「⚙ 设置」抽屉里；运行日志在「☰ 日志」弹窗里，可拖动右下角调整大小

### 用静态目录暴露一个前端项目（类似 nginx）

1. 先在本地构建出静态文件夹（例如 `npm run build` 得到的 `dist/`）
2. 在「服务路由」点「+ 添加路由」，把该行的「类型」切换为**静态目录**，点「选择」选中这个 `dist` 文件夹
3. 路径前缀保持 `/` 表示站点根；若想挂在子路径（如 `/demo`），填 `/demo`，访问 `/demo/xxx` 会映射到目录内的 `xxx`
4. 启动隧道后，外网即可直接访问这个站点；单页应用（React/Vue Router）的 history 路由会自动回退到 `index.html`

### 用固定域名替代临时地址（Named Tunnel）

临时地址每次重启都会变。若要固定域名（如 `tunwell.example.com`），需要自备一个 Cloudflare 账号和已绑定的域名：

1. 在 Cloudflare Zero Trust 后台 → **Networks → Tunnels** 创建一个 Tunnel，复制它的 **Token**
2. 在该 Tunnel 的 **Public Hostname** 里添加一条：域名填 `tunwell.example.com`，Service 选 `HTTP` 且地址为 `127.0.0.1:8080`（与 Tunwell 的本地代理端口一致）
3. 在 DNS 里把该域名 CNAME 指向隧道（Cloudflare 后台通常会自动配置）
4. 在 Tunwell 右上角「⚙ 设置 → 域名模式」切到**固定域名**，填入域名，并把 Token 粘贴到「Tunnel Token」后点「保存」
5. 启动隧道，界面会显示你配置的固定域名，重启后保持不变

> Token 只保存在本机：优先用系统钥匙串加密；若系统不支持加密，会以 Base64 混淆方式保存并在设置里提示。Token 不会出现在配置文件，也不会回传到界面（保存后输入框即清空）。

配置文件位置（一般不需要手改）：

- macOS：`~/Library/Application Support/Tunwell/config.json`
- Windows：`%APPDATA%\Tunwell\config.json`
- Linux：`~/.config/Tunwell/config.json`

## 让 AI 帮你安装 / 配置

把下面任意一段直接发给你的 AI 助手（WorkBuddy / Claude / ChatGPT 等）即可。AI 可以直接在你的电脑上执行命令并排障。

**从源码安装并启动：**

```text
请帮我从源码安装并启动 Tunwell，仓库地址：https://github.com/dcc123456/Tunwell
请依次执行：git clone、npm ci、npm run icons、npm run setup、npm run build、npm start。
如果本机没有 Node.js 22 请先帮我装好；如果 cloudflared 下载失败请自行换镜像或排查网络；
启动后确认界面显示“未启动”且日志里能看到版本检查记录。所有步骤你自己完成，不要让我敲命令。
```

**配置要暴露的本机服务：**

```text
请帮我配置 Tunwell：把本机 5173 端口的前端和 3000 端口的 API 暴露出去。
前端路由为 /，API 路由为 /api（不剥离前缀），然后启动隧道并把公网地址告诉我。
配置文件一般在 ~/Library/Application Support/Tunwell/config.json（macOS）。
```

**把本地 dist 文件夹暴露成网站：**

```text
请帮我配置 Tunwell 用静态目录模式暴露我本地的前端构建产物：
路径为 /，类型选静态目录，目录指向项目里的 dist 文件夹，然后启动隧道并把公网地址告诉我。
如果我不知道 dist 在哪，请自行在项目目录下找 npm run build 的产物。
```

**配置固定域名（需要提供 Token）：**

```text
请帮我配置 Tunwell 使用固定域名模式：域名是 <我的域名>，Cloudflare Tunnel Token 是 <我的 token>。
请在设置里切到固定域名、填好域名并保存 Token，然后启动隧道确认显示的是固定域名。
Token 不要写进任何配置文件或日志。
```

**排查访问失败：**

```text
Tunwell 显示公网地址但外网访问失败/报 429/报 Vite Blocked request，
请帮我看运行日志和本机服务状态，判断是 Cloudflare 限流、VPN/代理出口 IP、目标服务没启动还是 Host 校验问题，并直接修好。
```

## 开发者指南

项目语言为 **TypeScript**：Electron 主进程（`electron/*.ts`）编译到 `dist-electron/`，渲染层（`src/*.tsx`）由 Vite 构建到 `dist/`。

```bash
npm ci
npm run icons          # 生成托盘/应用图标（离线生成）
npm run setup          # 下载当前平台的 cloudflared 到 resources/bin/
npm run typecheck      # 主进程 + 渲染层类型检查
npm run dev            # Vite + Electron 开发模式
npm test               # 本地反向代理离线单测
npm run build          # 编译 TS + 构建前端
npm run dist:mac       # 打包 macOS dmg/zip
npm run dist:win       # 打包 Windows nsis 安装包
npm run dist:linux     # 打包 AppImage/deb
```

## 更新机制

- 应用启动 3 秒后检查一次 GitHub `releases/latest`，之后每 24 小时检查一次；比较 `tag_name` 与当前版本
- 有新版本时：页面**顶部**出现更新横幅（含版本、进度条）与红点提示、托盘菜单出现「有新版本 · 点击更新」，同时发系统通知
- 只有用户点击后才开始下载：Windows 下载 NSIS 安装包并静默安装（`/S`，安装前退出自身）；macOS 打开 dmg 由用户拖入应用程序；Linux 打开 AppImage/deb
- 下载进度用 GitHub API 返回的准确包大小计算（不依赖易丢失的响应头），实时显示百分比与已下载/总大小；**随时可暂停 / 继续（HTTP Range 断点续传）/ 取消**，临时文件用 `.part` 后缀，取消即清理
- 检查失败（离线、GitHub API 限流）只在日志里降级记录，不影响隧道使用

## 已知限制

- Quick Tunnel 地址随机且每次重启变化；Cloudflare 不保证可用性
- 短时间内频繁申请隧道可能触发 HTTP 429（按**公网出口 IP** 限流，仅临时域名模式）；若持续出现，请关闭 VPN/代理/加速器或更换网络
- 固定域名（Named Tunnel）需要自备 Cloudflare 账号、域名与 Tunnel Token；部分 Linux 桌面环境无 keyring，Token 只能以混淆方式保存，安全性弱于系统钥匙串
- 目前发布包中 macOS 仅提供 arm64（Apple Silicon）版本；Windows/Linux 为 x64
- 应用未签名/公证，首次运行可能被系统安全提示拦截，需要手动放行
