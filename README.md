# QuotaIsle（额度岛）

默认将指针移到 Mac 屏幕右上角，即可展开额度面板，查看已选平台的用量、余额和重置时间。在访达中再次打开运行中的 QuotaIsle 即可进入设置。选择「灵动岛悬停」后，指针停留 0.5 秒，胶囊会先向两侧变宽，再展开下方的卡片。提前移开会取消计时。指针可以移进卡片操作，离开灵动岛和面板后，卡片会缩回胶囊。「左上角」和「右上角」在指针移入时立即展开。

三种触发方式共用「棱镜」动画。面板从触发位置向外展开，青紫色光沿边缘扫过，卡片依次落位，进度条从 0 填充至实际用量。面板保持打开时，数据刷新直接显示最新值。指针中途离开或返回时，面板从当前位置折返。开启 macOS「减少动态效果」后，面板直接显示或隐藏。

## 安装悬停版

支持 macOS 13 或以上版本。源码构建需要 Swift 5.9 或以上版本、Xcode Command Line Tools 和 Python 3。打开终端执行下面的命令。

~~~sh
git clone https://github.com/git-qiaozq/QuotaIsle.git
cd QuotaIsle
./build_app.sh
open ~/Applications/QuotaIsle.app
~~~

脚本将签名的本机开发版本安装到用户的 Applications 目录，并将 Python 采集器打包进应用。也可以用脚本的第一个参数指定输出目录。登录项、显示偏好和钥匙串沿用 NotchQuota 的标识。安装时请只运行一个版本。

## 平台配置

| 平台 | 额度或余额 | 账户来源 |
| --- | --- | --- |
| Codex | 服务端返回的 5 小时或周窗口 | 本机 Codex CLI 登录 |
| Claude | 5 小时、周额度 | 本机 Claude Code 登录，读取用量接口 |
| Z.AI | 5 小时、周额度 | ZAI_API_KEY |
| Kimi | 5 小时、月/周额度 | KIMI_API_KEY |
| DeepSeek | 账户余额与自然月预算进度 | DEEPSEEK_API_KEY |
| OpenCode Go | 5 小时、周和月额度 | 工作区 ID 和登录 Cookie |
| Cursor | Cursor 模型、其他模型、按需消费 | 本机 Cursor 登录 |
| Grok | 周或月额度 | 本机 Grok 登录 |
| Antigravity | Gemini、Claude/GPT 的 5 小时与周额度 | 本机 Antigravity 桌面版或 agy CLI |

三个 API Key 可放在 `~/.config/quotaisle/keys.env`，每行一个 `KEY=VALUE`，或使用原钥匙串服务 NotchQuota/zai、NotchQuota/kimi、NotchQuota/deepseek。DeepSeek 默认月预算为 ¥100（可在设置窗口调整），每月 1 号归零并按余额下降自动累计本月消费；如需补齐首次启用前当月已花金额，可在 `keys.env` 中选填 `DEEPSEEK_MONTH_BASELINE=YYYY-MM:金额`（仅在对应自然月生效）。OpenCode Go 从 `~/.config/quotaisle/opencode_go.json` 读取 workspaceId 和 authCookie。首次读取时，采集器会将 `~/.config/notchquota` 下对应的普通文件迁入新目录。同名时以新目录的文件为准。

Antigravity 优先读取桌面版的本地额度接口。桌面接口不可用时，采集器使用本机 agy CLI 1.5.22 起提供的 `agy usage --json`，通过已有登录状态静默查询。查询超时、需要登录或缺少该子命令时，卡片显示上次有效额度和采样时间，没有历史数据时显示「暂不可用」，下一轮会再试。卡片显示 Gemini 与 Claude/GPT 共享额度池，未提供周额度时只显示 5 小时窗口。应用在本机查询各平台，每分钟安排采集，按平台缓存并在锁屏或睡眠时暂停。悬停展开时显示最近一轮的采集结果。Claude 的采集只读取用量。Grok 读取 `~/.grok/auth.json` 里的本机登录（目录可用 `GROK_HOME` 覆盖），查询与 Grok 客户端相同的额度接口，显示周或月窗口的已用比例和重置时间。未登录或登录过期时，卡片提示打开一次 Grok；查询失败时显示上次成功结果。

## 原生实时活动

在具备 macOS 27.3 SDK 的 Xcode 中打开 QuotaIsle.xcodeproj，选择 QuotaIsle scheme，为主应用与 QuotaIsleActivity 扩展选择同一签名团队，然后构建运行。本地构建脚本提供悬停版本，Xcode 工程同时构建并嵌入 WidgetKit 扩展。

在启用扩展的构建中，从悬停面板进入「实时活动」，点击指标旁的图钉开始关注。支持百分比、账户余额和文本用量。紧凑视图显示平台与余量，展开可看重置倒计时或返回全部额度。一次关注一个窗口，用户可主动结束；到达窗口结束时间或会话上限后自动结束。实时活动的展示位置与权限由 macOS 管理。

[Apple 的 Mac 实时活动开发示例](https://developer.apple.com/videos/play/tech-talks/111467/)

## 开发验证

~~~sh
swift build -c release
python3 -B -m unittest discover -s probe
~~~

在 macOS 图形会话中，可单独编译并运行面板动画测试。默认离屏采样，添加 `--preview` 可在主屏幕依次预览右上角、灵动岛和左上角。两种模式都使用模拟数据，不启动采集器。

~~~sh
mkdir -p .build
swiftc -parse-as-library Sources/QuotaIsle/{PanelView,DisplayPreferences,QuotaModel}.swift scripts/PanelMotionTests.swift -o .build/PanelMotionTests
.build/PanelMotionTests
.build/PanelMotionTests --preview
~~~

GitHub Actions 的 **Build native Live Activity** 支持手动触发，用包含 macOS 27.3 SDK 的托管 Mac 检查主程序、扩展及应用包结构。

本项目由 [NotchQuota](https://github.com/git-qiaozq/NotchQuota) 独立发展而来。
