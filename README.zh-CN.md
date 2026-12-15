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

<p><img src="docs/assets/readme-hero.zh-CN.png" width="100%" alt="Codex Pacer（演示数据）：Antigravity、Codex 和 Claude Code 的任务，图标外各有一圈进度圆环，旁边是速度和模型；Claude 任务下方列出它的两个子代理"></p>

</div>

> [!TIP]
> **4.11 新功能** · 把 Pacer 收进 **Mac 菜单栏**或 **Windows 任务栏**，点一下图标就能看任务和额度。[自定义显示内容](#放在哪长什么样随你)

## 为什么用 Pacer

| 以前 | 现在 |
| --- | --- |
| 盯着“Thinking…”，猜它还要多久 | 圆环走到 56%，先去忙别的 |
| 切回去才发现，它等你批准等了十分钟 | 灵动岛变成琥珀色，点一下就回去 |
| 额度用光了才知道 | 用得太快，提前就知道 |

<a id="features"></a>

## 不用再守着终端

Codex、Claude Code、DeepSeek Harness、WorkBuddy 和 Antigravity 会报告你的请求完成了多少，显示为任务图标外的一圈圆环；折叠栏还能显示平均进度。图标里的圆会随着对话用掉的上下文越填越满。

在展开面板的双行任务列表里，Codex、Claude Code 和 Antigravity 子代理各自显示进度环和上下文水位。

<img src="docs/assets/readme-rings.zh-CN.png" width="100%" alt="任务的五种状态：刚开始时是绕圈的彗星，进行中是一段圆弧，等后台时是月亮，需要你时是琥珀色的手，做完了是对勾">

## 该你出手时，它会举手

任务等你批准或回复时，灵动岛变成琥珀色，这个任务排到最前。做完的任务会一直留着，直到你看过。点一下任务，就回到它所在应用里的对话。

灵动岛收起时可以藏进 Mac 的刘海，或在其他屏幕上只留一条细线，任务结束或需要你批准、回复时会短暂弹出提醒。

<img src="docs/assets/readme-attention.zh-CN.png" width="100%" alt="展开的灵动岛：最上面是等待审批的任务，显示为琥珀色，下面是两个正在运行的任务">

<a id="supported-agents"></a>

## 几个 AI 一起跑，也不乱

本机、SSH 主机、WSL 和 Claude 云端项目里的任务都在一个列表里，各自显示阶段、模型、速度和本轮用时，子代理显示在所属任务下方。

<table>
<thead>
<tr>
<th></th>
<th><img src="native/Sources/PacerCore/Resources/provider-codex.png" width="32" alt=""><br>Codex</th>
<th><img src="native/Sources/PacerCore/Resources/provider-claude.png" width="32" alt=""><br>Claude&nbsp;Code</th>
<th><img src="native/Sources/PacerCore/Resources/provider-deepseek.png" width="32" alt=""><br>DeepSeek&nbsp;Harness</th>
<th><img src="native/Sources/PacerCore/Resources/provider-workbuddy.png" width="32" alt=""><br>WorkBuddy</th>
<th><img src="native/Sources/PacerCore/Resources/provider-antigravity.png" width="32" alt=""><br>Antigravity</th>
</tr>
</thead>
<tbody>
<tr><td nowrap><b>进度圆环</b></td><td align="center">✅</td><td align="center">✅</td><td align="center">✅</td><td align="center">✅</td><td align="center">✅</td></tr>
<tr><td nowrap><b>需要你时提醒</b></td><td align="center">✅</td><td align="center">✅</td><td align="center">✅</td><td align="center">✅</td><td align="center">✅</td></tr>
<tr><td nowrap><b>速度与模型</b></td><td align="center">✅</td><td align="center">✅</td><td align="center">✅</td><td align="center">✅</td><td align="center">✅</td></tr>
<tr><td nowrap><b>点一下就回去</b></td><td align="center">✅</td><td align="center">✅</td><td align="center">✅</td><td align="center">✅</td><td align="center">打开应用或终端</td></tr>
<tr><td nowrap><b>用量</b></td><td align="center">5 小时和每周额度、配速、预测、重置券</td><td align="center">5 小时和每周额度、配速、预测</td><td align="center">余额、今天每小时的花费、预算</td><td align="center">本月积分、额外积分、到期提醒</td><td align="center">按模型组显示短期和每周额度</td></tr>
<tr><td nowrap><b>每轮花费</b></td><td align="center">—</td><td align="center">—</td><td align="center">估算金额</td><td align="center">积分</td><td align="center">—</td></tr>
<tr><td nowrap><b>任务来源</b></td><td align="center">应用、CLI、SSH、WSL¹、Dot 任务</td><td align="center">应用、CLI、SSH、WSL¹、云端项目</td><td align="center">应用、CLI</td><td align="center">WorkBuddy 和 WorkBuddy AI</td><td align="center">应用、CLI、SSH</td></tr>
<tr><td nowrap><b>协作</b></td><td align="center">被 Claude 调用</td><td align="center">调用 Codex</td><td align="center">—</td><td align="center">—</td><td align="center">—</td></tr>
</tbody>
</table>

<sub>¹ Windows 上。</sub>

**更多工具正在适配中。** 想先用上哪一个？[告诉我们](https://github.com/RyanZhangNTU/codex-pacer/issues/new?template=feature_request.yml)。

<details>
<summary><b>各家第一次怎么设置</b></summary>
<br>

第一次打开 Pacer 时，欢迎引导会带你完成这些。

| | 只需一次 |
| --- | --- |
| **Codex** | 在 Codex 里允许 Pacer 的 hooks。额度不需要额外设置。 |
| **Claude Code** | 把正在运行的会话重启一次。在 Pacer 窗口里登录 Claude 才能看额度。 |
| **DeepSeek Harness** | 在 Pacer 窗口里登录 DeepSeek 开放平台，或填入 API key，才能看余额。 |
| **WorkBuddy** | 在 WorkBuddy 里信任 Pacer 的进度工具，Pacer 会一步步告诉你点哪里。登录后能看积分。 |
| **Antigravity** | 在 Antigravity 中允许 Pacer 的进度工具，即可显示任务进度。 |
| **SSH 主机** | 能免密码连接，且主机上装有 Python 3。 |

</details>

## 额度还剩多少，用得快不快

Codex 和 Claude 一个圆环同时看 5 小时和每周额度，刻度告诉你比匀速快还是慢，还会预计重置时剩多少。DeepSeek 显示余额和今天每小时的花费，也能设预算。WorkBuddy 显示本月积分，以及额外积分什么时候到期。Antigravity 按模型组显示短期和每周额度。

<img src="docs/assets/readme-quota.zh-CN.png" width="100%" alt="Codex、Claude 和 Antigravity 的额度并排显示：每个圆环同时显示 5 小时和每周额度及配速刻度，Codex 下方显示重置券">

<a id="collab"></a>

## Claude 调用 Codex（Beta）

在“设置 → 协作”里打开“Claude 调用 Codex”，然后直接跟 Claude 说，比如“让 Codex 审一下这次改动”。每次 Codex 运行都显示在发起它的 Claude 任务下面，有自己的进度、速度和模型，悬停就能停止。

<img src="docs/assets/readme-collab.zh-CN.png" width="100%" alt="一个 Claude 任务下面挂着两次 Codex 运行，各自有进度圆环、速度和模型">

## 放在哪、长什么样，随你

可以作为灵动岛留在屏幕顶部中央，也可以拖到任意位置，靠近边缘会自动吸附。悬停或点击都能展开。纯黑、石墨或液态玻璃，四种大小，折叠栏显示什么也由你定。每块屏幕单独记住位置。

新安装的 Pacer 在 Mac 上默认收进“菜单栏”，在 Windows 上默认选中“自由拖动”。想把灵动岛收起来，可以打开“设置 → 位置与展开”，在 Mac 上选“菜单栏”，在 Windows 上选“任务栏”。点任一 Pacer 图标打开面板，右键点击可以刷新或打开设置。

默认使用“多图标”，任务和额度并排显示。在“设置 → 布局”里打开“菜单栏”或“任务栏”，可以自定义显示内容，也可以换成“单图标”节省空间，有任务时看进度，空闲时看额度。

<img src="docs/assets/readme-forms.zh-CN.png" width="100%" alt="折叠栏的三种摆法：浮在窗口上、吸附在屏幕侧边、吸附在屏幕底部">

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

- **没有账号，不做统计上报。** Pacer 读取代理本来就会写下的日志，只保留灵动岛要显示的内容：任务标题、阶段、时间和 token 数，从不保存你的提示词或回复。
- **登录只在 Pacer 里。** Claude、DeepSeek 和 WorkBuddy 在 Pacer 自己的窗口里登录。Pacer 不读取其他应用的密码或浏览器 Cookie。
- **不留痕迹。** Pacer 添加到代理设置里的内容，关闭对应功能时会一并移除。共享屏幕时，“隐藏项目名称”会把任务标题从屏幕上隐去。

## Star 趋势

<div align="center">
<a href="https://star-history.com/#RyanZhangNTU/codex-pacer&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=RyanZhangNTU/codex-pacer&type=Date&theme=dark">
    <img alt="Codex Pacer 的 Star 趋势" src="https://api.star-history.com/svg?repos=RyanZhangNTU/codex-pacer&type=Date" width="720">
  </picture>
</a>
</div>

## 参与贡献

想从源码构建或提交 PR，请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md)。安全问题请按 [SECURITY.md](SECURITY.md) 私下报告。

<div align="center">
<br>

<sub>[MIT](LICENSE)。Codex Pacer 是独立项目，与 OpenAI、Anthropic、DeepSeek 和腾讯无关。<br>Codex、Claude、DeepSeek 和 WorkBuddy 是其各自所有者的商标。Codex Pacer 包含 [Zstandard](https://github.com/facebook/zstd) 的解压部分（BSD 许可）。</sub>

<sub>[回到顶部 ↑](#readme-top)</sub>

</div>
