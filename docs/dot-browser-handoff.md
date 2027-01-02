# Dot 浏览器与任务交接

适用于 DotChat v1.8.0。双端发布与验收按 [AGENTS.md](../AGENTS.md) 执行，更新前请先阅读[部署指南](deploy.md)。浏览器默认关闭，安装更新不会自动登录网站或创建任务。

## 使用入口

- 在「Dot → … → 浏览器」查看记录、登录或让 Dot 操作单个网站。也可以通过插件入口、Siri 或纯文字“打开浏览器”进入。首次使用请阅读[站点授权与登录说明](deploy.md#dot-浏览器)。
- 说“打开 https://example.org/”可以在聊天中看到单独的网页卡片。底部「打开」展示这条回复对应的浏览记录，切换范围可查看全部记录。「查看原网页」在 App 内展示系统浏览器。原网页可能已经变化，服务器浏览器当时看到的内容以快照为准。
- 说“每天九点打开 https://example.org/ 进入「活动中心」再点击「免费领取」”，确认网站和时间后由 Linux 执行。也可用「定时任务」模板指定完整按钮文字和成功提示。示例域名没有真实领取功能。
- 「需要你处理」汇总待核实、登录失效和需要人工处理的任务。任务的「… → 运行记录」查看最近 20 次结果。使用“今天有哪些任务”“哪些任务需要我处理”或 `/tasks` 可直接查询服务端任务。
- `/new` 需要确认，保留长期记忆、聊天记录和网站账号。若要清除记忆，仍需使用原有「清除记忆」。

## GitHub 参考依据

按用户描述的 Muse 使用场景选择公开项目。没有假定 Muse 对应某一个 GitHub 仓库。下表星标数为 2027-01-02 查询 GitHub 仓库 API 的快照，随时间变化。对应关系为功能设计参考。代码沿用 DotChat 的原生界面、设备鉴权、Codex 服务和调度器，浏览器运行依赖为 Playwright Core 与 Chromium。

| 公开资料 | 当次星标约数 | 对 DotChat 的具体影响 |
| --- | ---: | --- |
| [Orca Bots](https://github.com/stablyai/orca/blob/main/docs/site/content/docs/bots/index.mdx) 与[定时任务](https://github.com/stablyai/orca/blob/main/docs/site/content/docs/cli/automations.mdx) | 23.0 万 | 将需要确认和登录的任务集中显示，增加运行历史、任务查询和保留长期记忆的新上下文。保留一个 Dot。 |
| [OpenClaw 浏览器登录](https://github.com/openclaw/openclaw/blob/main/docs/tools/browser/profiles.md) 与[调度](https://github.com/openclaw/openclaw/blob/main/docs/automation/cron-jobs.md) | 39.7 万 | 专用浏览器、用户手动登录、会话复用和无变化时静默。 |
| [nanobot 定时任务实现](https://github.com/HKUDS/nanobot/blob/main/nanobot/cron/service.py) | 5.1 万 | 对照调度时间、单次运行结果和独立任务绑定，保留原有的执行前落盘与防重放机制。 |
| [OpenManus 浏览器自动化](https://github.com/FoundationAgents/OpenManus#browser-automation) 与 [Browser Use](https://github.com/browser-use/browser-use) | 5.9 万 / 12.5 万 | 网页操作和可见结果分离，网页以实际截图和可见摘要呈现。 |
| [Skyvern](https://github.com/Skyvern-AI/skyvern) | 2.4 万 | 用可见文字和角色定位目标，允许先进入活动页再核对结果。 |
| [QwenPaw](https://github.com/agentscope-ai/QwenPaw) | 3.9 万 | 通过同一个聊天入口调用浏览和计划任务，支持把公开网页摘要安排为固定任务。 |

协议依据包括 [Codex MessagePhase](https://github.com/openai/codex/blob/main/codex-rs/app-server-protocol/schema/typescript/MessagePhase.ts)、[WebSearchAction](https://github.com/openai/codex/blob/main/codex-rs/app-server-protocol/schema/typescript/v2/WebSearchAction.ts)、[Playwright 登录状态](https://playwright.dev/docs/auth)和 [Apple Liquid Glass](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views)。

## 实现位置

| 位置 | 审阅重点 |
| --- | --- |
| [浏览器规则](../server/src/browserRules.ts)、[网络出口](../server/src/browserNetwork.ts)、[会话](../server/src/browserSession.ts) | 精确域名、公网 HTTPS、会话隔离、沙箱、登录态预览选择 |
| [网页执行与登录接口](../server/src/browser.ts)、[历史](../server/src/browserHistory.ts)、[桌面登录](../server/src/browserLogin.ts) | 访问范围、认证、结果判定、停止和有限保留 |
| [消息处理](../server/src/turns.ts)、[Codex 事件](../server/src/codex.ts)、[任务状态](../server/src/dots.ts)、[数据库](../server/src/database.ts)、[接口](api.md) | 最终答复、去重、重连、时区、账号失效、历史清理 |
| [聊天气泡](../ios/DotChat/Transcript.swift)、[原生预览](../ios/DotChat/DotBrowser.swift)、[网站账号](../ios/DotChat/BrowserAccounts.swift)、[任务表单](../ios/DotChat/WebsiteTasks.swift) | 快照和原网页的区别、授权、无障碍与深浅外观 |
| [服务端用例](../server/test/browser.test.ts)、[协议用例](../server/test/codex.test.ts)、[模拟器联调](../ios/DotChat/SimulatorChecks.swift)、[截图配置](../.github/workflows/build.yml) | 回归和发布前验收 |

## 协调员验收

1. 本地按仓库约定执行精简校验。服务端用例使用临时目录、模拟站点和模拟 Codex，不需要真实网站、登录或下载浏览器。Linux CI 通过 `DOTCHAT_TEST_CHROME` 指定沙箱浏览器，使用[离线网页](../server/test/chromium.test.ts)验证登录状态复用、页面截图、站内跳转、点击成功和防重复。检查默认未启用浏览器时，普通聊天、旧定时任务与设备配对正常。
2. 按发布流程触发带截图的构建，核对 Linux、Xcode 26 Release arm64、iOS 26 模拟器、HTTPS/WSS 和新增的 Dot 访问记录清理检查。人工审阅 `Browser-light.png`、`Browser-dark.png`、`BrowserHistory-light.png`、`BrowserHistory-dark.png` 和原有 Dots、Tasks、Settings 等截图。样例只使用虚构的活动页与文本，不证明真实 Chromium 能够运行。
3. 在获准的 Linux 验收环境启用浏览器。先核对无认证的浏览器 API 为 401，再用已配对的 iPhone 打开允许访问的公开页面。确认标题、正文、JPEG、站内链接和分页，断线重连后同一条回复只有一张卡片。删除回复后相关 JPEG 应不可取。
4. 用允许自动化的测试账号核对扫码、刷新、过期帧、取消、保存、重新登录和移除。检查未开启预览时不返回账号页面截图。打开预览后核对第二次浏览依然遵守设置。检查大字体、增强对比度、减少动态效果、VoiceOver、后台隐私遮挡和 App 内查看原网页。
5. 选择无付费操作的验收页面，检查一次性审批、拒绝、停止、已领跳过、唯一按钮、重名链接、成功提示、付款提示、验证和登录过期。用短期测试任务核对手机离线时的定时执行、暂停和确认恢复。对于无法核实的结果去网站查看，避免对真实资产反复试点。
6. 核对任务时区、跨日、掉线、重启及清空记录后的防重复点击。实际推送还需具备 APNs 权限的签名。核对新旧账号任务隔离、清空浏览记录不删除聊天或登录状态、`/new` 保留长期记忆且不再自动附上此前图片。确认无问题后由项目负责人发布和核对三个资产。

## 适用限制

- 仅处理明确授权的 HTTPS 站点，手动选择一个站点对应的账号。手机原生 Safari、远端桌面默认浏览器的会话不会导入。登录页通过专用窗口点按和扫码，键盘输入需在 Linux 图形桌面通过登录助手完成。
- 允许一次同站链接跳转和一次明确的免费操作。站点文案、异步加载、跨域登录、弹窗、验证码、WebSocket、复杂提交等因素可能导致停止或无法判定。仅凭界面文字不能保证奖励入账或判定网站收费规则。
- 网站快照限可见区域。Codex 自己的网页查阅记录可以带有匹配的公开标题和摘要，通常没有 Chromium 截图。单纯搜索或回复含链接不代表实际访问。
- 生产环境应限制 Linux 账号读取范围。保存的会话、数据库、截图和备份均为敏感数据，日志中不应出现它们。清空浏览记录不会移除任务或用户手动发送的文字。
