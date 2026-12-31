# DotChat

iPhone 上的私人 Codex 聊天客户端。SwiftUI 和 iOS 26 原生 Liquid Glass 提供聊天、侧边栏、附件和原生菜单。Linux 上的 Node.js 服务通过标准输入输出调用现有的 `codex app-server`。手机用设备凭证连接服务器，模型提供方密钥留在 Linux。

[下载未签名 IPA](https://github.com/RelayxAPI032/DotChat/releases/latest) · [Linux 安装与更新](docs/deploy.md) · [接口约定](docs/api.md)

## 快速开始

1. 使用已有 Codex 配置的普通 Linux 账号，准备 Node.js 24.12 或更高的 24.x、npm 和用户级 systemd。
2. 在服务器上克隆仓库并运行安装脚本。按[部署指南](docs/deploy.md)设置项目白名单和 HTTPS 反向代理。
3. 在发布页下载 `unsigned.ipa`，自行签名安装到 iOS 26 或更新的 iPhone。进入「我的 → 配对服务器」，扫码或填写服务器地址和一次性配对码。

```bash
git clone https://github.com/RelayxAPI032/DotChat.git
cd DotChat
bash deploy/install.sh
# 配置好 HTTPS 后，替换示例域名
cd ~/.local/share/dotchat/server
npm run pair -- https://example.org
```

## 使用

- 底部在「聊天」「Dots」「我的」之间点按切换，也可横滑主内容区。我的页面可设置跟随系统、浅色或深色外观。
- 从屏幕左边缘右滑或点左上角按钮打开侧边栏。顶部五个图标从左到右是搜索、服务器文件、项目、导入 Codex 对话和归档。再次点归档图标可返回普通对话。长按会话可置顶、改名或删除。
- 普通对话支持流式回复、搜索、置顶、归档、分页、停止和重新连接。服务器会为每个工作中的会话启动 Codex 进程，下一轮按线程 ID 恢复。手机退出不取消服务器任务。重启服务会中断运行中的任务，不会自动重放命令。
- 选择项目可浏览授权文件、上传、下载、预览和编辑。默认只读，可写项目可在模型菜单切换到项目读写。查看工具详情、差异和 Codex 发出的操作审批。导入已有历史限定在配置的项目根目录。
- Dots 是单个长期助手。可以说“记住我偏好中文回复”或“每天上午九点检查项目进展”，确认卡片后生效。无法识别的表达可能进入普通对话，可在 Dots 设置里直接维护任务与时区。定时任务按只读模式执行，结果回到 Dots 对话。未接入 APNs。
- 输入框内的加号用于选择照片、拍照、添加手机或服务器文件、选择项目。波形按钮用于本机普通话听写，需设备支持，转成文字后由你确认发送。附件上限为 12 个，合计 12 MiB。重新发送历史问题仅使用文字。消息支持 Markdown、常见代码高亮和基础公式排版。

## 隐私与权限

所有配对设备共享同一套数据与权限。仅供可信单用户自托管。设备凭证保存在钥匙串，最近消息的本地缓存加密保存。服务器数据库、任务和上传附件应视为私人数据。删除 DotChat 对话不会删除 Codex 原始线程。不要把真实配置、配对二维码或密钥提交到仓库。

文件浏览目录白名单只限制文件 API。Codex 的读取范围取决于 Linux 账户、沙箱、MCP 和服务端配置。请用独立低权限账号或容器隔离敏感目录。允许执行审批可能扩大权限，批准前核对命令与路径。

## 开发与构建

```bash
cd server
npm ci
npm test
npm start
```

在安装 Xcode 26、XcodeGen 2.49.1 的 Mac 上，从仓库根目录运行 `bash ios/build.sh`。工程由 `ios/project.yml` 生成。GitHub Actions 对 main 和手工构建保存未签名 IPA，推送版本标签后由 Linux 测试和 iOS 构建共同控制发布。可手动启用模拟器截图。

通信架构参考 [Orca](https://github.com/stablyai/orca) 和 [Codex App Server 协议](https://developers.openai.com/codex/app-server/)。独立客户端，需自行部署配套服务，不能直接填入 Orca 的配对码。
