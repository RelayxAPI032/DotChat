# 在 Linux 上部署 DotChat

使用已经配置好 Codex 和模型提供方的普通 Linux 账号。DotChat 以该账号启动 Codex app-server，在本机监听 `127.0.0.1:8787`。由同机 Caddy 提供 HTTPS 和 WebSocket。请勿公开 8787 端口，也不要把提供方密钥发给手机。

## 1. 安装用户服务

可以克隆仓库，也可以从 [GitHub 发布页](https://github.com/RelayxAPI032/DotChat/releases/latest) 下载 `linux.tar.gz` 结尾的安装包与 `SHA256SUMS.txt`。下载到同一目录后用下面的命令校验并解压，按实际版本替换 `v1.0.0`。首次安装需要联网下载 npm 依赖。

```bash
version=v1.0.0
file="DotChat-$version-linux.tar.gz"
grep -F "$file" SHA256SUMS.txt | sha256sum -c - &&
  tar -xzf "$file" && cd "DotChat-$version"
```

准备 Bash、GNU coreutils、flock、curl、用户级 systemd、Node.js 24.12 或更高的 24.x 版本、npm 和 Codex。用该账号登录，在仓库根目录执行以下命令。安装脚本无需 sudo。

```bash
node --version
npm --version
codex --version
codex app-server --help
systemctl --user status
bash deploy/install.sh
systemctl --user status dotchat.service --no-pager
curl -fsS http://127.0.0.1:8787/health
```

脚本把源码复制到独立版本目录，运行 `npm ci --include=dev`、`npm run build` 和编译后的测试。通过后安装 [用户服务](../deploy/dotchat.service)，执行 `node dist/src/main.js` 并检查本机健康接口。若 Codex 不在 PATH 中，安装和更新时在命令前加 `CODEX_BIN=/绝对路径/codex`。脚本会记录本次使用的 Node 与 Codex 路径，切换 Node 版本后请重新运行更新脚本。

若需开机自启并在退出登录后继续运行，可由管理员执行 `sudo loginctl enable-linger "$(id -un)"`，其中用户名应为运行 DotChat 的账号。用 `loginctl show-user "$(id -un)" -p Linger` 核对。

## 2. 配置数据与项目

服务目录为 `~/.local/share/dotchat/server`，其 `data` 链接到持久目录 `~/.local/share/dotchat/data`。安装不会导入仓库里的本地数据。修改 [配置示例](../deploy/server.env.example) 对应的本机文件 `~/.config/dotchat/server.env`，每行一个变量。路径写绝对路径，避免使用 `~` 或 `$HOME`。

| 变量 | 默认值与用途 |
| --- | --- |
| `PORT` | `8787`。修改时同步更新 Caddy 和检查命令 |
| `DOTCHAT_DATA` | 服务工作目录下的 `data`，保存授权、对话和 Dots 数据 |
| `DOTCHAT_PROJECTS` | 数据目录下的 `projects.json`。默认文件可省略，显式指定的文件必须存在 |
| `DOTCHAT_MODELS` | 可选，使用逗号分隔的实际模型 ID |
| `CODEX_BIN` | 默认 `codex`，脚本会解析为绝对路径，可在配置中覆盖 |
| `DOTCHAT_BROWSER_HOSTS` | 浏览器任务入口，默认关闭。最多 64 个受信任的完整域名，用英文逗号分隔 |
| `DOTCHAT_BROWSER_RESOURCES` | 额外允许的脚本、图片、样式和字体域名，默认空。只添加网站实际需要的可信资源域名 |
| `DOTCHAT_BROWSER_BIN` | 可选的兼容 Chromium 可执行文件绝对路径。默认使用 Playwright 管理的 Chromium |

首次可不配置项目。需要访问工作区时，按以下格式创建 `~/.local/share/dotchat/data/projects.json`，替换为该用户有权访问的真实项目目录。

```json
[
  { "id": "demo", "name": "示例项目", "root": "/srv/projects/demo", "writable": false }
]
```

使用唯一且稳定的项目 ID。优先只读，确认需要修改文件后再设为 `true`。避免把用户主目录、密钥目录、DotChat 数据目录或它们的上级目录设为项目。只向可信设备授权。配置改动后运行 `systemctl --user restart dotchat.service`。

## 3. 接入 HTTPS

将域名解析到服务器，放行 TCP 80、443。安装 Caddy 2 后，把 [Caddyfile](../deploy/Caddyfile) 中的站点块合并到 `/etc/caddy/Caddyfile`，把下列所有 `example.org` 换成自己的域名。保留已有站点。代理覆盖整个域名，包括 `/events` 的 WebSocket 升级。避免记录含搜索内容、文件路径或凭据的请求。

```bash
sudo caddy validate --config /etc/caddy/Caddyfile
sudo systemctl enable --now caddy
sudo systemctl reload caddy
curl -fsS https://example.org/health
curl -sS -o /dev/null -w '%{http_code}\n' https://example.org/state
```

健康检查应成功，未携带授权的 `/state` 应返回 `401`。手机应能通过受信任证书访问同一域名。

## 4. 配对与撤销

用服务账号在已安装的服务目录执行。若自定义了 `DOTCHAT_DATA`，请先在当前终端用 `export DOTCHAT_DATA=/实际数据目录` 设置相同路径，后续所有配对和撤销命令都要沿用。默认配置下请先 `unset DOTCHAT_DATA`，避免读错数据库。

```bash
cd "$HOME/.local/share/dotchat/server"
npm run pair -- https://example.org
```

在 iPhone 上打开 DotChat，进入「我的 → 配对服务器」，扫码或输入 HTTPS 地址与配对码。地址不带子路径、参数或账号。配对码 10 分钟内有效，只能使用一次，重新生成会使旧码失效。保护终端输出，勿分享二维码、配对码或设备令牌。在手机发送一条消息并检查实时回复，确认 Codex 和 WebSocket 均可用。

```bash
npm run pair -- --list
npm run pair -- --revoke 设备ID
```

设备丢失且无法确认 ID 时，`npm run pair -- --revoke-all` 会撤销全部授权及未使用的配对码。可重启服务以断开现有连接。

## Dot 浏览器

浏览器功能按需启用。普通聊天、配对、Codex 插件和旧定时任务可继续独立运行。网站自动化仅供本人在获准访问且允许该用途的站点使用。不要把银行、支付、交易、身份管理、管理后台或具有高权限账号的网站加入列表。

### 安装和授权

使用运行 DotChat 的普通 Linux 账号，在已安装的服务目录中运行下列命令。服务器需能访问 Playwright 的浏览器下载源，且系统已安装 Chromium 运行依赖和中文字体。升级 Playwright 后需要重新安装对应浏览器。使用自备兼容 Chromium 时可跳过下载，配置 `DOTCHAT_BROWSER_BIN` 即可。

```bash
cd "$HOME/.local/share/dotchat/server"
npm run browser:install
```

在 `~/.config/dotchat/server.env` 中添加允许访问的域名。仅填写域名，不带路径、端口、协议或通配符。下方仅为示例，替换成实际授权的完整域名。主域和子域分别授权。不要把登录信息、令牌或真实地址写进仓库。

```text
DOTCHAT_BROWSER_HOSTS=example.org
# DOTCHAT_BROWSER_RESOURCES=static.example.org
# DOTCHAT_BROWSER_BIN=/usr/bin/chromium
```

等待活动任务结束，再执行 `systemctl --user restart dotchat.service`。核对本机和外部 HTTPS 的 `/health`，未认证的 `/dots/browser` 应返回 401。打开「Dot → … → 浏览器 → 网站账号」核对站点。安装提示依据可执行文件是否存在和可执行，首次打开无登录页面才能实际检查系统库、Chromium 沙箱、DNS 和 TLS 是否可用。系统限制用户命名空间时请按发行版的 Chromium 沙箱要求配置，保留浏览器沙箱。

### 保存登录

**无桌面 Linux** 可在「网站账号」输入本站登录路径，如 `/login`。进入后可点按网页切换扫码入口、上下翻页、刷新画面。用另一台设备在该网站的官方客户端扫码并核对登录提醒，再刷新画面并检查账号。确认后点「保存登录」。登录窗口仅供发起设备操作，最长 5 分钟。设备或网络断开时，等待窗口过期再试。不会收集聊天里的登录信息，不提供读取或导入现有浏览器配置的接口。

**有图形桌面的 Linux** 可选用下列入口，在网站本身键入账号或验证码。终端要沿用服务使用的 `DOTCHAT_DATA`、浏览器路径、站点和资源配置。systemd 的 EnvironmentFile 不会自动导入终端。若使用默认数据目录，请在安装目录运行且不设置 `DOTCHAT_DATA`。同一站点不要同时从手机和终端登录。登录助手限时 10 分钟。

```bash
cd "$HOME/.local/share/dotchat/server"
DOTCHAT_BROWSER_HOSTS=example.org npm run browser:login -- https://example.org/login
```

在浏览器窗口完成登录，核对域名并返回已登录页面。按照提示在终端输入 `SAVE`，再决定是否输入 `YES` 启用登录后的摘要和截图。切勿把密码、一次性链接、验证码或 Cookie 放在参数、终端提示、Dot 对话或日志中。

会话储存在实际数据目录下的 `dots/browser/`，目录权限 700，文件权限 600，包含会话凭据。只留给本人，连同备份一起保护，避免纳入项目、云同步或诊断包。只有 Cookie、本网站本地存储和 IndexedDB 等持久状态能续用。账号标识在每次重新登录时变化，原任务不会自动切换账号。移除登录只删除本地会话副本。需要撤销远端会话时请到网站的安全设置操作。移除域名前，建议先在 App 内移除该站点登录并暂停任务。

### 运行范围与排障

- 每次任务使用单独的沙箱浏览器，网络出口限经过检查的公网 HTTPS 域名和 443 端口。浏览器拒绝下载、弹窗、网页请求设备权限和服务工作线程。单页需要的第三方资源若不在列表内，可能无法显示。跨域登录、依赖弹窗、应用跳转、WebSocket、会话存储或多个 POST 的流程可能不适用。遇到验证码请本人处理。
- 打开网页和监测使用只读请求。登录窗口由用户直接操作。签到与领取只匹配一个明确的按钮，并允许点击后一次本站 POST。点击前检查登录、按钮和邻近的付款提示。文字检查不能保证任意网站的实际行为，务必核对活动条款和账号权限。不可用于付费或转账。浏览器操作最长约 45 秒，公开网页摘要另有模型调用时间。
- 首次使用建议先打开活动页核对，再单次运行。任务按自己的时区触发，按 Dot 默认时区的自然日为同一完整域名分别保留一次签到和一次领取尝试，所有配对设备和任务共享。先持久化尝试再点击。即使中途断网或清空历史，当天也不会自动补点。服务器掉线期间错过的任务沿用现有跳过规则。
- 「需要你处理」列出最近异常的任务。登录失效、需要验证或付款提示时，请检查站点、手动完成登录并编辑任务确认账号，再恢复。提示“结果待核实”时，到网站核对余额或活动记录。页面改版后请核对按钮完整文字和成功提示。任务监测保存正文或匹配行的摘要值，页面时间、广告等也可能引起变化，设置关注文字可减小影响。
- 所有配对设备共享浏览记录和已保存账号的使用权限。登录过程的画面不进入聊天或浏览记录。登录后预览默认关闭，选择开启后仍可能显示私人信息。浏览器截图只覆盖当时可见区域，清空浏览记录会删除截图与网页对比基准，聊天中原有的文字、浏览任务、网站会话和防重复记录仍保留。对话中输入的网址和任务参数按普通消息保存。浏览器会话不直接传给 Codex，普通 Codex 的目录读取范围仍取决于部署环境和沙箱策略，应使用低权限独立账号并限制敏感目录。

## 可选的 APNs 回复推送

在 Apple Developer 中为明确的 App ID 启用 Push Notifications，并重新生成描述文件。给未签名 IPA 签名时必须保留与描述文件一致的 `aps-environment` 权限。未配置推送时仍可用聊天、本地提醒和闹钟。

在服务账号的私有目录存放 Apple APNs 的 .p8 密钥，目录权限 700，文件权限 600。禁止把密钥放在项目或仓库中。将以下变量写入权限 600 的 `~/.config/dotchat/server.env`，替换为实际值。服务只支持一个环境和一个应用标识。

```text
DOTCHAT_APNS_KEY_FILE=/absolute/private/path/AuthKey.p8
DOTCHAT_APNS_KEY_ID=Apple密钥ID
DOTCHAT_APNS_TEAM_ID=Apple团队ID
DOTCHAT_APNS_TOPIC=实际签名后的BundleID
DOTCHAT_APNS_ENV=production
```

开发签名的 development 权限对应 sandbox，分发签名的 production 权限对应 production。允许服务通过 HTTPS 和 HTTP/2 访问对应的 Apple 推送域名。重启用户服务，在已配对手机的 Dot 右上角打开「iPhone 操作 → 回复完成时推送」。发送一条普通对话并在回复前锁屏，确认通知及点击跳转。APNs 仅尽力送达，订阅成功不能证明实际送达。保管好包含设备令牌的 auth.sqlite 和备份。

## 5. 备份、更新与排障

### 标题模型排查

v1.7.0 的标题请求在部分 Codex CLI 版本中会在模型调用前被拒绝。升级至 v1.7.1 后保留原有模型 ID 和提示词即可，不需要重新配对、清空资料库或手动修改数据库。服务端修复兼容 v1.7.0 手机端。使用 v1.7.1 手机端可在「自定义 → 整理标题」中先点「测试标题模型」。每次测试使用一条固定的读书会示例，会使用模型额度，不会向模型发送历史记录。测试成功后再点「整理历史标题」。旧的回退记录仍可补齐，每批最多 50 项。

若提示隔离会话不可用，请在运行服务的 Linux 账号下核实服务实际使用的 `CODEX_BIN` 和版本。标题请求需要支持 `isolatedDynamicTools` 及临时线程的 Codex app-server。普通对话可用或模型出现在目录中，均不足以确认此项能力。请保留工具隔离。如果提示认证、模型权限、额度或超时，按提示检查服务账号的配置。无需粘贴密钥或原始请求。历史整理的错误计数来自最近一批，测试成功不会清零；重新整理后查看新进度。

### 备份和升级步骤

等待当前任务结束。升级前先停止服务，完整备份数据目录和配置，随后重新启动。以下示例使用默认目录，备份包含私密数据，请妥善保管。

```bash
(
  set -eu
  umask 077
  backup=$(mktemp -d "$HOME/dotchat-backup.XXXXXXXX")
  systemctl --user stop dotchat.service
  trap 'systemctl --user start dotchat.service' EXIT
  cp -a "$HOME/.local/share/dotchat/data" "$HOME/.config/dotchat" "$backup/"
  printf '备份保存在 %s\n' "$backup"
)
```

确认备份成功后，在新版仓库根目录运行 `bash deploy/update.sh`。脚本保留配置和旧版本，构建或测试失败时不切换。若新版启动失败，会尝试恢复旧程序和服务单元，数据不会自动回滚。再次检查公网健康接口和手机收发。更新后重新进入服务目录再执行配对命令。

```bash
systemctl --user status dotchat.service --no-pager
journalctl --user -u dotchat.service -n 60 --no-pager
systemctl --user reset-failed dotchat.service
systemctl --user restart dotchat.service
```

先在本地查看状态和日志，修复配置后再执行最后两行。遇到 502，先确认本机健康接口和代理端口。若能配对但无法收到回复，请确认运行服务的 Linux 账号与原来运行 Codex 的账号一致。服务会继承该账号的默认 Codex 配置。若原有中转服务依赖自定义 `CODEX_HOME` 或提供方环境变量，请在本机 `~/.config/dotchat/server.env` 按原变量名设置，再执行 `systemctl --user restart dotchat.service`。systemd 不会自动执行交互终端的启动脚本。手机填写 DotChat 的 HTTPS 地址。中转站 URL 和密钥仅用于服务器上的 Codex，切勿提交数据库、日志、密钥或备份。

## 给服务器上 Codex 的升级提示词

待负责人公布本次正式标签与包摘要后使用。没有对应的正式资产时只做第一步。请勿用旧版下载替代。

```text
请作为当前 DotChat Linux 服务的普通账号，按以下六步安全更新。仅使用项目负责人明确发布的目标标签和 SHA256，任何凭据、会话、二维码、站点隐私、聊天正文或配置内容都不要发到对话中。不得修改 Codex 提供方、设备授权、真实网站账号或签名配置。

1. 只读核对当前用户、Node 24.12+ 的 24.x 版本、npm、Codex、systemd 用户服务、实际安装软链、版本、端口、数据目录和剩余空间。记录本机及公网 /health、匿名 /state 状态和 SQLite 完整性、设备、会话、消息与任务数量。确认没有运行中任务、登录窗口或审批。目标标签、摘要或授权不明确时停在这里。
2. 在权限 700 的临时目录，仅从 https://github.com/RelayxAPI032/DotChat/releases/download/目标标签/ 通过 HTTPS 获取 DotChat-目标标签-linux.tar.gz 和 SHA256SUMS.txt。拒绝非 HTTPS 重定向。校验清单中精确文件名的唯一记录、负责人提供的 SHA256 和本地 sha256sum 三者相符。检查归档只有预期的 DotChat-目标标签/ 前缀，没有路径穿越或异常链接。解压并核对 package.json 版本、锁文件、server/src/browser.ts、server/src/browserSession.ts、deploy/update.sh 和 docs/api.md。任一不符就停止，保持旧服务运行。
3. 等待适合的维护窗口。设置 umask 077，停用 dotchat.service 后确认进程已经退出。把实际数据目录、数据库含 WAL/SHM、上传、记忆、任务、网站会话、配置目录和外部项目配置、旧版本目录、软链目标及用户服务单元完整备份到新建的 700 目录。保留文件权限，验证备份可读、空间和关键计数。备份失败则先恢复原服务，不更新。
4. 使用同一账号和已确认的 Codex 可执行路径，在解压目录执行 bash deploy/update.sh。脚本自带隔离构建、测试、切换及健康检查。确认 systemd、版本以及本机和公网的 /health 返回 200、匿名 /state 与 /dots/browser 均返回 401。仅在获准启用网页功能时，于安装后的 server 目录执行 npm run browser:install，或使用指定的兼容 Chromium。只添加已授权的精确域名，保留原有其他配置和 Chromium 沙箱，重启后重查健康状态。不要代替用户登录或点击领取。
5. 以只读方式复查 chat.sqlite、auth.sqlite 的 PRAGMA integrity_check 和 foreign_key_check。对照基线核查会话、消息、请求回执、授权设备、附件、资料库、记忆、时区、任务与网站会话。核对新增的数据表和原有文件权限。通过已配对客户端验收 HTTPS/WSS、浏览记录和一条允许访问的公开网页。只报告脱敏结果与差异。
6. 任一步失败立即停止后续升级，核对脚本是否已自动恢复旧版本。需要回退时先停服、另存失败现场和升级后新增数据，恢复旧软链、单元及配置。旧版不能识别的浏览器任务须先隔离，避免旧程序将它们当成普通提示词执行。仅在必要且已核对新旧差异、确认不会覆盖新增数据后恢复一致的完整备份。执行 systemctl --user daemon-reload 并启动服务，复查健康、匿名 401、SQLite 和关键计数，保留两份备份并报告结果。
```
