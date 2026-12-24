# SMSForward（巨魔版短信转发）v2.1

iOS 15 + TrollStore 单机短信转发：只读打开 `/var/mobile/Library/SMS/sms.db`，监听数据库变更读取新短信，**可同时启用多个渠道**推送到 Bark / PushPlus / 邮箱(SMTP) / 通用 Webhook / 飞书 / 企业微信 / 钉钉 / Telegram，并支持**按渠道的关键词路由**。

## 文件结构

| 文件 | 说明 |
|---|---|
| `main.m` | 程序入口：`--daemon` 进入后台守护进程，否则启动 UIKit 界面 |
| `UI.h` / `UI.m` | `PasteTextField`（保留长按粘贴，无独立粘贴按钮）、`ViewController`（多渠道配置界面）、`AppDelegate` |
| `ForwardEngine.h` / `ForwardEngine.m` | 核心引擎：配置读写、多渠道选择与关键词路由、启停、轮询 / kqueue 事件监听、各渠道推送、守护心跳与状态 |
| `SMSStore.h` / `SMSStore.m` | 只读 `sms.db` 读取器（表结构自适应、增量查询、attributedBody 文本解析） |
| `SMTPClient.h` / `SMTPClient.m` | 精简 SMTP 客户端（465 隐式 TLS / 其他端口 STARTTLS，AUTH LOGIN/PLAIN） |
| `Common.h` / `Common.m` | 渠道枚举与名称、配置键、字符串 / 时间 / UTF-8 截断 / HMAC-SHA256 工具、共享状态目录、PID 文件与 `posix_spawn` 启停守护进程 |
| `Info.plist` | 应用信息（`NSAllowsArbitraryLoads`，无后台模式声明、无静音音频保活） |
| `entitlements.plist` | TrollStore 保留的四个 entitlement（platform-application / no-sandbox / Messages / MessagesMetaData） |
| `build.sh` | Linux 下用 clang + ld64.lld + ldid + theos SDK 构建 IPA |

模块依赖方向：`main.m` → `UI` / `ForwardEngine` → `SMSStore` / `SMTPClient` → `Common`；无循环依赖。

## 重新构建（Linux，无需 Mac）

```bash
# 1. 下载精简 SDK（约 16 MB）并解压
curl -L -o iPhoneOS15.6.sdk.tar.xz \
  https://github.com/theos/sdks/releases/download/master-146e41f/iPhoneOS15.6.sdk.tar.xz
tar -xJf iPhoneOS15.6.sdk.tar.xz

# 2. 编译 ldid（签名工具）
git clone --depth 1 https://github.com/ProcursusTeam/ldid.git && make -C ldid

# 3. 构建
IOS_SDK="$PWD/iPhoneOS15.6.sdk" LDID="$PWD/ldid/ldid" ./build.sh
```

## 用 GitHub Actions 云端编译 IPA（无需 Mac/Linux）

仓库已内置 `.github/workflows/build-ipa.yml`，使用 GitHub 的 macOS runner（自带 Xcode + iOS SDK）编译并 ad-hoc 签名（保留 TrollStore entitlements），无需本地环境：

1. 在 GitHub 新建仓库（建议 Public，Actions 分钟数免费；Private 仓库会消耗 macOS 10 倍分钟数）。
2. 把本项目**目录内的全部文件**（包含隐藏目录 `.github/`）上传到仓库根目录并提交；或直接上传 `SMSForward-v2.1-github-ready.zip` 解压后的内容。
3. 触发编译：
   - 手动：仓库 **Actions** → **Build TrollStore IPA** → **Run workflow**；
   - 或每次 push 到 `main` / `master` 自动编译；
   - 或推 tag（如 `git tag v2.1 && git push origin v2.1`）自动编译并创建 Release。
4. 等待约 1–2 分钟，在 Actions 运行页面底部 **Artifacts** 下载 `SMSForward-ipa`（包含 `SMSForward.ipa` 和 `.sha256`）；如果是 tag 构建，也可直接在 Releases 下载。
5. 把 `SMSForward.ipa` 发到 iPhone，用 **TrollStore** 打开安装即可。

工作流核心步骤（也可本地参考）：

```bash
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
mkdir -p build/Payload/SMSForward.app
clang -target arm64-apple-ios15.0 -isysroot "$SDK" -I. -fobjc-arc -O2 -fblocks \
  Common.m SMSStore.m SMTPClient.m ForwardEngine.m UI.m main.m \
  -framework UIKit -framework Foundation -framework CFNetwork -lsqlite3 \
  -o build/Payload/SMSForward.app/SMSForward
cp Info.plist AppIcon60x60@2x.png AppIcon60x60@3x.png build/Payload/SMSForward.app/
printf 'APPL????' > build/Payload/SMSForward.app/PkgInfo
codesign --force --sign - --timestamp=none --generate-entitlement-der \
  --entitlements entitlements.plist build/Payload/SMSForward.app
(cd build && zip -qry ../SMSForward.ipa Payload)
```

## 实现要点

- 数据库只读（`SQLITE_OPEN_READONLY` + `PRAGMA query_only=ON`；若 WAL 导致只读句柄打不开则退回读写句柄并保持 query_only）。
- 表结构自适应：用 `PRAGMA table_info(message)` 动态判断 `text / subject / service / address / handle_id / attributedBody` 是否存在，发件人优先 `address`，否则关联 `handle.id`。
- 轮询：按 `ROWID` 自增读取 `is_from_me = 0` 的新记录，`lastRowid` 存入 `NSUserDefaults` 断点续传。前台监听为 1.5 秒定时器；后台守护进程为事件驱动（kqueue）。
- 后台：App 以 `--daemon` 参数 `posix_spawn` 拉起同一份已签名可执行文件（独立进程组、stdio 重定向 `/dev/null`），守护进程负责轮询与推送，PID/配置/断点/状态/日志写入 `/tmp/smsforward/`（回退到临时目录或 Caches）。App 前台仅作控制台每 1.2 秒读取状态与日志；停止/改配置时向守护进程发 SIGTERM 并重启；守护进程每轮检查 App 包仍在，卸载后自动退出。
- **多通道同时通知**：8 个渠道可任意组合同时启用；每条新短信依次投递到所有「已启用且关键词命中」的渠道，每个渠道独立重试（HTTP 渠道失败重试 3 次，SMTP 认证失败不重试），任一渠道失败不影响其它渠道；日志逐渠道记录成功/失败。
- **关键词路由**：每个渠道可配置关键词（逗号/分号/换行分隔，留空 = 全部转发），匹配「发件人 + 正文」，命中任一关键词即转发该渠道；可实现如「验证码 → Bark」「银行 → Telegram」的按内容分流。
- **渠道**：
  - Bark：POST JSON 到 `/<key>`（`title / body / group / isArchive`），校验返回 `code == 200`。
  - PushPlus：POST `https://www.pushplus.plus/send`（`token / title / content / template=txt`，可选 `channel`），校验 `code == 200`；支持直接填 token 或完整 send 地址。设置页可选发送渠道：
    - `公众号(默认)`：不传 `channel`，走默认微信公众号渠道；
    - `微信ClawBot`：传 `channel=clawbot`（需先在 pushplus 个人中心 → 渠道配置绑定微信 ClawBot；绑定后需主动给 ClawBot 发一条消息激活；官方限制：每下发 10 次及每 24 小时需主动发起一次对话）；
    - `新消息ClawBot`：传 `channel=cmcc`（中国移动 5G 消息「新消息ClawBot」应用号，免费以短信形式推送到中国移动手机；需先在个人中心 → 渠道配置 → 新消息ClawBot 粘贴 `ak_`/`app_` 开头的 Channel API Key 完成绑定；仅中国移动号码）。
  - 邮箱：内置 SMTP 客户端（465 隐式 TLS，其他端口 STARTTLS，AUTH LOGIN/PLAIN，RFC 2047 主题 + base64 正文）。
  - 通用 Webhook：POST JSON（`title / body / text / from / service / time`）。
  - 飞书：群机器人 Webhook，`msg_type=text`；可选加签密钥（`timestamp + "\n" + secret` 作 HMAC-SHA256 key 签名）。
  - 企业微信：群机器人 Webhook，`msgtype=text`（正文按 1800 字节 UTF-8 安全截断），校验 `errcode == 0`。
  - 钉钉：群机器人 Webhook，`msgtype=text`；可选加签（`timestamp(ms) + "\n" + secret` 作消息、secret 作 HMAC 密钥，签名 URL 编码后拼到 URL），校验 `errcode == 0`。
  - Telegram：`https://api.telegram.org/bot<token>/sendMessage`（`chat_id / text`，3800 字符安全截断），校验 `ok == true`。
- **守护存活可见性**：守护进程每 3 秒写一次 `helper.status` 心跳（pid / sent / fail / rowid / channels / started / time）；App 状态栏显示「PID · 心跳 N 秒前 · 已运行时长」，心跳超过 30 秒显示 `⚠ 守护进程在但心跳已停`；守护未运行但配置为运行状态时状态文字变红并显示上次心跳时间。
- **界面**：每个渠道一张卡片（启用开关 + 关键词路由 + 渠道字段）；所有输入框保留长按「粘贴」，但不再显示独立的粘贴按钮。
- **配置迁移**：v2 首次启动会把 v1 的单通道配置（`mode + url` / SMTP）自动迁移为对应的已启用渠道，旧配置不丢。

## v2.1 更新

- PushPlus 渠道新增发送渠道选择：`公众号(默认)` / `微信ClawBot`（`channel=clawbot`）/ `新消息ClawBot`（`channel=cmcc`）。
- PushPlus 请求体会在选择了 ClawBot 时附加 `"channel": "clawbot" | "cmcc"`，其余字段（`token / title / content / template=txt`）不变；选择默认时不传 `channel`，兼容原有公众号推送。

## v2.0 更新

- 新增渠道：飞书、企业微信、钉钉、Telegram；支持同一短信同时推送到多个渠道（所有已启用且关键词命中的渠道依次投递、独立重试）。
- 新增按渠道的「关键词路由」（匹配发件人 + 正文，逗号/分号/换行分隔，留空全部转发）。
- 设置界面改为每渠道独立开关 + 字段 + 关键词卡片；支持同时配置并启停多个渠道；发送测试推送会发送到所有已启用渠道并逐渠道反馈结果。
- 移除输入框右侧「粘贴」按钮，恢复长按粘贴；保留安全输入框的粘贴能力。
- 新增守护进程心跳状态：每 3 秒刷新 `helper.status`，App 显示心跳时间与运行时长、心跳超时告警、上次心跳时间；渠道与推送计数改为按「次」统计（成功/失败次数）。
- 配置读写改为扁平键值字典，新增 v1 → v2 自动迁移。

## 历史版本

- v1.5：后台守护进程改为 kqueue 事件驱动（监听 `sms.db-wal`，300ms 去抖，WAL 截断/重建自动重开，10 秒兜底轮询）。
- v1.4：移除音频保活，改为独立 `--daemon` 辅助进程，`lastRowid` 跨进程一致。
- v1.3：修复 PushPlus 纯 token 校验。
- v1.2：输入框长按粘贴修复。
