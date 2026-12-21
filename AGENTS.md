# 相坞（Dockwell）项目规则（AI / 贡献者必读）

1. 桌面端代码必须使用 **TypeScript**：`electron/*.ts`、`src/*.tsx`、`scripts/*.ts`（工具脚本用 `tsx` 运行）。禁止新增 `.js`/`.jsx`/`.cjs`/`.mjs` 源码；构建产物在 `dist-electron/`、`dist/`（已 gitignore）。手机端在 `mobile/`，使用 **Flutter / Dart**（仅 Android），改完需跑 `cd mobile && flutter analyze && flutter test`。
2. 每完成一个功能（能独立通过 typecheck / build / test），就自动 `git add` + `git commit` + `git push origin main`，不必等待确认。
3. **禁止打 tag**：只有用户明确说「打tag」时才可以 `git tag` / `git push --tags`。
4. **禁止发布 release**：只有用户明确说「release」时才可以触发 Release 工作流或创建 GitHub Release。
5. 修改后必跑：`npm run typecheck && npm test`；涉及界面时用调试端口启动 Electron 自测；涉及 `mobile/` 时跑 `flutter analyze && flutter test`。
6. 改动发布流程或版本号前先确认用户意图；CI 失败时自行修复后重新推送。
7. 用户偏好：中文沟通；自己动手排查和修复，不要让用户代为执行命令；改动按功能分批提交，提交信息写清改了什么。
8. 品牌名为「相坞 · Dockwell」：界面/文档/推送/通知等对外文案使用相坞或 Dockwell；内部兼容标识**不要改**——`com.tunwell.app` / `com.tunwell.tunwell_mobile`、`/__tunwell/sync`、`tunwell-sync`、`.tunwell`、`TunwellBackup`、`~/Library/Application Support/Tunwell`（主进程用 `app.setName('Tunwell')` + `app.setPath('userData', .../Tunwell)` 固定，保证已配对设备、旧备份与钥匙串加密密钥兼容）。图标由 `npm run icons` 从 `resources/dockwell-icon-1024.png` 生成。
