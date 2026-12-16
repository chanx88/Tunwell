# Tunwell

把本机（macOS / Windows / Linux）上跑的网页、API、开发服务器，通过 Cloudflare Quick Tunnel 一键暴露成公网地址。不需要服务器、不需要公网 IP、不需要域名，也不需要 Cloudflare 账号。

> Quick Tunnel 是 Cloudflare 提供的临时隧道：地址随机、每次重启都会变，且没有可用性 SLA。适合自用、演示、临时调试，不适合生产环境长期服务。

## 功能

- 配置多条「路径前缀 → 本机服务地址」路由，最长前缀优先，可选剥离前缀
- 内置本地反向代理（默认 `127.0.0.1:8080`，端口占用自动顺延），支持 WebSocket，自动改写 `Host` 头以兼容 Vite 等开发服务器的域名校验
- 一键启动/停止 Cloudflare Quick Tunnel，返回可直接分享的 `https://xxx.trycloudflare.com` 地址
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
- 有新版本时：界面出现「立即更新」提示、托盘菜单出现「有新版本 · 点击更新」，同时发系统通知
- 只有用户点击后才开始下载：Windows 下载 NSIS 安装包并静默安装（`/S`，安装前退出自身）；macOS 打开 dmg 由用户拖入应用程序；Linux 打开 AppImage/deb
- 检查失败（离线、GitHub API 限流）只在日志里降级记录，不影响隧道使用

## 已知限制

- Quick Tunnel 地址随机且每次重启变化；Cloudflare 不保证可用性
- 短时间内频繁申请隧道可能触发 HTTP 429（按**公网出口 IP** 限流）；若持续出现，请关闭 VPN/代理/加速器或更换网络
- 目前发布包中 macOS 仅提供 arm64（Apple Silicon）版本；Windows/Linux 为 x64
- 应用未签名/公证，首次运行可能被系统安全提示拦截，需要手动放行

## 项目规则（给 AI / 贡献者）

1. **代码必须使用 TypeScript**（`electron/*.ts`、`src/*.tsx`）；新增功能需通过 `npm run typecheck`
2. **每完成一个功能，就自动 `git commit` + `git push` 到 main**，不需要等用户确认
3. **禁止擅自打 tag**：只有用户明确说「打tag」时才创建/推送 tag
4. **禁止擅自发布 release**：只有用户明确说「release」时才发布
5. 改动发布流程或版本号前先确认用户意图；CI 失败时自行修复后重新推送
