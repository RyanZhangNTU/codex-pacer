<a id="readme-top"></a>

<div align="center">

<p>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme-title-dark.png">
  <img src="docs/assets/readme-title-light.png" width="451" alt="Codex Pacer">
</picture>
</p>

<h3>The perfect companion for AI coding.</h3>

No more staring at “Thinking…” or switching windows to see how far it's got.<br>
Pacer keeps an eye on every task for you, so you stay focused and get more done.

<p>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/readme-agents-dark.png">
  <img src="docs/assets/readme-agents-light.png" width="958" alt="Works with Codex, Claude Code, DeepSeek Harness, WorkBuddy and Antigravity, with more agents coming">
</picture>
</p>

<a href="https://github.com/RyanZhangNTU/codex-pacer/releases/latest"><img src="docs/assets/download-mac.png" height="56" alt="Download for macOS"></a>
&nbsp;
<a href="https://github.com/RyanZhangNTU/codex-pacer/releases/latest"><img src="docs/assets/download-windows.png" height="56" alt="Download for Windows"></a>

[![Latest release](https://raw.githubusercontent.com/RyanZhangNTU/codex-pacer/badges/release.svg)](https://github.com/RyanZhangNTU/codex-pacer/releases/latest)
[![Downloads](https://raw.githubusercontent.com/RyanZhangNTU/codex-pacer/badges/downloads.svg)](https://github.com/RyanZhangNTU/codex-pacer/releases)
![macOS 14 or later](docs/assets/badge-macos.svg)
![Windows 10 or later](docs/assets/badge-windows.svg)
[![MIT License](docs/assets/badge-license.svg)](LICENSE)

[Features](#features) · [Supported agents](#supported-agents) · [Install](#install) · [User Guide](docs/guide.md) · [Community](#community) · [简体中文](README.zh-CN.md)

<p><img src="docs/assets/readme-hero.png" width="100%" alt="Codex Pacer in the Mac menu bar with sample data: the task count and total speed beside the system icons, and the task list open below with running tasks from Antigravity, Claude Code and Codex on an SSH host, each with a progress ring, speed and model, and a finished DeepSeek task"></p>

</div>

<a id="features"></a>

## Stop staring at “Thinking…”

Where your agent only says *Thinking…*, Pacer tells you it's **78% done**, updated live.

<p><img src="docs/assets/readme-progress.png" width="100%" alt="Pacer's task icon through one task: 12% while thinking, 45% while running a tool, 78% while writing a reply and a check at 100%; with three tasks it shows 3 and their average progress"></p>

- **The ring is the progress.** Your agent reports how much of your request is done, and the ring fills toward 100%. One glance tells you whether to wait or go do something else.
- **The icon is the step.** Thinking, running a tool or writing a reply.
- **A check when it's done,** amber when it needs you.
- **Several tasks?** The number is how many are running, and the ring is their average progress.

**See the context fill up.** The circle inside each task's icon fills as the conversation uses its context, and shows when the agent compacts it.

<p><img src="docs/assets/readme-context.png" width="100%" alt="A task icon whose inner circle is 20%, 55% and 88% full as the conversation uses its context, then compacting"></p>

## Smooth animations, clear alerts

When a task finishes or needs you, an alert glides in under the menu bar. Click it to go straight back to that conversation.

<p><img src="docs/assets/readme-alert.png" width="100%" alt="An alert under the menu bar: the Claude task “Refactor the sign-in flow” needs approval, with its model, speed and time, and Pacer's task icon turned amber"></p>

## No more switching windows

Every agent's tasks share one list, whether they run on this computer, an SSH host, WSL or the cloud. Click one to jump straight back to its window.

<p><img src="docs/assets/readme-switch.png" width="100%" alt="Clicking the Claude task in Pacer's list brings its conversation window to the front"></p>

## Your usage by day, model and project

Pacer keeps each task's time, tokens and speed, and **Stats** sums them up. You can import work from before you installed Pacer. Everything stays on your computer.

<p><img src="docs/assets/readme-stats.png" width="100%" alt="Pacer's Stats page with sample data: tokens, API value, quota used, task time and cache hit rate for the last 7 days, and a bar chart of API value per day for Codex, Claude and Antigravity"></p>

## Compare how fast each model is

See each model's speed day by day, whether it got faster or slower than last week, and which hours are fastest. Fast mode has its own numbers, and so does the wait for the first token.

<p><img src="docs/assets/readme-speed.png" width="100%" alt="Models and speed, with sample usage and speeds measured in real work: Astra 6.3's median speed and the range of most requests on each of the last 7 days, above a table comparing tokens, API value, speed and time to first token for Astra 6.3, Astra 6.3 in Fast mode, Opus, Gemini, Sonnet and Haiku"></p>

## Open a task to see every step

One timeline shows when the model was replying, how long each command ran, how fast it went, and how the context filled up and was compacted. Click any request for its time, tokens and cache hit rate.

<p><img src="docs/assets/readme-task.png" width="100%" alt="A Codex task's page with sample data: its time, tokens, API value, quota used, speed and cache hit rate, then a timeline of your messages, the model, tools, speed, context and output, with two automatic compactions marked on the context chart and request 20 selected below"></p>

## Your activity over the year

The brighter the day, the longer your tasks ran. Click a day to see what you worked on.

<p><img src="docs/assets/readme-activity.png" width="100%" alt="The activity calendar with sample data: one square per day from February to December, brighter with more task time"></p>

## What your weekly limit is worth

Codex, Claude and Antigravity only show you a percentage. From your own usage, Pacer estimates what the whole week is worth in API value, and how many tokens of the newest models that is.

<p><img src="docs/assets/readme-limit.png" width="100%" alt="An estimate of Claude's weekly limit with sample data: the API value of each 1% of quota on the left, and on the right about $99 per week with the matching tokens for Fable 5.2, Opus 5.6 and Sonnet 5.6"></p>

## See what each task uses

**Overview** lists every running task: what it's doing, and the tokens, API value and quota it has used this turn. Subagents and Codex runs sit below their task.

<p><img src="docs/assets/readme-overview.png" width="100%" alt="Pacer's Overview with sample data: today's tokens, API value, quota used, task time and cache hits, then two running tasks with their time, tokens, API value, quota used, speed and model; one waits for approval, the other has two Codex runs below it"></p>

## How much is left, and how fast it's going

Each quota is one ring: the 5-hour window on top, the week below. A tick marks an even pace, so you know early when you're using it too fast. DeepSeek balance, WorkBuddy credits and Antigravity quota are here too.

<p><img src="docs/assets/readme-quota.png" width="100%" alt="Codex, Claude and Antigravity quota under the menu bar: each ring shows the 5-hour and weekly windows with a pace tick, and Codex shows its banked resets"></p>

## Subagents show their progress too

Subagents from Claude Code, Codex and Antigravity sit under their task, each with its own progress ring and context.

<p><img src="docs/assets/readme-subagents.png" width="100%" alt="A Claude task with its two subagents under it, each with its own progress ring and speed"></p>

<a id="collab"></a>

## Claude calls Codex (Beta)

Turn on **Claude calls Codex** in **Settings → Collaboration**, then just ask Claude, for example "have Codex review this change". Each Codex run shows under the Claude task that started it, with its own progress, speed and model.

<p><img src="docs/assets/readme-collab.png" width="100%" alt="A Claude task with two Codex runs under it, a review and a task, each with its own progress ring, speed and model"></p>

## Put it anywhere, make it yours

Show separate icons in the menu bar, the percent inside the ring, or just one icon.

<p><img src="docs/assets/readme-layouts.png" width="100%" alt="Three menu bar layouts: separate icons for tasks, quota and speed; the average percent inside the ring with the speed; and one icon"></p>

Prefer the notch? Make Pacer an island at the top of the screen. It can tuck away while nothing runs.

<p><img src="docs/assets/readme-island.png" width="100%" alt="Pacer as an island around the notch: the task count and speed on the left, Codex quota on the right"></p>

Or drag it anywhere, and it snaps to the side or the bottom of the screen. On Windows, keep it in the taskbar. Choose black, graphite or Liquid Glass, and one of four sizes.

<p><img src="docs/assets/readme-forms.png" width="100%" alt="The collapsed bar floating over a window, snapped to the side of the screen, and snapped to the bottom"></p>

<a id="supported-agents"></a>

## Supported agents

All of them get the progress ring, alerts, speed and model.

| | Follows tasks in | Usage |
| --- | --- | --- |
| **Codex** | App, CLI, SSH, WSL¹, Dot tasks | 5-hour and weekly quota, pace, forecast, banked resets |
| **Claude Code** | App, CLI, SSH, WSL¹, cloud Projects | 5-hour and weekly quota, pace, forecast |
| **DeepSeek Harness** | App, CLI | Balance, today's spend by the hour, budgets, estimated cost of each turn |
| **WorkBuddy** | WorkBuddy and WorkBuddy AI | Monthly and extra credits, expiry reminders, credits of each turn |
| **Antigravity** | App, CLI, SSH | Short-term and weekly quota by model group |
| **OpenCode** | Local OpenCode V2 tasks and subagents | Go plan 5-hour and weekly quota |

<sub>¹ On Windows.</sub>

**More agents are on the way.** Want one sooner? [Tell us](https://github.com/RyanZhangNTU/codex-pacer/issues/new?template=feature_request.yml).

<a id="install"></a>

## Install

<table>
<tr>
<td width="50%" valign="top">

<a href="https://github.com/RyanZhangNTU/codex-pacer/releases/latest"><img src="docs/assets/download-mac.png" height="48" alt="Download for macOS"></a>

Open the DMG and drag **Codex Pacer** into **Applications**.

<sub>macOS 14 or later, Apple silicon or Intel. Notarized by Apple.</sub>

</td>
<td width="50%" valign="top">

<a href="https://github.com/RyanZhangNTU/codex-pacer/releases/latest"><img src="docs/assets/download-windows.png" height="48" alt="Download for Windows"></a>

Run the `x64` installer, or `arm64` on an ARM PC. No administrator rights needed.

<sub>Windows 10 version 2004 or later, x64 or ARM64.</sub>

</td>
</tr>
</table>

> [!NOTE]
> The Windows installer isn't code signed yet. If SmartScreen appears, choose **More info → Run anyway**.

On first launch, a short guide helps you pick a layout and the agents to follow. Pacer then keeps itself up to date. You need at least one of Codex, Claude Code, DeepSeek Harness, WorkBuddy or Antigravity, installed and signed in. Liquid Glass needs macOS 26 or Windows 11 22H2.

<a id="community"></a>

## Community

- **Bugs and ideas:** [open an issue](https://github.com/RyanZhangNTU/codex-pacer/issues/new/choose).
- **QQ group (Chinese):** [1131553244](https://qm.qq.com/q/5AieQJsCWY)

## Privacy

- **No account, no analytics.** Pacer reads the logs your agents already write and keeps only what it shows you: task titles, stages, timing, models and token counts. It never keeps your prompts or replies. The history stays on your computer, and you can clear it at any time.
- **Your sign-ins stay in Pacer.** Claude, DeepSeek and WorkBuddy sign in inside Pacer's own window. Pacer never reads other apps' passwords or browser cookies.
- **Nothing left behind.** Anything Pacer adds to your agents' settings is removed when you turn that feature off. **Hide Project Names** keeps task titles off screen when you share it.

## Contributing

To build from source or send a pull request, start with [CONTRIBUTING.md](CONTRIBUTING.md). Report security issues privately as described in [SECURITY.md](SECURITY.md).

<div align="center">
<br>

<sub>[MIT](LICENSE). Codex Pacer is an independent project and is not affiliated with OpenAI, Anthropic, DeepSeek or Tencent.<br>Codex, Claude, DeepSeek and WorkBuddy are trademarks of their respective owners. Codex Pacer includes the decompression part of [Zstandard](https://github.com/facebook/zstd) (BSD license).</sub>

<sub>[Back to top ↑](#readme-top)</sub>

</div>
