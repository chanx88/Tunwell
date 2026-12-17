import { useEffect, useRef, useState } from 'react';
import { ACCENT_COLORS } from '../electron/types';
import type { AppConfig, RuntimeState, Route, Protocol, UpdateState, TokenStatus } from '../electron/types';

const EMPTY_RUNTIME: RuntimeState = { status: 'stopped', publicUrl: null, proxyPort: null, error: null, logs: [] };
const EMPTY_UPDATE: UpdateState = {
  status: 'idle', version: null, notes: null, progress: 0, error: null, downloadUrl: null,
  downloadSize: 0, downloadedBytes: 0,
};

function formatBytes(n: number): string {
  if (!Number.isFinite(n) || n <= 0) return '0 B';
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
  return `${(n / 1024 / 1024).toFixed(1)} MB`;
}
const EMPTY_TOKEN: TokenStatus = { configured: false, encryptionAvailable: false };

const STATUS_TEXT: Record<RuntimeState['status'], string> = {
  stopped: '未启动',
  starting: '启动中…',
  running: '运行中',
  stopping: '停止中…',
  error: '出错',
};

function uniquePath(routes: Route[], base = '/api') {
  const used = new Set(routes.map((r) => r.path));
  if (!used.has(base)) return base;
  let i = 2;
  while (used.has(`${base}-${i}`)) i += 1;
  return `${base}-${i}`;
}

export default function App() {
  const [config, setConfig] = useState<AppConfig | null>(null);
  const [runtime, setRuntime] = useState<RuntimeState>(EMPTY_RUNTIME);
  const [update, setUpdate] = useState<UpdateState>(EMPTY_UPDATE);
  const [tokenStatus, setTokenStatus] = useState<TokenStatus>(EMPTY_TOKEN);
  const [tokenInput, setTokenInput] = useState('');
  const [tokenSaved, setTokenSaved] = useState(false);
  const [version, setVersion] = useState('');
  const [copied, setCopied] = useState(false);
  const [drawerOpen, setDrawerOpen] = useState(false);
  const [logOpen, setLogOpen] = useState(false);
  const [logsCopied, setLogsCopied] = useState(false);
  const logRef = useRef<HTMLPreElement>(null);
  const skipSave = useRef(true);

  useEffect(() => {
    let alive = true;
    window.api.getState().then(({ config: cfg, runtime: rt, update: u, version: v, token }) => {
      if (!alive) return;
      setConfig(cfg);
      setRuntime((prev) => ({ ...prev!, ...rt }));
      if (u) setUpdate(u);
      if (v) setVersion(v);
      if (token) setTokenStatus(token);
      skipSave.current = true;
    });
    const offState = window.api.onState((s) => setRuntime((prev) => ({ ...prev!, ...s })));
    const offLog = window.api.onLog((logs) => setRuntime((prev) => ({ ...prev!, logs })));
    const offUpdate = window.api.onUpdate(setUpdate);
    return () => {
      alive = false;
      offState();
      offLog();
      offUpdate();
    };
  }, []);

  // 配置改动自动保存（防抖）
  useEffect(() => {
    if (!config) return;
    if (skipSave.current) {
      skipSave.current = false;
      return;
    }
    const t = setTimeout(() => {
      window.api.saveConfig(config);
    }, 400);
    return () => clearTimeout(t);
  }, [config]);

  // 主题：默认浅色
  useEffect(() => {
    document.documentElement.dataset.theme = config?.theme === 'dark' ? 'dark' : 'light';
  }, [config?.theme]);

  // 主题色：写入 CSS 变量，按钮/开关/高亮统一生效
  useEffect(() => {
    const c = ACCENT_COLORS.find((a) => a.id === config?.accent) || ACCENT_COLORS[0];
    const root = document.documentElement;
    root.style.setProperty('--accent', c.value);
    root.style.setProperty('--accent-2', c.value2);
    root.style.setProperty('--accent-soft', `${c.value}1f`);
  }, [config?.accent]);

  useEffect(() => {
    if (logRef.current) logRef.current.scrollTop = logRef.current.scrollHeight;
  }, [runtime.logs, logOpen]);

  // Esc 关闭抽屉/日志弹窗
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== 'Escape') return;
      setDrawerOpen(false);
      setLogOpen(false);
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, []);

  if (!config) {
    return <div className="app loading">加载中…</div>;
  }

  const { status, publicUrl, proxyPort, error, logs } = runtime;
  const locked = status === 'running' || status === 'starting' || status === 'stopping';
  const busy = status === 'starting' || status === 'stopping';

  const updateRoute = (index: number, patch: Partial<Route>) => {
    setConfig((prev) => ({
      ...prev!,
      routes: prev!.routes.map((r, i) => (i === index ? { ...r, ...patch } : r)),
    }));
  };

  const changeRouteType = (index: number, type: Route['type']) => {
    setConfig((prev) => ({
      ...prev!,
      routes: prev!.routes.map((r, i) =>
        i === index
          ? {
              ...r,
              type,
              // 切换类型时给出合理默认值，并清空不再适用的字段
              target: type === 'static' ? '' : r.target || 'http://127.0.0.1:3000',
              dir: type === 'static' ? r.dir : '',
            }
          : r
      ),
    }));
  };

  const handleChooseDir = async (index: number) => {
    const dir = await window.api.chooseDirectory();
    if (dir) updateRoute(index, { dir });
  };

  const addRoute = () => {
    setConfig((prev) => ({
      ...prev!,
      routes: [
        ...prev!.routes,
        { path: uniquePath(prev!.routes), target: 'http://127.0.0.1:3000', dir: '', type: 'proxy', stripPrefix: false, enabled: true },
      ],
    }));
  };

  const removeRoute = (index: number) => {
    setConfig((prev) => ({ ...prev!, routes: prev!.routes.filter((_, i) => i !== index) }));
  };

  const handleStart = async () => {
    const snap = await window.api.start(config);
    setRuntime((prev) => ({ ...prev!, ...snap }));
  };

  const handleStop = async () => {
    const snap = await window.api.stop();
    setRuntime((prev) => ({ ...prev!, ...snap }));
  };

  const handleCopy = async () => {
    if (!publicUrl) return;
    await window.api.copy(publicUrl);
    setCopied(true);
    setTimeout(() => setCopied(false), 1500);
  };

  const handleCheckUpdate = async () => {
    setUpdate(await window.api.checkUpdate());
  };

  const handleInstallUpdate = async () => {
    setUpdate(await window.api.installUpdate());
  };

  const handlePauseUpdate = async () => {
    setUpdate(await window.api.pauseUpdate());
  };

  const handleResumeUpdate = async () => {
    setUpdate(await window.api.resumeUpdate());
  };

  const handleCancelUpdate = async () => {
    setUpdate(await window.api.cancelUpdate());
  };

  const handleSaveToken = async () => {
    if (!tokenInput.trim()) return;
    const res = await window.api.saveToken(tokenInput.trim());
    if (res.ok) {
      setTokenStatus(res.status);
      setTokenInput('');
      setTokenSaved(true);
      setTimeout(() => setTokenSaved(false), 1800);
    } else {
      setTokenStatus(res.status);
      alert(res.error || '保存 Token 失败');
    }
  };

  const handleClearToken = async () => {
    setTokenStatus(await window.api.clearToken());
    setTokenInput('');
  };

  const handleCopyLogs = async () => {
    await window.api.copy(logs.join('\n'));
    setLogsCopied(true);
    setTimeout(() => setLogsCopied(false), 1500);
  };

  return (
    <div className="app">
      <header className="titlebar">
        <div>
          <h1>
            Tunwell
            <span className={`status-dot dot-${status}`} title={`状态：${STATUS_TEXT[status]}`} />
          </h1>
          <p className="subtitle">把本机服务通过 Cloudflare 隧道暴露到公网</p>
        </div>
        <div className="titlebar-right">
          {update.status === 'available' && (
            <button className="btn btn-update-dot" title={`发现新版本 ${update.version}`} onClick={() => setDrawerOpen(true)}>
              ●
            </button>
          )}
          <button className="btn btn-tool" title="运行日志" onClick={() => setLogOpen(true)}>
            ☰ 日志
          </button>
          <button className="btn btn-tool" title="设置" onClick={() => setDrawerOpen(true)}>
            ⚙ 设置
          </button>
        </div>
      </header>

      {/* 顶部更新横幅：发现新版本 / 下载进度（可暂停·继续·取消） */}
      {(update.status === 'available' ||
        update.status === 'downloading' ||
        update.status === 'paused' ||
        update.status === 'installing') && (
        <div className={`update-banner ub-${update.status}`}>
          <div className="ub-main">
            <div className="ub-text">
              <strong>
                {update.status === 'available' && `发现新版本 ${update.version}`}
                {update.status === 'downloading' && `正在下载 ${update.version}… ${update.progress}%`}
                {update.status === 'paused' && `已暂停 ${update.progress}%`}
                {update.status === 'installing' && `下载完成，正在打开安装包…`}
              </strong>
              {(update.status === 'downloading' || update.status === 'paused') && (
                <span className="ub-sub">
                  {formatBytes(update.downloadedBytes)} / {formatBytes(update.downloadSize)}
                  {update.status === 'paused' && ' · 已暂停'}
                </span>
              )}
              {update.status === 'available' && <span className="ub-sub">点击右侧开始下载，可随时暂停或取消</span>}
            </div>
            <div className="ub-actions">
              {update.status === 'available' && (
                <button className="btn btn-primary btn-sm" onClick={() => void handleInstallUpdate()}>立即更新</button>
              )}
              {update.status === 'downloading' && (
                <>
                  <button className="btn btn-sm" onClick={() => void handlePauseUpdate()}>⏸ 暂停</button>
                  <button className="btn btn-ghost btn-sm" onClick={() => void handleCancelUpdate()}>取消</button>
                </>
              )}
              {update.status === 'paused' && (
                <>
                  <button className="btn btn-primary btn-sm" onClick={() => void handleResumeUpdate()}>▶ 继续</button>
                  <button className="btn btn-ghost btn-sm" onClick={() => void handleCancelUpdate()}>取消</button>
                </>
              )}
            </div>
          </div>
          {(update.status === 'downloading' || update.status === 'paused') && (
            <div className="ub-track">
              <div
                className={`ub-fill${update.status === 'paused' ? ' ub-fill-paused' : ''}`}
                style={{ width: `${update.progress}%` }}
              />
            </div>
          )}
        </div>
      )}

      <main className="content">
        <section className="card">
          <div className="card-head">
            <h2>服务路由</h2>
            <button className="btn btn-ghost" onClick={addRoute} disabled={locked}>
              + 添加路由
            </button>
          </div>

          <div className="routes">
            <div className="route route-head">
              <span className="center">启用</span>
              <span>类型</span>
              <span>路径前缀</span>
              <span>目标地址 / 静态目录</span>
              <span className="center">剥离前缀</span>
              <span />
            </div>

            {config.routes.length === 0 && (
              <div className="empty">还没有路由，点击右上角「+ 添加路由」</div>
            )}

            {config.routes.map((route, index) => {
              const isStatic = route.type === 'static';
              const disabled = route.enabled === false;
              return (
              <div className={`route${disabled ? ' route-disabled' : ''}`} key={index}>
                <label className="center checkbox" title={disabled ? '已禁用：点击启用' : '已启用：点击禁用'}>
                  <input
                    type="checkbox"
                    checked={!disabled}
                    disabled={locked}
                    onChange={(e) => updateRoute(index, { enabled: e.target.checked })}
                  />
                </label>
                <select
                  className="input"
                  value={route.type || 'proxy'}
                  disabled={locked}
                  title="路由类型"
                  onChange={(e) => changeRouteType(index, e.target.value as Route['type'])}
                >
                  <option value="proxy">反向代理</option>
                  <option value="static">静态目录</option>
                </select>
                <input
                  className="input mono route-path"
                  value={route.path}
                  placeholder="/"
                  disabled={locked}
                  onChange={(e) => updateRoute(index, { path: e.target.value })}
                />
                {isStatic ? (
                  <div className="dir-picker">
                    <input
                      className="input mono"
                      value={route.dir || ''}
                      placeholder="粘贴目录路径，或点击右侧选择"
                      disabled={locked}
                      title={route.dir || ''}
                      onChange={(e) => updateRoute(index, { dir: e.target.value })}
                    />
                    <button className="btn" disabled={locked} onClick={() => void handleChooseDir(index)}>
                      选择
                    </button>
                  </div>
                ) : (
                  <input
                    className="input mono"
                    value={route.target}
                    placeholder="http://127.0.0.1:5173"
                    disabled={locked}
                    onChange={(e) => updateRoute(index, { target: e.target.value })}
                  />
                )}
                <label className="center checkbox" title={isStatic ? '静态目录始终按路径前缀映射到目录' : '转发时去掉路径前缀'}>
                  <input
                    type="checkbox"
                    checked={!!route.stripPrefix}
                    disabled={locked || isStatic || disabled}
                    onChange={(e) => updateRoute(index, { stripPrefix: e.target.checked })}
                  />
                </label>
                <button className="btn btn-icon" title="删除" disabled={locked} onClick={() => removeRoute(index)}>
                  ✕
                </button>
              </div>
              );
            })}
          </div>

          <p className="hint">
            按最长前缀匹配，例如 <code>/api</code> 优先于 <code>/</code>；取消勾选「启用」可临时停用某条路由而不删除配置。
            <strong>反向代理</strong>：转发到本机服务，Host 会改写为目标地址（原始 Host 保留在 <code>X-Forwarded-Host</code>），因此 Vite 等开发服务器不会拦截{' '}
            <code>*.trycloudflare.com</code>。<br />
            <strong>静态目录</strong>：可直接粘贴本地文件夹绝对路径（例如前端 <code>dist</code>），也可点「选择」；外网即可访问其中文件，支持 SPA 的{' '}
            <code>index.html</code> 回退，路径前缀会自动剥离（访问 <code>/dist/a.png</code> 对应目录内的 <code>a.png</code>）。
          </p>
        </section>

        <section className="card action-card">
          {!locked ? (
            <button className="btn btn-primary btn-lg" onClick={handleStart} disabled={busy}>
              {status === 'error' ? '重新启动隧道' : '启动隧道'}
            </button>
          ) : (
            <button className="btn btn-danger btn-lg" onClick={handleStop} disabled={status === 'stopping'}>
              {status === 'starting' ? '取消启动' : '停止隧道'}
            </button>
          )}
          <div className="action-meta">
            {status === 'running' && proxyPort && (
              <span>
                本地反代 <code>http://127.0.0.1:{proxyPort}</code>
              </span>
            )}
            {status === 'starting' && (
              <span>
                正在启动本地代理与 cloudflared 隧道…
                {config.tunnelMode === 'quick' ? '（遇到 Cloudflare 限流会自动等待重试）' : ''}
              </span>
            )}
            {status === 'stopped' && (
              <span>{config.tunnelMode === 'named' ? '启动后将连接到你的固定域名' : '启动后将会生成一个临时公网地址'}</span>
            )}
          </div>
        </section>

        {error && <div className="alert alert-error">{error}</div>}

        {publicUrl && (
          <section className="card url-card">
            <div className="url-label">公网访问地址</div>
            <div className="url-row">
              <code className="url-text">{publicUrl}</code>
              <button className="btn" onClick={handleCopy}>{copied ? '已复制 ✓' : '复制'}</button>
              <button className="btn" onClick={() => window.api.openExternal(publicUrl)}>打开</button>
            </div>
            <p className="hint">
              {config.tunnelMode === 'named'
                ? '这是你配置的固定域名，重启隧道后地址保持不变。请先在 Cloudflare 后台把该域名 CNAME 指向你的隧道。'
                : '这是 Quick Tunnel 临时地址，每次重启隧道都会变化。外网设备直接访问该地址即可，无需同一 Wi-Fi。'}
            </p>
          </section>
        )}
      </main>

      {/* 右侧设置抽屉 */}
      {drawerOpen && (
        <div className="overlay" onClick={() => setDrawerOpen(false)}>
          <aside className="drawer" onClick={(e) => e.stopPropagation()}>
            <div className="drawer-head">
              <h2>设置</h2>
              <button className="btn btn-icon" title="关闭" onClick={() => setDrawerOpen(false)}>✕</button>
            </div>

            <div className="drawer-body">
              <div className="setting-group">
                <h3>外观</h3>
                <div className="setting-row">
                  <div className="setting-text">
                    <div className="setting-title">主题模式</div>
                    <div className="setting-desc">默认浅色，可切换深色</div>
                  </div>
                  <div className="segmented">
                    <button
                      className={config.theme === 'light' ? 'active' : ''}
                      onClick={() => setConfig((prev) => ({ ...prev!, theme: 'light' }))}
                    >
                      浅色
                    </button>
                    <button
                      className={config.theme === 'dark' ? 'active' : ''}
                      onClick={() => setConfig((prev) => ({ ...prev!, theme: 'dark' }))}
                    >
                      深色
                    </button>
                  </div>
                </div>
                <div className="setting-row">
                  <div className="setting-text">
                    <div className="setting-title">主题色</div>
                    <div className="setting-desc">影响按钮、开关与高亮</div>
                  </div>
                  <div className="accent-swatches">
                    {ACCENT_COLORS.map((c) => (
                      <button
                        key={c.id}
                        className={`accent-swatch${config.accent === c.id ? ' active' : ''}`}
                        style={{ background: c.value }}
                        title={c.label}
                        onClick={() => setConfig((prev) => ({ ...prev!, accent: c.id }))}
                      />
                    ))}
                  </div>
                </div>
              </div>

              <div className="setting-group">
                <h3>系统</h3>
                <div className="setting-row">
                  <div className="setting-text">
                    <div className="setting-title">开机自启</div>
                    <div className="setting-desc">登录系统后自动在后台启动，配合托盘常驻</div>
                  </div>
                  <label className="switch">
                    <input type="checkbox" checked={!!config.autoStart} onChange={(e) => setConfig((prev) => ({ ...prev!, autoStart: e.target.checked }))} />
                    <span className="switch-track"><span className="switch-knob" /></span>
                  </label>
                </div>
                <div className="setting-row">
                  <div className="setting-text">
                    <div className="setting-title">防止休眠断线</div>
                    <div className="setting-desc">隧道运行期间阻止系统空闲休眠（macOS 用 caffeinate，其他平台用系统电源锁）</div>
                  </div>
                  <label className="switch">
                    <input type="checkbox" checked={config.preventSleep !== false} onChange={(e) => setConfig((prev) => ({ ...prev!, preventSleep: e.target.checked }))} />
                    <span className="switch-track"><span className="switch-knob" /></span>
                  </label>
                </div>
              </div>

              <div className="setting-group">
                <h3>隧道</h3>
                <div className="setting-row">
                  <div className="setting-text">
                    <div className="setting-title">本地代理端口</div>
                    <div className="setting-desc">被占用会自动顺延，修改后需重新启动隧道</div>
                  </div>
                  <input
                    className="input mono drawer-input"
                    type="number"
                    min="1024"
                    max="65535"
                    value={config.proxyPort}
                    disabled={locked}
                    onChange={(e) => setConfig((prev) => ({ ...prev!, proxyPort: Number(e.target.value) || 8080 }))}
                  />
                </div>
                <div className="setting-row">
                  <div className="setting-text">
                    <div className="setting-title">隧道协议</div>
                    <div className="setting-desc">http2 兼容性更好，quic 使用 UDP</div>
                  </div>
                  <select
                    className="input drawer-input"
                    value={config.protocol}
                    disabled={locked}
                    onChange={(e) => setConfig((prev) => ({ ...prev!, protocol: e.target.value as Protocol }))}
                  >
                    <option value="http2">http2</option>
                    <option value="quic">quic</option>
                  </select>
                </div>
                <div className="setting-row setting-row-col">
                  <div className="setting-text">
                    <div className="setting-title">域名模式</div>
                    <div className="setting-desc">临时域名每次变动；固定域名需自备 Cloudflare Tunnel</div>
                  </div>
                  <div className="segmented">
                    <button
                      className={config.tunnelMode !== 'named' ? 'active' : ''}
                      disabled={locked}
                      onClick={() => setConfig((prev) => ({ ...prev!, tunnelMode: 'quick' }))}
                    >
                      临时域名
                    </button>
                    <button
                      className={config.tunnelMode === 'named' ? 'active' : ''}
                      disabled={locked}
                      onClick={() => setConfig((prev) => ({ ...prev!, tunnelMode: 'named' }))}
                    >
                      固定域名
                    </button>
                  </div>
                </div>
              </div>

              {config.tunnelMode === 'named' && (
                <div className="setting-group">
                  <h3>固定域名设置</h3>
                  <div className="setting-row setting-row-col">
                    <div className="setting-text">
                      <div className="setting-title">固定域名</div>
                      <div className="setting-desc">已在 Cloudflare 后台绑定到隧道的域名，如 tunwell.example.com</div>
                    </div>
                    <input
                      className="input mono"
                      placeholder="tunwell.example.com"
                      value={config.hostname}
                      disabled={locked}
                      onChange={(e) => setConfig((prev) => ({ ...prev!, hostname: e.target.value }))}
                    />
                  </div>
                  <div className="setting-row setting-row-col">
                    <div className="setting-text">
                      <div className="setting-title">
                        Tunnel Token
                        <span className={`token-badge ${tokenStatus.configured ? 'on' : ''}`}>
                          {tokenStatus.configured ? '已配置' : '未配置'}
                        </span>
                      </div>
                      <div className="setting-desc">
                        {tokenStatus.encryptionAvailable
                          ? 'Token 经系统加密后保存在本机，不会显示在界面或配置文件中'
                          : '当前系统不支持加密存储，Token 将以混淆方式保存，请注意本机安全'}
                      </div>
                    </div>
                    <input
                      className="input mono"
                      type="password"
                      placeholder={tokenStatus.configured ? '已保存，输入可替换' : '粘贴 Cloudflare Tunnel Token'}
                      value={tokenInput}
                      disabled={locked}
                      onChange={(e) => setTokenInput(e.target.value)}
                    />
                    <div className="token-actions">
                      <button className="btn" disabled={locked || !tokenInput.trim()} onClick={() => void handleSaveToken()}>
                        {tokenSaved ? '已保存 ✓' : '保存 Token'}
                      </button>
                      {tokenStatus.configured && (
                        <button className="btn btn-ghost" disabled={locked} onClick={() => void handleClearToken()}>
                          清除
                        </button>
                      )}
                    </div>
                    <div className="setting-desc token-help">
                      获取方式：Cloudflare 后台 → Zero Trust → Networks → Tunnels → 创建隧道 → 复制 Token；
                      并为该隧道配置 Public Hostname（指向 <code>http://127.0.0.1:{proxyPort || config.proxyPort}</code>）。
                    </div>
                  </div>
                </div>
              )}

              <div className="setting-group">
                <h3>关于</h3>
                <div className="setting-row">
                  <div className="setting-text">
                    <div className="setting-title">当前版本 v{version}</div>
                    <div className="setting-desc">
                      {update.status === 'available'
                        ? `发现新版本 ${update.version}`
                        : update.status === 'up-to-date'
                          ? '已是最新版本'
                          : '每天自动检查一次 GitHub 新版本'}
                    </div>
                  </div>
                  <button className="btn" onClick={handleCheckUpdate} disabled={update.status === 'checking'}>
                    {update.status === 'checking' ? '检查中…' : '检查更新'}
                  </button>
                </div>
                <div className="setting-row">
                  <div className="setting-text">
                    <div className="setting-title">托盘常驻</div>
                    <div className="setting-desc">关闭窗口只隐藏到托盘，隧道继续运行</div>
                  </div>
                </div>
              </div>
            </div>
          </aside>
        </div>
      )}

      {/* 可拉伸的运行日志弹窗 */}
      {logOpen && (
        <div className="overlay modal-overlay" onClick={() => setLogOpen(false)}>
          <div className="log-modal" onClick={(e) => e.stopPropagation()}>
            <div className="modal-head">
              <h2>运行日志 <span className="hint-inline">{logs.length} 行</span></h2>
              <div className="modal-actions">
                <button className="btn" onClick={handleCopyLogs}>{logsCopied ? '已复制 ✓' : '复制'}</button>
                <button className="btn btn-icon" title="关闭" onClick={() => setLogOpen(false)}>✕</button>
              </div>
            </div>
            <pre className="log modal-log" ref={logRef}>
              {logs.length ? logs.join('\n') : '暂无日志'}
            </pre>
            <div className="modal-resize-hint">拖动右下角可调整窗口大小</div>
          </div>
        </div>
      )}
    </div>
  );
}
