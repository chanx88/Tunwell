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
- **手机备份（Android）**：手机与电脑配对后，把相册里的照片/视频分片上传到本机（按 `年/月` 存放、SHA-256 去重、断点续传、失败重试），把旧电脑当成家庭相册服务器，解决手机内存不足；首版只备份，不删除手机原片
- **飞书机器人推送**：隧道启动后自动把最新公网地址（含局域网地址）发到飞书群；临时域名每次变化后，把新地址粘贴到手机 App 即可，无需重新配对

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

## 手机备份（把旧电脑当家庭相册服务器）

手机端是独立的 Android App（Flutter，源码在 `mobile/`），电脑端就是 Tunwell 本身：应用运行期间「手机备份」服务常驻，局域网可直连，外网走现有 Cloudflare 隧道。

1. **电脑端确认服务运行**：打开 Tunwell，主界面「手机备份」卡片显示「运行中 · 端口 9527」；默认备份到 `~/TunwellBackup`（Windows 为 `C:\Users\<你>\TunwellBackup`），可在「⚙ 设置 → 手机备份」里修改目录、端口，或关闭局域网访问。
2. **配置飞书推送（推荐，没有域名也能外网访问）**：飞书群 → 设置 → 群机器人 → 添加机器人 → 自定义机器人 → 复制 Webhook 地址 → 粘贴到 Tunwell「⚙ 设置 → 手机备份 → 飞书机器人 Webhook」并保存（无需开启签名校验）。之后每次启动隧道都会自动把公网地址 + 局域网地址推送到飞书；也可以点「立即推送当前地址」手动测试。已自备固定域名（Named Tunnel）的用户直接填固定域名即可，推送只作提醒。
3. **安装手机 App**：用源码构建 `cd mobile && flutter build apk --release`，把 `mobile/build/app/outputs/flutter-apk/app-release.apk` 传到手机安装（需要 JDK 17+ 与 Android SDK）。
4. **配对**：电脑端「手机备份」卡片点「生成配对码」（6 位数字，5 分钟有效、仅可使用一次）；手机打开 Tunwell → 粘贴飞书推送里的公网地址（或同一 Wi-Fi 下填卡片上的局域网地址）→ 输入配对码 → 完成。
5. **选择备份范围（可选）**：首页「备份范围」默认是「全部照片和视频」；点右侧「选择」可以切换为「只备份勾选的内容」，在「按文件勾选」里逐张勾选照片/视频（可按相册筛选、全选），或在「按相册勾选」里整本勾选相册（相册以后新增的文件也会自动备份）。保存后「开始备份」和自动备份都只处理勾选的内容，未勾选的不会上传。
6. **备份**：手机首页点「开始备份」。在家连 Wi-Fi 时建议把局域网地址填到「备用地址」，外网地址不通时会自动改用局域网直连；出门在外用飞书推送的公网地址。可开启「自动备份」，并按需勾选「仅 Wi-Fi」「仅充电时」。
7. **在电脑端筛选并查看已备份文件**：「手机备份」卡片的「已备份文件」列表会显示每个文件的来源手机名与手机型号；点上方的设备筛选按钮（如「我的手机 · Xiaomi 14」）只查看某台手机的备份，点「查看」用系统默认程序打开文件、点「文件夹」在访达/资源管理器中定位；文件超过 20 个时点「加载更多」。手机型号在配对时自动上报，已配对的老设备会在下次连接时自动补全型号，无需重新配对。

说明：

- **首版只备份**：不会删除或修改手机里的照片和视频。
- **临时域名会变**：Quick Tunnel 每次重启地址都会变化，收到飞书新消息后，在手机「连接设置」粘贴新地址并点「只保存地址（无需重新配对）」即可；Token 不变。
- **固定域名连不上 / 手机提示「返回的是网页」**：同一个固定域名（同一个 Tunnel Token）如果还在其他电脑或容器里跑着 `cloudflared`，Cloudflare 会把请求随机转发到那台机器，表现为时好时坏、手机报「该地址返回的是网页而不是 Tunwell 备份服务」。电脑端隧道启动后会自动从公网侧探测 6 次并在「手机备份」卡片告警；解决办法是停掉其他机器上的 `cloudflared`，或为 Tunwell 单独创建一个隧道/子域名。
- **大视频**：Cloudflare 免费版单请求体上限 100MB，协议层已用 8MB 分片 + 断点续传规避；已传分片在电脑端 `.tunwell/uploads/` 暂存，App 或电脑重启后都能接着传。
- **后台保活**：备份时通知栏会显示「Tunwell 正在备份」进度；请勿从最近任务划掉 App（会中断备份，重新打开后再次开始会自动续传）。自动备份在打开 App、切回前台或 Wi-Fi 重连时触发。
- **安全**：配对码一次性且防爆破；设备 Token 只存在手机系统安全存储里，电脑端只保存其 SHA-256；飞书 Webhook 与 Tunnel Token 一样经系统钥匙串加密保存；所有备份接口都要 Token 鉴权，公网地址被扫描到也无法上传或读取。
- 协议细节见 [docs/sync-protocol.md](docs/sync-protocol.md)。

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
- 手机备份首版仅支持 Android，且只做备份（不支持删除手机原片；电脑端可按手机名/型号筛选并打开已备份文件，暂不提供应用内预览）
- Quick Tunnel 临时域名每次重启都会变化，需要从飞书推送复制新地址到手机 App（Token 不变，无需重新配对）
- 手机自动备份在打开 App / 切回前台 / Wi-Fi 重连时触发；从最近任务划掉 App 会中断备份，重新打开后从断点续传。Android 15+ 对 dataSync 前台服务有 6 小时/24 小时时长限制，首次全量备份超大相册建议在家用局域网分批完成
- 走 Cloudflare 隧道时上传速度取决于家宽上行与隧道链路；局域网直连最快
