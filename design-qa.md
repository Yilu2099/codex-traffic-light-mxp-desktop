# 2026-12-25 · 1.2.215 补齐 Grok 与反重力真人活动时间采集

基于最新 `origin/main`（`b52f29f`）合入分支 `codex/grok-antigravity-activity-20261225`。Mac 状态栏客户端升至 `1.2.215`：
- `ToolHumanActivity.swift`：新增 Grok 会话更新/提示历史/用量 JSON、Antigravity 会话库（SQLite 快照安全读取）及奏折中 Grok/Antigravity 通道的真人互动时间采集，并纳入变更监听与增量缓存，统一开工、收工与在线状态统计。
- `ToolHumanActivityTests.swift` 与 `main.swift`：补齐 Grok、Antigravity 与奏折对应通道真人活动时间采集与边界去重单测。

配套网站 `1.2.216` 与 Windows `1.2.213` 已同步扩展服务端真人互动白名单并更新后台内部更新记录。全量 Swift 测试、Release 构建与 `git diff --check` 通过后推送 `origin/main` 并执行签名打包发布（100% 灰度、非强制）。回退时在锁内暂停分发或发布更高版本签名包。

---

# 2026-12-25 · 1.2.214 Mac 客户端减法加固与防卡死升级

基于最新 `origin/main`（`19e3ee2`）合入分支 `codex/mac-simplification-20261225`。Mac 状态栏客户端升至 `1.2.214`，完成采集与更新链路减法加固：
- `CollectorHealth.swift`：Codex 采集健康检查新增按文件大小与修改时间的持久化增量缓存，未变动文件不再重复读盘，变动后自动失效重检。
- `ClaudeTokenUsage.swift`、`ToolTokenUsage.swift`、`ExtraToolTokenUsage.swift`、`TodayCodexUsage.swift`、`NativeUsageReceipt.swift`、`OfficialCodexUsage.swift`：跳过流式写入未闭合尾行误报，混杂损坏记录的文件按签名缓存有效用量与失败计数，避免重复扫盘或丢失有效数据。
- `ClientUpdate.swift`、`WanheStatusUpdaterMain.swift`、`TeamUsageSync.swift`、`AppDelegate.swift`：区分安装包损坏错误与临时网络错误，更新退避上限封顶 6 小时（绝不永久放弃升级），简化冗余卡口并补充 `MacSimplificationTests.swift` 全套单测。

配套网站 `1.2.215`（`2e61d1c`）与 Windows `1.2.212` 已同步更新后台内部更新记录。全量 Swift 测试、Release 构建与 `git diff --check` 通过后推送 `origin/main` 并执行签名打包发布（100% 灰度、非强制）。回退时在锁内暂停分发或发布更高版本签名包。

---

# 2026-12-24 · 1.2.213 采集容错深化与更新错误脱敏修复

基于最新 `origin/main`（`5171802`）合入分支 `codex/mac-p0-p1-fix-20261224`。Mac 状态栏客户端升至 `1.2.213`，深化审阅修复：在 `ClientUpdate.swift` 与 `WanheStatusUpdaterMain.swift` 新增更新错误脱敏逻辑（剥离本地路径与凭据），增强 `CollectorHealth.swift` 对 Codex 损坏行检测并与服务端白名单对齐，同时修复 `AntigravityUsageCollector.swift`、`ClaudeTokenUsage.swift`、`CodingCLITokenUsage.swift`、`ToolTokenUsage.swift` 在混杂损坏记录时的失败计数与缓存保护，并补齐单元测试。

配套网站 `1.2.213` 与 Windows `1.2.211` 已同步更新后台设备健康诊断与内部更新记录。全量 Swift 测试、Release 构建与 `git diff --check` 通过后推送 `origin/main` 并执行签名打包发布（100% 灰度、非强制）。回退时在锁内暂停分发或发布更高版本签名包。

---

# 2026-12-23 · 1.2.212 采集健康自检审阅修复

基于最新 `origin/main`（`de69d99`）合入分支 `codex/mac-collector-review-fix-20261223`。Mac 状态栏客户端升至 `1.2.212`，跟进审阅修复：优化 `CollectorHealth.swift` 状态判定（未安装工具不再误报报错）、加固 Claude、反重力、奏折及各 Coding CLI 采集与边界处理，并补齐单元测试。

配套网站 `1.2.212`（`51a0ca3`）与 Windows `1.2.210` 已同步更新后台设备健康看板与内部更新记录。全量 Swift 测试、Release 构建与 `git diff --check` 通过后推送 `origin/main` 并执行签名打包发布（100% 灰度、非强制）。回退时在锁内暂停分发或发布更高版本签名包。

---

# 2026-12-23 · 1.2.211 采集健康自检与防漏算加固

分支 `codex/collector-health-fix-20261223`（基线 `79bd125`）。Mac 状态栏客户端升至 `1.2.211`，同步接入轻量脱敏采集健康上报（`CollectorHealth.swift`），上报各工具目录存在性、文件扩展名计数、解析成功/失败数及额度已用但零 Token 异常信号，不上传任何对话正文、路径或凭据；菜单新增手动自检/上报触发入口，并加固反重力、奏折与各 Coding CLI 采集兼容性。

Release 构建、205 项 Swift 全量测试及 `git diff --check` 全部通过（仅保留原有 Cursor 采集并发编译警告）。配套网站 `1.2.211`（`bcb6ef4`）已同步更新后台设备健康看板与内部更新记录。待推送 `origin/main` 后执行签名打包发布（全量 100%、非强制），并核验公网 manifest、安装包 SHA-256 与 Ed25519 签名。回退时在锁内暂停分发或发布更高版本签名包。

---

# 2026-12-13 · 1.2.210 多会员轮播与独立余额

分支 codex/innovation-accuracy-20261213。Mac 主面板打开时从主力额度开始，每 5 秒切换一项，顶部悬停暂停，点顶部图标或名称可切到下一项，离开后恢复。只显示当前成员且存在有效余额的工具，同一工具依次优先周、月度总额、月度代码、5 小时，保留 Codex 积分展示。只有一项时不轮播。成员列表固定主力余额，各工具图标悬停时按各自周期和重置时间展示，不借用主力数值。

Release 构建、204 项测试及差异检查通过。模拟会员数据原生渲染，隔离 SwiftUI 验证器实测 5 秒后切换，模拟悬停、点击及移开事件依次得到 Codex、Kimi、反重力，复查 Codex 浮窗。基线 e15f4ec，签名发布和设备上报待核验。若需回退，暂停分发并签署更高修复版本，旧客户端可忽略新增字段。

---

# 2026-12-13 · Mac 1.2.209 本机用量对账

Mac 提交 e15f4ec 和网站记录 e86f6c2 均已推送至 GitHub main 并发布。全员非强制。公网下载、SHA-256、Ed25519 及四个通用二进制校验通过。本机由签名更新器升级，运行路径与安装文件已核对，两个 LaunchAgent 正常。已确认本机生成对账汇总，服务端收到新版用量快照。其他设备逐台安装情况待各自回执，不能用版本清单代替。

分支 codex/innovation-accuracy-20261213。会话号只用于本地关联，对账计数随已有缓存保存在本机，无新增网络调用或上报字段。继续按日取较大值。奏折 T3 已将缓存写入包含在输入中，拆分后仅计一次。此前已上传日账不自动冲减。读取数据库失败时沿用窗口内的上次成功汇总，下次重试。

脱敏隔离回放 903 个会话，全部匹配，844 轮缺少完整计数。修正前后奏折汇总一致。Release 203 项测试通过，覆盖异常缓存、弱关联、缓存拆分和跨日刷新。发布前本机和线上均为 1.2.208。回退时锁内暂停分发，已更新设备使用更高版本签名修复。

---

# 2026-12-13 · 1.2.208 Codex 图标与桌面采集

Mac 1.2.208 签名更新已发布，本机已从 1.2.207 更新并上报。分支 `codex/innovation-accuracy-20261213`，基线 `b662da5`，发布提交 `904f352`，配套网站 `212494e` 已发布并写入后台更新记录。发布时已核对两端 GitHub main。沿用全部设备开放、非强制策略。公网下载包的 SHA-256 和 Ed25519 验签通过，四个可执行文件均含 arm64 与 x86_64，包内包含黑白 GPT 标志与反重力图标。

使用现有签名更新器完成升级。已核对本机 current、四个二进制文件与正式包一致，运行进程来自新版目录，状态栏运行中，更新器待命且退出码为 0。服务端已收到安装回执和该设备发布后的 1.2.208 用量快照。设备验收只覆盖已取得实证的本机，其他设备待各自联网更新。需回退时在发布锁内核对线上版本并暂停分发问题版本，已安装的设备使用更高版本的签名修复包，保留身份、缓存和历史日账。

| 项目 | 原因和影响 | 验证与回退 |
| --- | --- | --- |
| 工具图标 | 旧面板过滤 Codex。现按当期工具明细展示黑白 GPT 标志。成员名 16 pt，图标 13 pt，点击范围 21 pt。Gemini CLI 与反重力共用一枚反重力图标，悬停按来源显示，排序取其中靠前的位置，不改账目。 | 原生面板 `tools` 合成预览包含单独的 Codex、单独的 Gemini CLI 和两种 Gemini 来源同时出现。回退时同时恢复视图、图标资源与成员模型，不改服务器数据。 |
| Kimi 桌面端 | 原来只搜两处会话目录，漏掉桌面运行时。扩展现有解析器，跨目录副本按会话去重，仅主代理的明确用户输入可补无 ID 活动。 | 测试包含行号偏移、不同会话同时间同用量、累计行、定时任务、子代理和缓存重放。回退两个采集入口可停止新增采集。服务端日账保留较大值，已上传数据须另行对账，不能靠降级冲回。 |
| Kimi、Grok 额度 | 未注明周期的余额可能被当成周额，缺失百分比可能被当成未使用。取消默认猜测，缺证据时留空。 | 验证显式零、满额、过期、月度、未知周期和无效值。可单独回退解析器，不改登录态与授权。 |

Release 构建与全套 202 项测试通过，差异检查通过。原有 Cursor 采集并发警告仍在。脱敏计数回放核对逐条求和与重复扫描，未调用线上同步。未验证第三方应用使用 Kimi 月订阅 Key 的完整账目，也未验证 Grok Bot 的独立桌面 Token 来源。反重力和奏折维持同日取较高值，分离两处独有的请求仍需可对账的标识。

---

# 2026-11-20 · 调整状态栏页头比例

- 分支 `codex/status-header-balance-20261120`，基线 `origin/main` 的 `f90c1f3`。发布客户端版本 `1.2.188`。
- 页头 96 点，品牌标志 48 点，「查看余额」胶囊 32 点且略微收窄，44 点点击高度和持续流光保留。
- 已检查收起与展开余额的原生面板，用户确认比例。按团队的 Apple 芯片设备范围发布 arm64 安装包，清单全量开放、非强制。
- arm64 Release 构建、201 项 Swift 测试、从签名包渲染原生面板及 `git diff --check` 通过。
- 源码 `ff8fb27` 已推送 GitHub `main`。线上安装包约 6.9 MB，SHA-256、Ed25519 和四个程序的 arm64 架构均已回读验证。
- 首轮回读时，14 条适用 Mac 更新通道的注册记录中，3 台已安装并以 `1.2.188` 上报，包括 MacBook 和 Studio；其余待各设备自动检查或恢复上报。已核对 Studio 版本指针、运行中的采集程序、更新 LaunchAgent 和包内程序一致性。
- 网站后台更新记录已推送网站仓库 `main` 的 `945b38c`，186 项网站测试通过。网站服务未重新部署，线上排行榜 API 已读到客户端发布版本 `1.2.188`。

---

# 2026-11-20 · 加高状态栏顶部和余额入口

- 分支 `codex/balance-glow-continuous-20261120`，基线 `origin/main` 的 `3fcff7d`。发布客户端版本 `1.2.187`。
- 页头 66 点、品牌标志 38 点、「查看余额」按钮 36 点。浅绿描边以约 2 秒一圈的速度持续转动，展开余额时继续，关闭面板时停止。尊重系统的减少动态效果设置。
- 已确认原生面板预览。AppKit 验证了连续转动、余额展开、关闭和重新打开。Release 构建、201 项 Swift 回归测试和 `git diff --check` 通过。
- 正式更新包编译并核对 Apple 芯片及 Intel 两种架构。Intel 切片通过 Rosetta 的原生面板渲染与签名校验用例。正式更新开放给全部 Mac 客户端，非强制。Windows 走独立更新通道。
- 源码 `727d7da` 已推送 GitHub `main`。线上 Mac 清单为 100%、非强制、无设备白名单。公开安装包的哈希、Ed25519 签名及四个程序的双架构均已回读验证。
- 发布核查时，14 条可用 Mac 更新通道的注册记录中，11 台已安装并以新版完成采集上报，包括 MacBook 与 Studio。其余 3 条无近期上报。4 条 Windows 注册记录没有收到 Mac 包，Windows 线上清单仍为 `1.2.172`。
- 网站后台更新记录已推送网站仓库 `main` 的 `228a836`。186 项网站测试通过。网站服务未重新部署，线上排行榜 API 已读到 `1.2.187`。

---

# 2026-11-20 · 状态栏「查看余额」流光

- 分支 `codex/balance-glow-preview-20261120`，基线 `origin/main` 的 `ae21e1f`。客户端版本 `1.2.186`。
- 浅绿高光沿原生胶囊描边约 2 秒绕行一圈。系统开启减少动态效果时停用流光。
- 在 Mac Studio 打开实际 AppKit 弹出面板，并用进程内 AppKit 鼠标进入事件检查真实按钮的跟踪区域。开场结束后静止，进入触发一次，停留保持静止，移开后再次进入可重播。开场未结束时进入不重启。
- Release 构建、201 项 Swift 回归测试及 `git diff --check` 通过。
- 已发布源码 `7d5ffa4` 已推送 GitHub `main`。线上签名版本 `1.2.186` 沿用上一版的 MacBook、Mac Studio 两台设备范围，非强制。安装包 SHA-256 和 Ed25519 签名回读通过，其余 16 台已注册设备均不符合更新条件。
- Mac Studio 与 MacBook 均返回安装回执，并以 `1.2.186` 完成采集上报。Studio 已核对当前安装及两个 LaunchAgent。MacBook 的直接界面验收待核实。
- 网站后台更新记录已提交到网站仓库 `main` 的 `5984ef3`，186 项网站测试通过。网站服务未重新部署，线上排行榜 API 已读到客户端发布版本 `1.2.186`。

---

# 2026-11-20 · 状态栏余额入口

- 分支 `codex/status-balance-20261120`，开发基线 `origin/main` 的 `3b1808a`。
- 面板每次打开时优先显示排行榜。「查看余额」展开原有的 Codex 和 Claude 额度卡，「收起余额」恢复榜单空间。已核对网站主线保留历史排行入口与页面。
- 左上角文案为「用 AI 手搓世界，人人都是造物主」。
- Release 构建、201 项 Swift 测试和 `git diff --check` 通过。使用示例数据核对 456 × 640 的原生 SwiftUI 排行榜、余额展开及无 Claude 配置的截图。
- 界面已确认。发布源码 `12f2c2b` 已推送至 GitHub `main`，签名版本 `1.2.185` 仅向张璐的 MacBook 与 Studio 开放，未启用强制更新。
- 线上安装包的 SHA-256 与 Ed25519 签名核验通过。两台设备均返回安装回执，并以 `1.2.185` 完成采集上报。其余 16 台已注册设备不符合本次清单的更新条件，未发现新版本回执。
- 网站后台更新记录已提交到网站仓库 `main` 的 `4414d68`，网站服务未随本次客户端更新重新部署。设备实机界面未重新目测。

---

# Design QA — Mac 状态栏与网页版使用说明版本同步 v1.2.53

- source visual truth: installed status popover card layout
- visual baseline: `/Users/lu/Desktop/开发/创新局/状态栏开工文案-client-v1.2.52-20260823/artifacts/status-popover-v1.2.52.png`
- client UI: no visible layout or copy change; this release keeps the Mac client version aligned with the website guide release
- viewport: native SwiftUI popover at 456 × 640 points, Aqua light appearance, 2x capture
- implementation pixels: 912 × 1280
- state: current local team data, four joined members visible

## Findings

- No actionable P0, P1, or P2 mismatch remains.
- Missing start values are formatted as `待开工` with no redundant prefix.
- Known start values are formatted as `开工 HH:mm`; the capture visibly shows `开工 09:33`, `开工 10:16`, `开工 09:59`, and `开工 10:05`.
- The existing diagonal amber/blue work band, quota geometry, avatar layout, Token alignment, and interactions are unchanged.
- The formatter test covers nil, empty, and known-time states.
- All 66 executable tests and the release build passed.

final result: passed
