# Codex Pacer User Guide

[简体中文](guide.zh-CN.md) · [README](../README.md)

- [Getting started](#getting-started)
- [The collapsed bar](#the-collapsed-bar)
  - [Menu bar and taskbar](#menu-bar-and-taskbar)
- [The expanded island](#the-expanded-island)
- [Progress rings](#progress-rings)
- [Quota and balance](#quota-and-balance)
- [History](#history)
- [Services](#services)
- [The main window](#the-main-window)
- [Privacy](#privacy)
- [Troubleshooting](#troubleshooting)
- [Uninstall](#uninstall)

## Getting started

New Mac installs start in **Menu Bar**. Click a Pacer icon in the menu bar to see tasks and quota. New Windows installs start in **Free Move**. Drag the island where you want it. Updates keep your display mode.

The first time you open Codex Pacer, a short guide walks you through these choices.

1. What the collapsed bar shows, and that you can change its look, place and contents.
2. How to read a task: its progress ring, context usage, status, speed, time, model and effort.
3. Choose **Island** at the top center, **Free Move** to drag it anywhere, **Menu Bar** on Mac, or **Taskbar** on Windows. Set up pop-up alerts and, for an island, when it hides and how it opens.
4. Which services to follow: Codex, Claude, DeepSeek, Antigravity and WorkBuddy (and WorkBuddy AI, the international version, if you have it). Pacer turns on the ones it finds on this computer; the others wait under **more not found on this computer**.
5. Allowing Pacer in Codex (when Codex is on), progress rings, notifications, opening at login, and a shortcut to customize the collapsed bar.

You can open the guide again from **Help & Updates**. After each update, a short **What's New** note shows the highlights once.

Three services need a sign-in for their numbers:

- **Claude quota:** click **Sign in to Claude** and sign in to claude.ai in Pacer's own window.
- **DeepSeek balance:** sign in to the DeepSeek platform in Pacer's window, or paste an API key if DeepSeek Harness uses one.
- **WorkBuddy credits:** click **Sign In** on the WorkBuddy page and sign in with the account you use in WorkBuddy. WorkBuddy AI has its own page and account.

Codex quota needs nothing extra.

## The collapsed bar

![The collapsed bar around the camera: the task badge and output speed on the left, quota rings and a value on the right](assets/collapsed-bar.png)

| Part | What it tells you |
| --- | --- |
| **Task badge** | How many tasks are running. Its ring shows their average progress, or which services are working. Amber means a task needs your reply or approval; a check means one just finished. |
| **Speed** | The combined output speed of your running tasks, in tokens per second. Shows `000` when no rate is available. |
| **Quota** | Quota left for Codex, Claude and Antigravity, your DeepSeek balance or budget, or your WorkBuddy credits. |
| **Warnings** | Appear only when something needs attention, such as low quota, low credits or a disconnected SSH host. |

**Hover** to expand the island, **move away** to collapse it. Click the top to keep it open, and press Esc to close it. Choose **On click** in **Position & Expand** to open the island with one click and close it with another.

With the island at the top center or moved against a screen edge, **Position & Expand → Hide when collapsed** lets it tuck into a Mac’s notch or shrink to a thin line along that edge. A moved island that floats away from the edges doesn’t hide. **When idle** keeps the bar visible while a task runs or a result is unread. **Always** hides it even while tasks run. In either mode, the full bar returns when a task needs your approval or reply and stays until you handle the last request. Rest the pointer on the line or notch for a moment to open the panel, or click it if you use **On click**.

Turn on **Alerts & Notifications → Pop-up alerts** for a brief alert when a task ends or needs your approval, reply or decision, including when Codex asks to use an app. It names the task and its app: beside a camera notch, the task appears to the left of the camera and its app to the right; on other displays, one line shows the app and then the task. The row below shows the status, model, thinking level, average speed and time when available. If the task needs you, the status tells you what it’s waiting for. A line below counts other tasks still waiting or unread. If you’ve moved the island, the alert appears where it is and grows away from the screen edge.

Alerts stay for about five seconds. Point at one to pause it, rest a moment to see the task in the panel, or click to open its conversation. Pacer can also play a sound when a task ends or needs you. It starts on for new installs; turn it on or off and pick a sound to preview in **Alerts & Notifications → Alert sound**. Pop-ups, sound and system notifications sit together at the top of that page, each with its own switch.

Open **Layout → Collapsed Bar**. Drag items on the live preview to reorder them or move them to the other side of the camera, and click one to see its options. In the list of items, the round button at the end of each one adds it to the bar or removes it. The badge's ring shows the average progress by default; it can also show the services that are running, or one segment per task.

Use the **+** on **Quota** to add one or more quota components. Each can track one service with a ring split between its 5-hour and 7-day quotas, or two services with a ring for each. Choose rings, a number, or both. The number shows quota left or pace for a period or a service, and can alternate between them. The pace tick and low-quota color settings apply to every quota component.

To move the island, choose **Free Move** in **Position & Expand**, then drag the bar by its status area. Release it near a screen edge and it snaps there. **Return to Top Center** puts it back. If you move it often, you can add this button to the expanded island's header. Open **Layout → Expanded Panel**, select **Buttons**, and turn on **Return to Top Center**. With several displays, each one remembers its own place.

Choose **Position & Expand → Display → Follow Pointer** to open alerts on the display with the pointer. The island also moves when you click or switch apps or Spaces on Mac, or switch windows on Windows. It waits while the panel or an alert is open and while you drag it.

### Menu bar and taskbar

In **Settings → Position & Expand**, choose **Menu Bar** on Mac or **Taskbar** on Windows. Click any Pacer icon to open the panel and click again to close it. Right-click for **Mark All as Read**, **Refresh** and **Settings**. To bring the island back, choose **Island** or **Free Move** in **Position & Expand**.

**Separate Icons** is the default. Choose what the icons show in **Settings → Layout**.

- On Mac, **Layout → Menu Bar** shows the task badge, quota, warnings and output speed. Drag components in the preview to reorder them. If the icons are hidden, reopen Pacer from Finder to get back to Settings.
- On Windows, **Layout → Taskbar** gives the task badge and each quota their own icon in the notification area. A dot on the first icon signals a warning. If Windows hides an icon, use Pacer’s shortcut to taskbar settings and turn on Codex Pacer under **Other system tray icons**.

To save space, choose **One Icon** on the same page. It shows task progress while tasks run and the first available quota when idle. A dot signals a warning. Switch back to **Separate Icons** to see the other components again.

## The expanded island

![The expanded island: three tasks with their progress rings, speed and model, above the quota rings](assets/hero.png)

All your tasks share one list. Tasks that need you come first, then running tasks, then finished ones. Each row shows the task's title and current step, where it runs if not on this computer, its output speed, how long the turn has taken, and the model.

- **Click a task** to open its conversation in the app that runs it.
- **A finished task** stays as a card until you open it, or until its retention time passes (30 minutes by default). Change **Keep ended tasks** in **Alerts & Notifications**. **Mark All as Read** clears every finished card at once.
- **A task whose status is unconfirmed** (Pacer lost track of it, for example because the app running it quit or crashed) clears the same way: open it, or use **Mark All as Read**. It comes back if the task starts working again.
- **Each subagent has a dot.** The provider’s color means running, the attention color means it’s waiting for you, red means it failed, and grey means it ended. A one-line task shows up to five dots and a two-line task shows eight. While the task works, the two-line view lists up to three subagents, showing active ones first and then the most recently ended. The rest share a summary line. Only working subagents contribute to the task’s speed.
- Claude subagents show their description, with a tag for a specialized agent’s type. Codex subagents show their task name as a tag, as Codex lists them, followed by what they are doing now; a role other than the default adds a second tag. Each line shows live speed, time, and the model with its reasoning level when available. Once it ends, the outcome replaces the speed. Codex for Claude runs carry a task, review or resume tag. On Mac, the panel widens first. If space is still tight, the title shortens, then the model and time drop away in that order. The speed stays visible.
- **App buttons** in the header open Codex, Claude, DeepSeek Harness, WorkBuddy or Antigravity directly. Buttons you take out of the header wait in the **⋯** menu, beside **Refresh** and **Quit**.
- With more tasks than fit on a page (three by default), use the arrows to page through them.

### Arranging the panel

The panel is a column of blocks: the task list, a quota block for each service, DeepSeek's balance, where today's DeepSeek spend went, its last 7 days, and WorkBuddy's credits. Open **Layout → Expanded Panel**. Drag a block in the outline to move it and click it to see its choices. In the list below, the round button at the end of each block adds it to the panel or removes it. Until you change anything, the panel follows the services you turn on. **Restore Automatic** goes back to that.

- **Task list:** 3 to 6 tasks per page, rows of two lines or one, and which details each row shows.
- **Quota:** each service can show both windows, only the week or only 5 hours. Quotas next to each other share a row; choose **One row each** to give every service its own row with its pace, reset and forecast beside it. The style and the pace tick are here too.
- **DeepSeek:** the budget or today's dial, the peak-price chip, how many tasks the spend bar names, whether spend from elsewhere shows, and the 7-day reference line.

## Progress rings

Codex, Claude Code, DeepSeek Harness, WorkBuddy and Antigravity each report how much of your request is done. Pacer draws it as a ring around the task's icon.

The more of its context a conversation uses, the fuller the circle inside the task's ring; an ended task keeps its last reading. For Claude Code, a full circle is the auto-compact window, which you can change with `/autocompact`. While the agent compacts the conversation, the task shows “Compacting context”. To turn off **Context usage**, open **Layout → Expanded Panel** and select **Task List**.

Codex, Claude Code and Antigravity subagents show their own progress ring and context level in the expanded two-line task list.

| You see | It means |
| --- | --- |
| A comet circling | The task is working and hasn't sent an estimate yet. |
| An arc with light running along it | The latest estimate, while the task works. |
| A breathing ring with a moon | The task is waiting for background work and will continue. |
| An amber disc | The task needs your reply or approval. |
| A full ring and a check | The request is done. |

Estimates are the agent's own guess, so a ring can move back. Rings are on by default; turn them off for each service with **Progress Ring** on its page in the main window. Start a new session after turning a ring on.

Open **Progress Ring** on Pacer’s Antigravity page. During setup, Settings shows the permission card to look for. On Windows, restart Antigravity so it loads the tool.

1. Click **Copy** beside the example in Settings or the floating guide. Open Antigravity, start a new conversation, and paste the prompt. It asks for today’s date and your computer’s name. If Pacer sees that the conversation missed its progress tool, its floating guide will ask you to start one more conversation and paste the same prompt.
2. When Antigravity asks **“Allow using this MCP tool?”** for Pacer’s progress tool, Pacer opens a floating guide. Click option 3, **“Yes, and always allow”**, then click **“Submit”** or press Enter. Antigravity asks before using an outside tool. With “Yes, allow this time” it asks again at the next report. With “Yes, and always allow in this conversation” it asks again in a new conversation. Only “Yes, and always allow” stops the questions.
3. Settings shows **Ready** as soon as Antigravity saves the grant. The ring fills as each task reports progress. Antigravity remembers your choice if you turn the ring or module off and back on.

Codex tasks on SSH hosts, and in WSL on Windows, report too: Pacer sets reporting up on each connected host that runs Codex, including hosts added directly in Codex Desktop. Tasks that were already running pick it up once Codex reconnects to the host.

Turn on **Dot Tasks** on the Codex page to see Dot Durable tasks. It is off by default because checking them uses more power; after an upgrade it stays on if Dot tasks already reported progress on this computer. Pacer labels Dot tasks assigned to this computer with `Dot`, even when their chats are closed. On Windows this works with the Microsoft Store version of Codex Desktop and its default profile. The Codex **Progress Ring** switch sets up percentage reporting. Restart Codex Desktop after turning the ring on so Dot tasks pick it up. Turning the ring off stops new reports right away. Pacer still shows whether the task is running or has finished.

## Quota and balance

**Codex and Claude.** Each service has one ring: the upper arc is the 5-hour quota and the lower arc the weekly quota, each with its percentage left and a reset countdown. A white tick marks how much of the time is left: if the arc reaches past the tick, you're ahead of an even pace. Values turn amber when they run low or fast. With only one service on, Pacer also shows its pace and a forecast for the reset.

**Codex banked resets.** A small capsule under the Codex quota shows your available banked resets and when the next one expires; click it to see every expiry in **Quota**. When a reset is about to expire, the collapsed bar warns you and a system notification follows; set how many days ahead on the **Alerts & Notifications** page (three days by default). To hide the capsule, select the Codex block in **Layout → Expanded Panel** and turn off **Banked resets**.

**DeepSeek.** DeepSeek uses a balance instead of quota. Its dial shows today on a 24-hour face, with what each hour cost and the peak hours, when prices double. The balance sits in the middle. Switch to **Budget** on the DeepSeek page to set daily and weekly budgets, which the dial then paces like quota. Budgets only remind you; Pacer never blocks a request. Each DeepSeek task also shows an estimated cost for its turn. If your account is billed in US dollars, all amounts are in dollars.

![DeepSeek alone: the day dial with the balance, beside today's spend, recent speed and where the money went, above the last 7 days](assets/deepseek.png)

Spend made elsewhere on your account, such as web searches or another device, is included in today's total and budgets.

**Antigravity.** Gemini has its own quota, and Claude and GPT share another pool. On the Antigravity settings page, choose which pool supplies the island’s short-term and weekly readings. An unused pool can show its full quota with no reset date. **Quota** shows both pools and plots weekly usage when a reset date is available. Pacer reads this quota from Antigravity while it runs. Once Antigravity is closed, Pacer keeps showing the last reading, which is marked as late like any other quota that stops updating. To keep quota updating after you close the last window, turn on **Keep in menu bar** in Antigravity. Open Settings with **⌘,** on Mac or **Ctrl+,** on Windows and choose **Application**. The default is on for Mac and off for Windows. When it’s off, Pacer shows these steps on the Antigravity settings page.

**WorkBuddy.** WorkBuddy uses account credits. Once you sign in, its ring shows what is left of this month's credits, which refresh every plan cycle. Above the figure, the ring counts down to the refresh, or shows extra credits about to expire. Rewards and top-ups never refresh, so the ring's gap shows them as an amount, such as **+1,300**. When you have none, it says **This month**. In **Layout → Expanded Panel**, you can set the number in the middle to this month's share, this month's credits or everything available. The bar shows everything available by default. Each WorkBuddy task shows the credits its turn used.

## History

**Tasks** starts with the last seven days. Choose the last 30 days or all saved records and page through older tasks. Sort by newest, highest API value, most tokens, longest or slowest, and filter by service, source, project, model or result. Search finds folders, models, source labels and titles you’ve already seen. Each task shows its time, tokens, **API value** (what the same usage would cost at API prices), **quota used** (its share of the weekly limit) and speed. Tasks still running sit in their own card at the top; open one to watch it work. Click a task to see its requests, tools and time to first token (TTFT). A task that used subagents lists each one with the same numbers; click one to see its own requests and tools. **Back** returns to your place. **Export CSV…** saves the selected range with your filters.

Every service is recorded the same way: Codex, Claude Code, Antigravity, WorkBuddy and DeepSeek. WorkBuddy tasks show the credits they used instead of a share of a quota. Pacer records tasks on SSH machines, tasks in WSL on Windows and Codex for Claude runs like other tasks, and shows the server and **Via Claude** next to them. Work done on a server while Pacer was disconnected is added once it reconnects. **Import** reads only this computer, without WSL.

**Stats** shows the last 7 days, a month or a year. Pick tokens, API value, quota, task time or cache hits to chart it by day or by hour, grouped by service, model, project or source, and compared with the same point of the previous period. Tokens and API value can also be split between main conversations and subagents. **Models and speed** charts one model at a time, with its typical speed each day and the range most requests fall in; click another model in the table to see its own. One bolt beside a model means Fast mode and two mean Ultrafast mode. Below are your projects, your active days and what the cache saved. Filter by service or project. Click a bar, a day, a project or the arrow beside a model to open those tasks in **Tasks**. Two tasks running for an hour count as two hours. Time spent waiting for your reply is excluded.

![Stats with sample data: totals for the last 7 days above a bar chart of API value per day for Codex, Claude and Antigravity](assets/readme-stats.png)

**Quota** shows one service at a time. For Antigravity, switch between Gemini and Claude and GPT, which have limits of their own. Check the current cycle, reset dates, usage over the last 24 hours, the last week's 5-hour windows, past cycles and the estimated weekly limit. When enough readings are available, the bars separate this computer’s usage from other devices. Click a 5-hour window to see its tasks. Past cycles show what their usage would cost at API prices and mark reset cards, early resets and plan changes; after a plan change, the average and the weekly limit start over. Select DeepSeek for its wallet or a credit-based service for its balance.

Each time quota rises, Pacer compares the rise with the tokens used on this computer. Other devices make that result come out low, so Pacer uses similar results near the high end. Until a week has enough results of its own, it uses the level of your recent weeks. The weekly limit is shown as what it would cost at API prices, with how many tokens it covers on the service's three newest models at your recent usage. A model with extra included usage, such as Astra 6.3 with three times the usage, counts for less against the limit. The chart shows every result, so you can spot unusual ones. While automatic update checks are on, Pacer keeps the model list and API prices current without an app update.

Recording starts once you install or update to 5.0.0. Tasks that ran on this computer while Pacer was closed are added when it starts again. Times, services, project folder names, models, usage, speed, costs, quota readings and tool names stay on this computer. For local tasks, History reads titles and commands from the original conversation only while you view them. **Hide Project Names** turns that lookup off. History stores no conversation text, titles or commands.

To bring in earlier records, check the size under **General → History** and click **Import**. You can stop and resume. Pacer imports records for enabled services only. These include local Claude Code conversations and subagents, Codex threads including archived ones, and dated requests from DeepSeek Harness. It also imports Antigravity conversations, including the CLI’s, and WorkBuddy tasks. Cloud tasks and Claude’s and Antigravity’s quota readings from earlier cycles are excluded. When timestamps are available, imported requests appear on the task timeline and in the speed charts. Speed counts a reply’s output tokens from sending the request to the end of the reply, including the wait for the first token. Time to first token is measured only while Pacer is running.

Under **General → History**, keep records for 30, 90 or 180 days, one year (the default) or two years. Older records expire automatically. **Clear…** removes all History records across services. Original conversations, current quota curves, wallet history and your exports stay in place.

## Services

**Codex.** Pacer finds the Codex app or CLI on its own. Tasks from apps that embed Codex show that app's name; hide them with **Sessions from Other Apps**.

**Claude Code.** Task tracking sets itself up when the Claude module is on. Restart running Claude Code sessions once afterwards. With **Show Claude cloud Projects** on, Pacer also follows your cloud Project threads and tells you when one ends or waits for you.

**Codex for Claude.** Enable both the Claude and Codex modules, then turn on **Claude calls Codex** in **Settings → Collaboration**. Claude Code can hand a task, an investigation, a review or a fix to Codex through Pacer's `/pacer:codex` skill. Just ask Claude, for example "have Codex review this change". Claude works and replies as it always does; Pacer only adds the tool. To use it with Claude on a monitored SSH host, install Codex and sign in there, then restart Claude Code on that host. Codex runs appear under the Claude task that started them, with progress, speed and model. Hover over a running one to stop it. The island normally shows up to three runs per task, active ones first. If four are running, you see all four. With five or more, the three longest-running stay visible and the rest share one line. While Codex works, a green light runs around the task ring in the collapsed bar. The first time you open **Settings → Collaboration**, a short guide shows what happens in a looping demo and walks you through three steps: turn it on, ask in Claude, and watch it in Pacer. Each step ticks once you have done it. Close the guide when you like; **How It Works** next to **Pairs** brings it back, and **Help → Collaboration** shows the same guide.

The Collaboration page lists the pairs, each with its switch; Claude calls Codex is the first. Its basic settings choose when Claude may call Codex, the model, reasoning effort and fast mode (or follow Codex's own), and when the conversations Pacer leaves in Codex are cleared. The advanced settings set Codex's file access, whether it works in the project or a separate worktree, standing instructions added to every request, and Codex's memories. Under **Most runs at once**, choose 1 to 4 (3 by default) or **No Limit**. Only one run can change files in the same folder at a time. You can also set a quota floor below which Claude won't start new runs on this computer.

**DeepSeek Harness.** Pacer follows local Harness sessions, their speed and cost.

**Antigravity.** Each task shows its stage, time to first output, and the roles and states of its subagents. The island tells you when a task is waiting for a child, an answer or an approval. An ended task keeps its last measured response speed. Tasks you run with the agy command line show up too, and so do tasks on your SSH hosts. Click an app task or its notification to open Antigravity and select the conversation there; click an agy task to return to its terminal. Clicking also clears an ended task.

**WorkBuddy.** Pacer follows WorkBuddy's tasks on this computer: running work, questions waiting for you and finished turns. Click a task to return to its conversation. To see your credits, click **Sign In** on the WorkBuddy page; the window closes by itself once you're signed in. The page lists this month's credits, extra credits and the total, then what each kind has left and when it refreshes or expires. The **⋯** menu next to the account refreshes, switches account or signs out. See daily credits for the last week in **Quota**. WorkBuddy AI, the international version, works the same way on its own page and account.

The progress ring is on by default. The first time, the WorkBuddy page shows the steps under the switch, and each one ticks itself:

1. Pacer adds its tool to WorkBuddy.
2. WorkBuddy reads new tools only when it starts. If it was already open, click **Restart WorkBuddy**: Pacer closes it and opens it again at its connectors. If a WorkBuddy task is running, Pacer asks first.
3. Click **Open** to show WorkBuddy's connectors.
4. Click **Custom Connector** at the top right of that page.
5. Click **Trust** on `pacer_progress`.

Once you trust it, the steps fold away into one line: it works in new WorkBuddy conversations. That line goes too once WorkBuddy first reports progress.

After you click **Open** or **Restart**, a small floating guide shows in the corner of your screen. WorkBuddy takes some seconds to start and show its connectors, so the guide first asks you to wait, then shows steps 4 and 5, each with a picture of what to click. It follows along as you click, even with Settings closed, and needs no permission. It closes by itself when you're done, or with its close button. If you turn the tool off or remove it in WorkBuddy and then turn the ring off and on, Pacer asks you to restart WorkBuddy so it reads the tool again. If a Pacer update changes the tool, WorkBuddy asks you to trust it again, and the sidebar, Overview and the expanded panel say so. Turning the ring off removes the tool. If WorkBuddy keeps its data elsewhere, choose the folder under **Custom Locations**.

**SSH hosts.** Pacer follows the hosts you already use in Codex, Claude and Antigravity, including hosts added directly in Codex Desktop. A machine you reach through more than one entry is followed once. A host needs SSH access without a password prompt and Python 3. If a host disconnects, use **Retry** on the **Remote** page. You can turn monitoring off or back on for each host on the **Remote** page.

**WSL on Windows.** Turn on WSL monitoring in **Settings → Remote** when you need it. At least one distribution must be installed. Monitoring increases power use. Use **Refresh Now** after installing a distribution or to check which ones are running.

**Codex tasks.** Pacer follows Codex through hooks that Codex asks you to allow once. The welcome guide's last page (or, after an update, the update note) lists two steps: update Codex if it's too old, then choose **Open Codex** and follow the small guide beside it. You can also do it yourself: in Codex, choose **Review hooks** next to the message box, or open **Settings → Hooks**, and allow Codex Pacer's hooks. Until then Pacer shows no Codex tasks and the collapsed bar shows a Codex mark. **Task monitoring**, the first row of the Codex page, shows whether tracking works.

## The main window

Click the gear in the expanded island to open the main window.

| Page | What's there |
| --- | --- |
| **Overview** | Anything that needs you, what is left of each quota and the running tasks, with what each one is doing, the tasks that ended last and today's usage. |
| **Tasks** | Find and sort tasks, watch running ones, review requests and export filtered records. |
| **Stats** | Compare usage, speed and spending over the last 7 days, a month or a year. |
| **Quota** | Quota curves, past cycles and the estimated weekly limit, DeepSeek wallet history and WorkBuddy credits. |
| **Codex, Claude, DeepSeek, WorkBuddy, Antigravity** | Turn each service on or off. Every service page starts with the same status: **Task monitoring** (whether Pacer reads its tasks on this computer), **Account** and **Usage**; then what it shows, its usage settings if it has any, and custom folders. Only services found on this computer, or turned on, are listed. |
| **Module Library** | Browse services found on this computer and those you can add. Click ⓘ to see what a service shows in Pacer (and, for one that isn't installed, a link to get it), or use the round button to turn it on or off. |
| **Collaboration** | Pairs like Claude calls Codex: the switch, and how Codex runs for Claude. |
| **Remote** | Tasks on other machines: SSH hosts and, on Windows, WSL. |
| **Appearance** | Theme, accent color, and the island’s material and size. |
| **Position & Expand** | Choose Island, Free Move, Menu Bar on Mac, or Taskbar on Windows. Set the display and remembered position for the island, whether to show Pacer in full-screen spaces, when the island hides and how it opens. |
| **Layout** | Choose and arrange components for **Collapsed Bar**, **Menu Bar** on Mac or **Taskbar** on Windows, and blocks for **Expanded Panel**. Pacer remembers the tab you last used. |
| **Alerts & Notifications** | Pop-up alerts, alert sound, system notifications and how long ended tasks stay, together at the top. Below, choose warnings and set DeepSeek alerts, the low WorkBuddy credit threshold and reminders for expiring credits and Codex banked resets. |
| **General** | Open at Login, the Dock icon, language, **Hide Project Names** for screen sharing, and **History**: import earlier records, choose how long to keep them or clear them. |
| **Help & Updates** | Updates, What's New and help. |

Keep **Overview** open to follow your agents. What you used today is at the top. Below it, every running task shows this turn's time, tokens, API value and share of your weekly quota, its speed, model and effort, the server and project it runs in, and what it's doing now, such as the command it runs or what it waits for, and for how long. The subagents and Codex runs that work for it are listed below with the same numbers, and those that have finished share one line. What a Codex run uses counts toward your Codex quota. Tasks waiting for you come first. Click a task or one of its Codex runs to see all of it, or the button at the end of a task to go to the conversation. Further down are what is left of each quota and the tasks that ended last.

![Overview with sample data: today’s usage, then a task that waits for approval and a Claude task on a server with two Codex runs below it](assets/readme-overview.png)

Changes apply right away. When an update is available, it shows in the sidebar and on Overview; **Update and Restart** installs it.

## Privacy

- Pacer has no account and sends no analytics.
- Pacer reads the logs your agents already write. It never saves prompts or replies. See [History](#history) for what it records.
- Sign-ins happen in Pacer's own window. Pacer never reads other apps' passwords or browser cookies.
- **Hide Project Names** replaces task titles on screen and in notifications.
- Codex for Claude's conversations are cleared when Claude's turn ends, unless you choose a later time or to keep them. Pacer keeps the usage it already recorded in **Stats**.

## Troubleshooting

- **A service shows no tasks.** Check that the service is on and that its page says it was found. For Claude Code, restart running sessions once after setup.
- **Claude quota or the DeepSeek balance asks you to sign in.** The session has ended. Sign in again on the service's page.
- **A ring keeps circling.** Start a new session of that agent after turning its ring on. Claude cloud Projects can't report estimates, so their ring circles until they finish.
- **An SSH host is disconnected.** Check that you can connect with `ssh <host>` without typing a password, then click **Retry** on the **Remote** page.
- **Settings says Claude's TPS is estimated.** Your own or your organization's telemetry settings already use the same Claude Code feature Pacer needs, so Pacer kept them as they are. Speeds are estimated but still update while a task runs. If those settings go away, Pacer switches back on its own.
- **Speeds look high right after Pacer starts.** The first reading can include earlier output. It settles within a moment.
- **On Windows, tasks stop updating and Pacer asks you to reopen it.** Reopen Pacer. Please also [open an issue](https://github.com/RyanZhangNTU/codex-pacer/issues) and attach the newest file from `%LOCALAPPDATA%\CodexPacer\CrashLogs`. It holds no task content.
- **Windows says the installer is unrecognized.** Choose **More info → Run anyway**. The installer isn't code signed yet.
- **Something else.** [Open an issue](https://github.com/RyanZhangNTU/codex-pacer/issues) with your Pacer and system versions and the steps to reproduce. Hide private task titles and account details in screenshots.

## Uninstall

1. Turn off the Claude module and each **Progress Ring**, so Pacer removes what it added to your agents' settings.
2. Sign out of DeepSeek or remove the API key on the DeepSeek page.
3. Turn off **Open at Login**, then quit Pacer.
4. On a Mac, move Codex Pacer from Applications to the Trash. On Windows, uninstall it from **Apps** in Windows Settings.
