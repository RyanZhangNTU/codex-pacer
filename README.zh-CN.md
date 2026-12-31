<a id="readme-top"></a>

<div align="center">

<p>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme-title-dark.png">
  <img src="docs/assets/readme-title-light.png" width="451" alt="Codex Pacer">
</picture>
</p>

<h3>AI Coding 的最佳伴侣</h3>

不用再盯着 Thinking，也不用反复切换窗口看它做到哪了。<br>
Pacer 替你盯着每个任务的进度，你不再分心，效率自然更高。

<p>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme-agents-dark.zh-CN.png">
  <img src="docs/assets/readme-agents-light.zh-CN.png" width="963" alt="支持 Codex、Claude Code、DeepSeek Harness、WorkBuddy 和 Antigravity，更多工具即将支持">
</picture>
</p>

<a href="https://github.com/RyanZhangNTU/codex-pacer/releases/latest"><img src="docs/assets/download-mac.zh-CN.png" height="56" alt="免费下载 macOS 版"></a>
&nbsp;
<a href="https://github.com/RyanZhangNTU/codex-pacer/releases/latest"><img src="docs/assets/download-windows.zh-CN.png" height="56" alt="免费下载 Windows 版"></a>

[![最新版本](https://raw.githubusercontent.com/RyanZhangNTU/codex-pacer/badges/release.svg)](https://github.com/RyanZhangNTU/codex-pacer/releases/latest)
[![下载量](https://raw.githubusercontent.com/RyanZhangNTU/codex-pacer/badges/downloads.svg)](https://github.com/RyanZhangNTU/codex-pacer/releases)
![macOS 14 及以上](docs/assets/badge-macos.svg)
![Windows 10 及以上](docs/assets/badge-windows.svg)
[![MIT 许可证](docs/assets/badge-license.svg)](LICENSE)

[功能](#features) · [支持的工具](#supported-agents) · [安装](#install) · [使用指南](docs/guide.zh-CN.md) · [交流群](#community) · [English](README.md)

<p><img src="docs/assets/readme-hero.zh-CN.png" width="100%" alt="Mac 菜单栏里的 Codex Pacer（演示数据）：系统图标旁边是任务数和总速度，下方展开的任务列表里有 Antigravity、Claude Code 和 SSH 主机上的 Codex 正在运行的任务，各带进度圆环、速度和模型，还有一个已结束的 DeepSeek 任务"></p>

</div>

<a id="features"></a>

## 不用再盯着 Thinking

Agent 只会告诉你它在 *Thinking…*，Pacer 告诉你：**已经完成 78%**，实时更新。

<p><img src="docs/assets/readme-progress.zh-CN.png" width="100%" alt="一个任务从开始到做完时 Pacer 的任务图标：思考中 12%、执行工具 45%、输出回复 78%、100% 时变成对勾；三个任务一起跑时显示 3 和平均进度"></p>

- **圆环就是进度**：Agent 会汇报这次请求完成了多少，圆环随之填向 100%。瞄一眼就知道是再等等，还是先去忙别的。
- **图标就是步骤**：思考中、执行工具、输出回复。
- **做完了打勾**，需要你时变成琥珀色。
- **同时跑好几个**？数字是正在跑的任务数，圆环是它们的平均进度。

**上下文用了多少，也看得见**：任务图标里的圆会随对话用掉的上下文越填越满，压缩上下文时也会显示出来。

<p><img src="docs/assets/readme-context.zh-CN.png" width="100%" alt="任务图标里的圆随对话用掉的上下文填到 20%、55%、88%，最后是正在压缩上下文"></p>

## 流畅的动画，清晰的提醒

任务做完或需要你处理时，菜单栏下方会顺滑地弹出提醒，点一下直接回到那段对话。

<p><img src="docs/assets/readme-alert.zh-CN.png" width="100%" alt="菜单栏下方弹出的提醒：Claude 任务“重构登录流程”待你审批，旁边是模型、速度和用时，Pacer 的任务图标变成琥珀色"></p>

## 不用再反复切换窗口

所有 Agent 的任务都在一个列表里，不管跑在本机、SSH 主机、WSL 还是云端。点一下任务，直接跳回它所在的窗口。

<p><img src="docs/assets/readme-switch.zh-CN.png" width="100%" alt="在 Pacer 的列表里点一下 Claude 任务，它的对话窗口就来到最前面"></p>

## 用量按天、模型和项目汇总

每个任务的用时、Token 和速度都会记下来，在统计页里汇总。安装 Pacer 之前的记录也能导入。全部只存在你的电脑上。

<p><img src="docs/assets/readme-stats.zh-CN.png" width="100%" alt="Pacer 的统计页（示例数据）：最近 7 天的 Token、API 价值、占用额度、任务时间和缓存命中，以及 Codex、Claude 和 Antigravity 每天 API 价值的柱状图"></p>

## 每个模型的速度，放在一起比

每个模型每天有多快、比上周快了还是慢了，都看得到，也能按时段看一天里什么时候最快。快速模式单独统计，首个 Token 的等待时间也另外列出。

<p><img src="docs/assets/readme-speed.zh-CN.png" width="100%" alt="模型与速度（用量为示例数据，速度取自真实使用）：Astra 6.3 最近 7 天每天的速度中位数和大多数请求的范围，下面的表格比较 Astra 6.3、快速模式的 Astra 6.3、Opus、Gemini、Sonnet 和 Haiku 的 Token、API 价值、速度和首个 Token 用时"></p>

## 点开任务，看清每一步

一条时间线上有模型什么时候在回复、命令跑了多久、当时的速度，以及上下文怎么涨起来、什么时候自动压缩。点其中任意一次请求，就能看到它的用时、Token 和缓存命中。

<p><img src="docs/assets/readme-task.zh-CN.png" width="100%" alt="一个 Codex 任务的详情页（示例数据）：上方是用时、Token、API 价值、占用额度、速度和缓存命中，下方时间线依次是你的消息、模型、工具、速度、上下文和输出，上下文图上标出两次自动压缩，最下面是选中的第 20 次请求"></p>

## 一年里每天的活跃情况

颜色越亮，那天的任务跑得越久。点一天，就能看到当天做了哪些任务。

<p><img src="docs/assets/readme-activity.zh-CN.png" width="100%" alt="活跃日历（示例数据）：从 2 月到 12 月每天一格，任务时间越长颜色越亮"></p>

## 每周额度相当于多少用量

Codex、Claude 和 Antigravity 只告诉你用了百分之几。Pacer 按你的实际用量，估算每周上限值多少 API 价值，换成最新的几个模型各是多少 Token。

<p><img src="docs/assets/readme-limit.zh-CN.png" width="100%" alt="Claude 每周上限的估算（示例数据）：左边是每 1% 额度对应的 API 价值，右边是每周约 99 美元，以及折算成 Fable 5.2、Opus 5.6 和 Sonnet 5.6 的 Token 数"></p>

## 每个任务用了多少，一页看清

概览页列出正在进行的任务：正在做什么，这一轮用了多少 Token、相当于多少 API 价值、占了多少额度。子代理和 Codex 协作排在所属任务下面。

<p><img src="docs/assets/readme-overview.zh-CN.png" width="100%" alt="Pacer 的概览页（示例数据）：最上面是今天的 Token、API 价值、占用额度、任务时间和缓存命中，下面两个正在进行的任务各有用时、Token、API 价值、占用额度、速度和模型；一个待你审批，另一个下面有两次 Codex 协作"></p>

## 额度还剩多少，用得快不快

每家额度一个圆环：上半圈是 5 小时额度，下半圈是一周额度。白色刻度标出匀速的位置，用得太快提前就知道。DeepSeek 余额、WorkBuddy 积分和 Antigravity 额度也在这里。

<p><img src="docs/assets/readme-quota.zh-CN.png" width="100%" alt="菜单栏下方的 Codex、Claude 和 Antigravity 额度：每个圆环同时显示 5 小时和一周额度及配速刻度，Codex 下方显示重置券"></p>

## 子代理也能清晰地展示进度

Claude Code、Codex 和 Antigravity 的子代理排在所属任务下面，各自有进度圆环和上下文。

<p><img src="docs/assets/readme-subagents.zh-CN.png" width="100%" alt="一个 Claude 任务下面是它的两个子代理，各自有进度圆环和速度"></p>

<a id="collab"></a>

## Claude 调用 Codex（Beta）

在“设置 → 协作”里打开“Claude 调用 Codex”，然后直接跟 Claude 说，比如“让 Codex 审一下这次改动”。每次 Codex 运行都显示在发起它的 Claude 任务下面，有自己的进度、速度和模型。

<p><img src="docs/assets/readme-collab.zh-CN.png" width="100%" alt="一个 Claude 任务下面挂着两次 Codex 运行，一次审查、一次任务，各自有进度圆环、速度和模型"></p>

## 放在哪、长什么样，随你

菜单栏里可以多图标并排、在环内显示百分比，或者只留一个图标。

<p><img src="docs/assets/readme-layouts.zh-CN.png" width="100%" alt="菜单栏的三种显示方式：任务、额度、速度分开显示；环内显示平均百分比加速度；单图标"></p>

更喜欢刘海？把 Pacer 变成屏幕顶部的灵动岛，没有任务时还能自动藏起来。

<p><img src="docs/assets/readme-island.zh-CN.png" width="100%" alt="围在刘海两侧的 Pacer 灵动岛：左边是任务数和速度，右边是 Codex 额度"></p>

也可以拖到屏幕任意位置，靠近侧边或底部会自动吸附。Windows 上可以放进任务栏。纯黑、石墨或液态玻璃，四种大小随你选。

<p><img src="docs/assets/readme-forms.zh-CN.png" width="100%" alt="折叠栏的三种摆法：浮在窗口上、吸附在屏幕侧边、吸附在屏幕底部"></p>

<a id="supported-agents"></a>

## 支持的工具

每家都有进度圆环、提醒、速度和模型。

| | 任务来源 | 用量 |
| --- | --- | --- |
| **Codex** | 应用、CLI、SSH、WSL¹、Dot 任务 | 5 小时和每周额度、配速、预测、重置券 |
| **Claude Code** | 应用、CLI、SSH、WSL¹、云端项目 | 5 小时和每周额度、配速、预测 |
| **DeepSeek Harness** | 应用、CLI | 余额、今天每小时的花费、预算、每轮估算花费 |
| **WorkBuddy** | WorkBuddy 和 WorkBuddy AI | 本月积分、额外积分、到期提醒、每轮积分 |
| **Antigravity** | 应用、CLI、SSH | 按模型组显示短期和每周额度 |
| **OpenCode** | 本地 OpenCode V2 任务和子代理 | Go 套餐的 5 小时和每周额度 |

<sub>¹ Windows 上。</sub>

**更多工具正在适配中。** 想先用上哪一个？[告诉我们](https://github.com/RyanZhangNTU/codex-pacer/issues/new?template=feature_request.yml)。

<a id="install"></a>

## 安装

<table>
<tr>
<td width="50%" valign="top">

<a href="https://github.com/RyanZhangNTU/codex-pacer/releases/latest"><img src="docs/assets/download-mac.zh-CN.png" height="48" alt="免费下载 macOS 版"></a>

打开 DMG，把 **Codex Pacer** 拖入“应用程序”。

<sub>macOS 14 及以上，Apple 芯片或 Intel。已通过 Apple 公证。</sub>

</td>
<td width="50%" valign="top">

<a href="https://github.com/RyanZhangNTU/codex-pacer/releases/latest"><img src="docs/assets/download-windows.zh-CN.png" height="48" alt="免费下载 Windows 版"></a>

运行 `x64` 安装包，ARM 电脑用 `arm64`。无需管理员权限。

<sub>Windows 10 2004 及以上，x64 或 ARM64。</sub>

</td>
</tr>
</table>

> [!NOTE]
> Windows 安装包暂未做代码签名。如果出现 SmartScreen 提示，点**更多信息 → 仍要运行**。

首次打开时，简短的引导会帮你选择摆放方式和要追踪的工具，之后 Pacer 会自动更新。需要已安装并登录 Codex、Claude Code、DeepSeek Harness、WorkBuddy 或 Antigravity 中的至少一个。液态玻璃需要 macOS 26 或 Windows 11 22H2。

<a id="community"></a>

## 交流群

<table>
<tr>
<td width="200" align="center">
<img src="native/Sources/PacerCore/Resources/support-qq-group.png" width="180" alt="QQ 群二维码">
</td>
<td valign="middle">

**QQ 群：[1131553244](https://qm.qq.com/q/5AieQJsCWY)**

用 QQ 扫码，或搜索群号加入。使用问题、新功能想法都可以在群里聊。

问题和建议也欢迎在 [Issues](https://github.com/RyanZhangNTU/codex-pacer/issues/new/choose) 中反馈。

</td>
</tr>
</table>

## 隐私

- **没有账号，不做统计上报。** Pacer 读取代理本来就会写下的日志，只保留界面上要显示的内容：任务标题、阶段、时间、模型和 token 数，从不保存你的提示词或回复。历史记录只存在你的电脑上，随时可以清除。
- **登录只在 Pacer 里。** Claude、DeepSeek 和 WorkBuddy 在 Pacer 自己的窗口里登录。Pacer 不读取其他应用的密码或浏览器 Cookie。
- **不留痕迹。** Pacer 添加到代理设置里的内容，关闭对应功能时会一并移除。共享屏幕时，“隐藏项目名称”会把任务标题从屏幕上隐去。

## 参与贡献

想从源码构建或提交 PR，请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。安全问题请按 [SECURITY.md](SECURITY.md) 私下报告。

<div align="center">
<br>

<sub>[MIT](LICENSE)。Codex Pacer 是独立项目，与 OpenAI、Anthropic、DeepSeek 和腾讯无关。<br>Codex、Claude、DeepSeek 和 WorkBuddy 是其各自所有者的商标。Codex Pacer 包含 [Zstandard](https://github.com/facebook/zstd) 的解压部分（BSD 许可）。</sub>

<sub>[回到顶部 ↑](#readme-top)</sub>

</div>
