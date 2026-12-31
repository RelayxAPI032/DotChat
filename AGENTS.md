# DotChat

- Target iPhone, Swift 6, iOS 26. Use Apple's native SwiftUI components and real official Liquid Glass (`GlassEffectContainer`, `.glassEffect`, `.buttonStyle(.glass)`, `.buttonStyle(.glassProminent)`, native navigation/sheets/pickers). No web UI or fake glass. Keep layouts natural, fluid, and adapted to Light/Dark, Dynamic Type, reduced motion and contrast. Chinese UI. One Dots assistant, chat first. Use native bottom tabs for chat, Dots and personal settings. Keep the attachment and plugin menus anchored to the composer.
- Reuse the Linux user's Codex app-server with its configured provider. Never commit credentials, personal data, real hosts, logs, signing files or generated builds. Treat workspace permissions and device authorization as server concerns.
- TypeScript on Node 24, ESM, .js imports, strict checks. Keep the wire contract in docs/api.md and the Swift and server implementations aligned. Run relevant tests before release. Distinguish local, CI, server and device verification.
- Only the project lead publishes, deploys or changes Git state. Keep edits within assigned modules. Respect the current task's time limit.

## 验收方案与交付格式（协调员执行，Codex 代理不跑测试不操作 Git）

1. **分工规则**：需求拆分与代码实现交由 Codex 执行（不跑测试套件、不改版本号、不执行 Git 命令）；协调员负责逐项代码审阅、精简测试、Git 提交/打标与 CI 发布。
2. **精简验收流程**：
   - 本地精简校验：仅在 `server/` 运行 `npm test`（`tsc` + `node --test`）与仓库 `git diff --check`，不做冗余重复测试。
   - GitHub Actions 验收：更新版本号（`ios/project.yml`、`server/package.json`、`server/package-lock.json`），推送 `main` 并触发含 `screenshots=true` 的 `build.yml` 工作流；验证 Linux 服务端测试、Xcode 26 Release `arm64` 严格并发编译、iOS 26 模拟器启动与 `smoke.sh` HTTPS/WSS 联调全部通过；下载并人工目视审阅 `DotChat-screenshots` 关键页面截图（浅色/深色/Dot/设置等），发现编译或视觉问题先修复再发布。
   - 正式发布：推送正式版本标签 `vX.Y.Z`，等待 `Publish iPhone and Linux packages` 完成，核对 GitHub Release 资产与 `SHA256SUMS.txt` 完全一致。
3. **标准交付格式**（每次发布固定按三段输出）：
   - **一、本次改动与验证范围说明**：列出核心修改文件链接与要点，明确区分「本地与 Linux CI 已验证」「Xcode 26 CI 与 iOS 26 模拟器已验证」「需真机实测项」。
   - **二、`vX.Y.Z` 官方下载地址与校验值**：提供 GitHub Release 发布页链接、iPhone 未签名 IPA 直链 + SHA256、Linux 后端压缩包直链 + SHA256、`SHA256SUMS.txt` 直链。
   - **三、给服务器上 Codex 更新后端的提示词**：提供可直接复制执行的 6 步安全升级提示词（只读基线检查 → HTTPS 下载 + SHA256 校验 → 停服与 700 权限全量备份 → `deploy/update.sh` 升级与 401/健康校验 → SQLite 与数据完整性复核 → 失败回退预案）。
