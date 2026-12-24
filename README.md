# SMSForward

> iOS 15 + TrollStore 短信自动转发工具：只读本机 `sms.db`，后台守护监听新短信，支持 **8 个推送渠道同时通知** 与 **按渠道关键词路由**。

![Platform](https://img.shields.io/badge/Platform-iOS%2015.0%2B-blue)
![Requirement](https://img.shields.io/badge/Requires-TrollStore-orange)
![Language](https://img.shields.io/badge/Language-Objective--C-lightgrey)
![Version](https://img.shields.io/badge/Version-2.1-green)

## 简介

SMSForward 是一个面向 **iOS 15 + TrollStore（巨魔）** 的本地短信转发工具。它利用 TrollStore 保留的 entitlements 以只读方式访问系统短信数据库 `/var/mobile/Library/SMS/sms.db`，通过独立后台守护进程监听新短信，并把短信同时推送到多个渠道。

无需越狱、无需 Apple 开发者账号、无需中转服务器：短信内容和推送凭证只保存在本机，直接发往你自己配置的渠道。

## 功能特性

- **直读短信数据库**：只读打开 `sms.db`，表结构自适应，支持解析 `attributedBody`，不修改短信数据。
- **事件驱动监听**：后台守护进程通过 kqueue 监听 `sms.db-wal` 变更（300ms 去抖），并保留 10 秒兜底轮询与 WAL 重建自动恢复。
- **多通道同时通知**：Bark、PushPlus、邮箱、通用 Webhook、飞书、企业微信、钉钉、Telegram 可任意组合同时启用；每个渠道独立重试，单个渠道失败不影响其他渠道。
- **按渠道关键词路由**：每个渠道可单独设置关键词（逗号/分号/换行分隔），按「发件人 + 正文」匹配，留空则全部转发。
- **过滤开关**：只转发验证码短信、只转发 SMS（忽略 iMessage）两个全局开关。
- **断点续传**：按 `ROWID` 增量读取，`lastRowid` 跨进程持久化；首次启动默认从最新位置开始（跳过历史短信）。
- **守护存活可见性**：守护进程每 3 秒写入心跳，App 显示 PID、心跳时间、运行时长；心跳超时或守护停止时变红告警并显示上次心跳时间。
- **完善的渠道配置**：飞书/钉钉支持加签密钥；PushPlus 支持公众号 / 微信ClawBot / 新消息ClawBot；通知文本超长时按渠道限制自动截断。
- **配置兼容**：v1 的单通道配置首次启动自动迁移到 v2 多渠道配置。

## 支持渠道

| 渠道 | 配置内容 | 说明 |
|---|---|---|
| **Bark** | Bark 推送地址 | 支持官方地址或自建 Bark 服务 |
| **PushPlus** | token 或完整 send 地址 | 可选发送渠道：公众号（默认）/ 微信ClawBot / 新消息ClawBot |
| **邮箱 (SMTP)** | SMTP 服务器、端口、发件邮箱、授权码、收件邮箱 | 465 端口隐式 TLS，其他端口自动 STARTTLS；密码填授权码/应用专用密码 |
| **通用 Webhook** | 任意 HTTP(S) 地址 | POST JSON：`title` / `body` / `text` / `from` / `service` / `time` |
| **飞书** | 群机器人 Webhook，可选加签密钥 | `msg_type=text`，支持飞书签名校验 |
| **企业微信** | 群机器人 Webhook | `msgtype=text`，正文按 1800 字节 UTF-8 截断 |
| **钉钉** | 群机器人 Webhook，可选加签密钥 | `msgtype=text`，支持加签（`timestamp` + `sign`） |
| **Telegram** | Bot Token + Chat ID | 调用 `sendMessage`，支持个人/群/频道，正文按 3800 字符截断 |

### PushPlus ClawBot 说明

在 PushPlus 渠道卡片中选择「PushPlus 发送渠道」：

- **公众号(默认)**：不传 `channel`，走默认微信公众号推送。
- **微信ClawBot**：`channel=clawbot`。需先在 PushPlus 个人中心 → 渠道配置绑定微信 ClawBot 并主动发消息激活；微信官方限制每下发 10 次及每 24 小时需主动发起一次对话。
- **新消息ClawBot**：`channel=cmcc`。中国移动 5G 消息「新消息ClawBot」应用号，以短信形式免费推送到中国移动手机；需先在 PushPlus 个人中心 → 渠道配置 → 新消息ClawBot 粘贴 `ak_` / `app_` 开头的 Channel API Key 完成绑定，仅支持中国移动号码。

## 关键词路由

每个渠道都可以设置一组关键词：

- 用逗号 `,`、中文逗号 `，`、分号 `;` / `；` 或换行分隔，例如：`验证码, 银行, 消费`
- 命中规则：**发件人** 或 **短信正文** 包含任一关键词（不区分大小写）即转发到该渠道
- 留空表示该渠道接收全部转发短信
- 未命中任何渠道的短信会记录日志「未命中任何渠道关键词，已跳过」

示例：

- Bark：`验证码` → 只推送验证码短信
- Telegram：`银行,消费` → 只推送银行/消费类短信
- 飞书：留空 → 接收所有短信

## 后台守护与存活状态

App 通过 `posix_spawn` 以 `--daemon` 启动同一份可执行文件作为独立后台守护进程（独立进程组、stdio 重定向到 `/dev/null`）：

- 守护进程负责读取新短信、路由、推送与重试
- 每 3 秒向 `/tmp/smsforward/helper.status` 写入心跳（`pid` / `sent` / `fail` / `rowid` / `channels` / `started` / `time` 等）
- 配置、PID、断点、日志分别写入 `/tmp/smsforward/config.plist`、`helper.pid`、`lastrowid`、`smsforward.log`
- App 前台每秒读取状态：显示心跳时间与运行时长，心跳超过 30 秒未更新会显示「⚠ 守护进程在但心跳已停」；守护未运行但配置为运行状态时状态栏变红，并显示上次心跳时间
- 守护进程每轮检查 App 包是否仍存在，App 被卸载后自动退出

> 限制：TrollStore 不提供 root / launchd，系统重启或守护进程被系统回收后不会自动拉起。此时重新打开 App 即会自动恢复监听（状态栏会有红色提示与上次心跳时间）。

## 工作原理

```
┌────────────────────────────── iPhone (iOS 15 + TrollStore) ──────────────────────────────┐
│                                                                                          │
│  /var/mobile/Library/SMS/sms.db                                                          │
│        │ (只读 + kqueue 监听 -wal，300ms 去抖 + 10s 兜底轮询)                              │
│        ▼                                                                                 │
│  SMSForward --daemon 守护进程                                                             │
│    ├─ SMSStore：ROWID 增量读取、attributedBody 解析、schema 自适应                         │
│    ├─ 过滤：onlySMS / onlyOTP / 关键词路由                                                │
│    └─ 多渠道发送（独立重试 + 按渠道 UTF-8 安全截断）                                        │
│         ├─ Bark / PushPlus / 邮箱 / 通用 Webhook                                           │
│         └─ 飞书 / 企业微信 / 钉钉 / Telegram                                               │
│                                                                                          │
│  前台 App（UIKit）：配置界面 / 启停控制 / 运行日志 / 心跳状态，每 1.2s 刷新                 │
└──────────────────────────────────────────────────────────────────────────────────────────┘
```

## 安装

### 方式一：下载 Release

前往本仓库的 **Releases** 页面下载 `SMSForward.ipa`，发送到 iPhone 后用 **TrollStore** 打开并安装。

### 方式二：GitHub Actions 云端编译（无需 Mac）

仓库已内置 `.github/workflows/build-ipa.yml`，使用 GitHub 的 macOS runner 编译并签名：

1. 把本项目全部文件上传到 GitHub 仓库根目录（包含隐藏的 `.github/` 目录）。
2. 进入 **Actions → Build TrollStore IPA → Run workflow**；或 push 到 `main` / `master` 自动触发；或推送 tag（如 `v2.1`）自动创建 Release。
3. 在运行记录底部 **Artifacts** 下载 `SMSForward-ipa`（含 `SMSForward.ipa` 与 `.sha256`）。
4. 用 TrollStore 安装 IPA。

> 建议使用 Public 仓库（Actions 分钟数免费）；Private 仓库的 macOS runner 消耗 10 倍分钟数。

### 方式三：本地构建

Linux 下使用 `clang + ld64.lld + ldid + theos SDK` 构建，无需 Mac：

```bash
# 1. 下载精简 SDK（约 16 MB）并解压
curl -L -o iPhoneOS15.6.sdk.tar.xz \
  https://github.com/theos/sdks/releases/download/master-146e41f/iPhoneOS15.6.sdk.tar.xz
tar -xJf iPhoneOS15.6.sdk.tar.xz

# 2. 编译 ldid
git clone --depth 1 https://github.com/ProcursusTeam/ldid.git && make -C ldid

# 3. 构建
IOS_SDK="$PWD/iPhoneOS15.6.sdk" LDID="$PWD/ldid/ldid" ./build.sh
```

产物位于 `out/SMSForward.ipa`。macOS 本地构建可参考工作流中的 `clang + codesign` 步骤。

## 使用说明

1. 用 TrollStore 安装并打开 **短信转发** App。
2. 在顶部状态卡片确认「数据库：可读」。
3. 在需要的渠道卡片中打开开关，填写该渠道配置（可同时开启多个渠道）。
4. 每个渠道可按需填写「关键词路由」，不填表示全部转发。
5. 点击 **发送测试推送（所有已启用渠道）**，确认每个已启用渠道都能收到测试消息。
6. 点击 **开始监听**，App 会启动后台守护进程；状态栏出现 `后台守护运行中（PID … · 心跳 … 秒前 · 已运行 …）` 即表示运行正常。
7. 如需停止，点击 **停止监听**。

修改任一配置后，若守护进程正在运行，会自动重启守护以加载新配置。

### 通用 Webhook 请求格式

```json
{
  "title": "短信 · 10086",
  "body": "短信正文",
  "text": "短信 · 10086\n短信正文\n时间：12-24 14:30 · SMS",
  "from": "10086",
  "service": "SMS",
  "time": "12-24 14:30"
}
```

请求方法为 `POST`，`Content-Type: application/json; charset=utf-8`。

## 项目结构

| 文件 | 说明 |
|---|---|
| `main.m` | 程序入口：`--daemon` 进入后台守护进程，否则启动 UIKit 界面 |
| `UI.h` / `UI.m` | `PasteTextField`（保留长按粘贴，无独立粘贴按钮）、多渠道配置界面、`AppDelegate` |
| `ForwardEngine.h` / `ForwardEngine.m` | 配置读写、渠道选择/关键词路由、启停、kqueue 监听、各渠道推送、守护心跳与状态 |
| `SMSStore.h` / `SMSStore.m` | 只读 `sms.db` 读取器（表结构自适应、增量查询、attributedBody 解析） |
| `SMTPClient.h` / `SMTPClient.m` | 精简 SMTP 客户端（465 隐式 TLS / 其他端口 STARTTLS，AUTH LOGIN/PLAIN） |
| `Common.h` / `Common.m` | 渠道与配置键常量、字符串/时间/UTF-8 截断/HMAC-SHA256 工具、共享状态与守护进程管理 |
| `Info.plist` | 应用信息（`NSAllowsArbitraryLoads`） |
| `entitlements.plist` | TrollStore 保留的 entitlements：`platform-application`、`no-sandbox`、`storage.Messages`、`storage.MessagesMetaData` |
| `build.sh` | Linux 交叉编译脚本 |
| `.github/workflows/build-ipa.yml` | GitHub Actions 云端编译 IPA 工作流 |

## 常见问题

**Q：支持哪些系统？需要越狱吗？**
需要 iOS 15.0+ 并安装 **TrollStore**（利用其提供的任意 entitlements 读取短信数据库），不需要越狱。

**Q：为什么状态栏显示「数据库：无法读取」？**
确认 IPA 是由 TrollStore 安装且 `entitlements.plist` 中的四项权限已保留；如果使用其他签名工具安装，应用无法读取 `/var/mobile/Library/SMS/sms.db`。

**Q：为什么守护进程会停止？**
TrollStore 环境没有 launchd，系统重启、内存回收或手动杀进程都会导致守护退出。重新打开 App 会自动恢复，状态栏会显示上次心跳时间。

**Q：为什么新短信没有转发？**
依次检查：
1. 是否开启至少一个渠道并开启对应开关；
2. 该渠道的关键词路由是否命中（日志会提示「未命中任何渠道关键词，已跳过」）；
3. 全局「只转发验证码短信」「只转发 SMS」是否误过滤；
4. 是否首次启动时位于历史短信之后（首次启动默认跳过历史短信）；
5. 日志中查看具体渠道的失败原因。

**Q：邮箱推送失败提示 535？**
QQ/163 等邮箱需要使用「授权码 / 应用专用密码」，不是登录密码；确认已开启 SMTP 服务。

**Q：为什么 PushPlus 的 ClawBot 偶尔收不到？**
微信 ClawBot 有官方限制：绑定后需主动发起对话，每下发 10 次及每 24 小时需要主动发起一次对话。需要稳定触达建议使用「新消息ClawBot」（cmcc，仅中国移动）或飞书/钉钉/企业微信/Telegram。

**Q：短信正文为空或异常？**
部分是 iMessage 或带 `attributedBody` 的记录；可在日志中确认服务类型，或关闭「只转发 SMS」对比。

**Q：配置和短信内容会上传到第三方吗？**
不会。App 没有自建服务器，短信只发送到你配置的渠道地址；PushPlus/Bark/飞书等由对应平台接收。所有配置（含 SMTP 授权码、Bot Token 等）以明文保存在本机，请自行妥善保管设备。

## 版本历史

- **v2.1**：PushPlus 新增发送渠道选择（公众号 / 微信ClawBot / 新消息ClawBot，`channel=clawbot|cmcc`）。
- **v2.0**：支持多渠道同时推送；新增飞书、企业微信、钉钉、Telegram；每渠道关键词路由；守护进程心跳与存活状态显示；去掉粘贴按钮恢复长按粘贴；v1 配置自动迁移。
- **v1.5**：后台守护改为 kqueue 事件驱动，WAL 重置自动恢复，10 秒兜底轮询。
- **v1.4**：移除静音音频保活，改为独立 `--daemon` 子进程，`lastRowid` 跨进程一致。
- **v1.3**：修复 PushPlus 纯 token 校验。
- **v1.2**：输入框长按粘贴修复。

## 安全与免责声明

- 本项目仅用于个人学习、技术研究与自有设备的短信转发，请勿用于发送垃圾信息、非法获取验证码或其他违法用途。
- 短信内容属于高度敏感信息，请确保你配置的推送渠道与网络环境可信；建议使用 HTTPS 地址，并妥善保管设备与配置。
- TrollStore 安装的 App 带有较高权限（无沙盒、可读短信数据库），请仅安装你信任来源的 IPA。
- 使用本项目产生的任何后果由使用者自行承担。

## 致谢

- [TrollStore](https://github.com/opa334/TrollStore) 提供的永久签名与任意 entitlements 能力
- [theos](https://theos.dev/) 提供的 iOS SDK 与构建工具链
- 所有开源社区中分享 iOS 短信数据库结构与推送接口文档的开发者
