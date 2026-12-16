'use strict';
/**
 * 跨平台启动 Electron：
 * - 使用 electron 包导出的可执行文件路径，不依赖 npx / shell
 * - 清理 ELECTRON_RUN_AS_NODE、NODE_OPTIONS，避免在 IDE 集成终端里被当成普通 Node 进程运行
 * - 支持透传额外参数（如 --no-sandbox --remote-debugging-port=9333）
 */
import path from 'node:path';
import { spawn } from 'node:child_process';
import electronModule from 'electron';

const electronPath = electronModule as unknown as string;
const appDir = path.join(__dirname, '..');
const args = [appDir, ...process.argv.slice(2)];

const env = { ...process.env };
delete env.ELECTRON_RUN_AS_NODE;
delete env.NODE_OPTIONS;

const child = spawn(electronPath, args, { stdio: 'inherit', env });
child.on('error', (err) => {
  console.error('[start-electron] 启动失败:', err.message);
  process.exit(1);
});
child.on('exit', (code) => {
  process.exit(code ?? 0);
});
