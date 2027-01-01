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
