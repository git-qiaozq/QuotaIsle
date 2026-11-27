# QuotaIsle（额度岛）

点击 Mac 菜单栏的仪表图标，就能查看七个平台的用量、余额和重置时间。未配置的平台会显示原因；某个平台暂时不可用时，面板会标出错误和本次运行中上次成功采集的时间。齿轮打开设置，支持开机启动、平台排序，以及旧款 Mac 的可选刘海或屏幕角落悬停。菜单栏始终显示全部平台。

## 安装菜单栏版

支持 macOS 13 或以上版本。源码构建需要 Swift 5.9 或以上版本、Xcode Command Line Tools 和 Python 3。打开终端执行下面的命令。

~~~sh
git clone https://github.com/git-qiaozq/QuotaIsle.git
cd QuotaIsle
./build_app.sh
open ~/Applications/QuotaIsle.app
~~~

脚本将签名的本机开发版本安装到用户的 Applications 目录，并将 Python 采集器打包进应用。也可以用脚本的第一个参数指定输出目录。登录项、配置和钥匙串沿用 NotchQuota 的标识，可以从原项目迁移。安装时请只运行一个版本。

## 平台配置

| 平台 | 额度或余额 | 账户来源 |
| --- | --- | --- |
| Codex | 服务端返回的 5 小时或周窗口 | 本机 Codex CLI 登录 |
| Claude | 5 小时、周额度 | 本机 Claude Code 登录，读取用量接口 |
| Z.AI | 5 小时、周额度 | ZAI_API_KEY |
| Kimi | 5 小时、周额度 | KIMI_API_KEY |
| DeepSeek | 余额、充值余额、赠送余额 | DEEPSEEK_API_KEY |
| OpenCode Go | 5 小时、周和月额度 | 工作区 ID 和登录 Cookie |
| Cursor | Cursor 模型、其他模型、按需消费 | 本机 Cursor 登录 |

三个 API Key 可放在 ~/.config/notchquota/keys.env，每行一个 KEY=VALUE，或使用原钥匙串服务 NotchQuota/zai、NotchQuota/kimi、NotchQuota/deepseek。OpenCode Go 从 ~/.config/notchquota/opencode_go.json 读取 workspaceId 和 authCookie。应用在本机查询各平台，每分钟安排采集，按平台缓存并在锁屏或睡眠时暂停。点击菜单栏读取已有快照，面板刷新按钮可以主动更新。Claude 的采集只读取用量。

## 原生实时活动

在具备 macOS 27.3 SDK 的 Xcode 中打开 QuotaIsle.xcodeproj，选择 QuotaIsle scheme，为主应用与 QuotaIsleActivity 扩展选择同一签名团队，然后构建运行。菜单栏脚本提供轻量版本，Xcode 工程同时构建并嵌入 WidgetKit 扩展。

在 macOS 27.3 或以上系统上，从完整面板点击某项指标旁的图钉开始关注。支持百分比、账户余额和文本用量。紧凑视图显示平台与余量，展开可看重置倒计时或返回全部额度。一次关注一个窗口，用户可主动结束；到达窗口结束时间或会话上限后自动结束。实时活动的展示位置与权限由 macOS 管理。系统低于 27.3 时使用菜单栏。

[Apple 的 Mac 实时活动开发示例](https://developer.apple.com/videos/play/tech-talks/111467/)

## 开发验证

~~~sh
swift build -c release
python3 -B -m unittest discover -s probe
~~~

GitHub Actions 的 **Build native Live Activity** 支持手动触发，用包含 macOS 27.3 SDK 的托管 Mac 检查主程序、扩展及应用包结构。

本项目由 [NotchQuota](https://github.com/git-qiaozq/NotchQuota) 独立发展而来。
