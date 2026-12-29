# Windows shell development

The WPF shell (`windows/Desktop`) draws the shared engine's presentations over protocol version 1 and handles input, windows and Windows integration. It does not calculate quotas, billing or collapsed-bar rules: those come from Core through the engine. The engine is described in [Windows engine development](windows-engine.md), the installer in [Windows installation](windows-installation.md), the updater in [Windows automatic updates](windows-automatic-updates.md). Behavior shared with the Mac is in [development](development.md).

## Build and test

Build on Windows x64 with the tools pinned in `windows/toolchain-lock.json` (setup is in [the engine guide](windows-engine.md#build-and-test)).

```powershell
./scripts/windows/build-desktop.ps1 -Configuration Release
./scripts/windows/test-desktop.ps1 -Configuration Release
./scripts/windows/test-presentation.ps1 -Configuration Release            # -Group settings,island for a subset
./scripts/windows/test-claude-runtime.ps1
./scripts/windows/package-preview.ps1 -SkipBuild
python scripts/windows/build-localization.py --check
python scripts/windows/build-shell-resources.py --check
```

- `test-presentation.ps1 -Group` takes one or more groups. `all` runs the groups in `AllGroups` (`windows/Tests/PresentationTests/Program.cs`); CI splits them across three jobs, and the platform contract checks that each group sits in exactly one job. Add a new group to both places.
- Use `-Display virtual` to run on the only non-primary monitor, including a virtual display with no physical screen. If there are several, pass a device name such as `-Display '\\.\DISPLAY20'`. The runner and its child windows use that display. Checks that need native keyboard focus, foreground dismissal or mouse input are listed as skips and counted once per check. Omit `-Display` to run them normally.
- Groups outside `all` run only when named: `collaboration` (Settings → Collaboration and Codex for Claude's island rows, also part of `settings` and `island`), `deepseek`, `displaySettings`, `persistence`, `position`, `progress`, `quotaIdle` and `ssh`. `position` moves the real pointer and restores it afterwards.
- Screen tests use offline engines and synthetic data, never real accounts. Close other screen tests first; captures go to the ignored `output/windows` and are not committed.
- The scripts clean up after themselves:
  - Everything a script starts uses `%TEMP%\pacer-tools` as its `TEMP`, so leftovers of the .NET SDK, MSBuild, installers and fixtures stay there. Each script removes entries there that are more than a day old.
  - Swift builds and the engine, desktop and presentation tests run with a `TEMP` of their own (`pacer-tools\run-*`, kept short because some test fixtures come close to the 260-character path limit). It is deleted when the command ends, also after a failure. Set `PACER_KEEP_TEMP=1` to keep it, and the preview and patch staging folders, for inspection.
  - The build cache and engine source snapshots (`%TEMP%\codex-pacer-windows`) and SwiftPM's shared cache (`%TEMP%\org.swift.swiftpm`) stay in the user's `TEMP`.
  - Only the latest outputs are kept: the three newest preview ZIPs per architecture and their check results, the four newest alert and backdrop capture runs, the two newest installer payloads, and the six most recently staged engine source snapshots. Older ones go after an hour, or after three days for snapshots and a day for payloads.
  - Nothing outside these folders is removed.
- `package-preview.ps1` writes the unsigned ZIP and its SHA-256 under `output/windows` and, unless `-BuildOnly`, checks the extracted app with a restricted environment, Unicode paths, a demo capture and single-instance activation. The portable ZIP is for development only; keep the whole folder (Engine, Maintenance, resources and runtimes) together.
- Which CI jobs run on a pull request is described in [continuous integration](development.md#continuous-integration); packaging and publishing a release in [the release workflow](releasing.md). ARM64 is compiled and packaged in CI but never run.

The Composition bridge (`windows/Native/CompositionBackdrop`) builds with the Visual C++ x64 tools and the Windows SDK's C++/WinRT headers, as C++20 on MSVC 19.30 or newer and as C++17 on VS 2019 (19.29 hits an internal compiler error in the SDK's C++20 projection). Warnings stay errors in both modes. Its DLL is published with the desktop app.

## Strings and resources

- Shared UI strings come from Core's `Localizable.strings`. Windows-only strings use `windows.*` keys in `windows/EngineSupport/Resources/Localization/<language>.json` and cannot override a shared key.
- `build-localization.py` merges both into `Localization/Catalogs`; `build-shell-resources.py` copies the catalogs and Core's DeepSeek scripts into `windows/Desktop/Assets`. Run each without `--check` to regenerate. English and Chinese must have the same keys and format arguments.

## Demo and manual checks

```powershell
./windows/Desktop/bin/Release/net10.0-windows/CodexPacer.exe --demo --language en --theme light --collapsed
```

- Repeat with `--language zh-Hans` and `--theme dark` (a demo-only override). Check hover expansion, click to pin, Esc and opening Settings.
- Add `--demo-antigravity` to an isolated demo to show Antigravity as installed, with a parent task, a subagent, a pending approval, a completed task and both quota groups.
- Use `--demo-antigravity-guide` to try setup. Both Antigravity flags start demo mode on their own. With the island focused, press Ctrl+1 for adding, Ctrl+2 for a new conversation, Ctrl+3 for the permission card and its float, or Ctrl+4 for ready. Ctrl+5 shows a conversation that missed the progress tool and opens its float once. For screenshots, `--stage 0` through `--stage 4` select those five stages at launch. The ordinary Antigravity demo keeps the float closed until you open it.
- With `--demo`, use `--demo-alert completed|interrupted|approval|many` to start collapsed and see a task alert after 1.5 seconds. Add `--demo-alert-hold` to keep it on screen for a capture. The sample tasks go through the engine's usual notice and row projection.
- In the ordinary demo, Ctrl+5 or `--stage 4` shows a compacting Codex task and an ended task with a context reading.
- `--demo-subagents` (with `--demo`) gives the Codex task three subagents, as on the Mac, to check the dots and the lines under the task.
- Add `--demo-usd` to `--demo` to show the DeepSeek wallet and turn costs in US dollars.
- `--demo --reference-fixture --activation-qa <unique-guid>` isolates a run from an existing instance. Close only the instance you started.
- `--demo-preferences <absolute path>` (with `--reference-fixture` and a preview capture or an `--activation-qa` scope) keeps a synthetic preference file across demo launches; the production path is refused.
- `--history-fixture <absolute folder>` (with `--demo --reference-fixture`) gives the demo a task history of its own, so Overview, Tasks, Stats and Quota have records. The folder’s layout is in [Windows engine development](windows-engine.md#history-queries).
- `--welcome` and `--whats-new` force those windows; demo runs never record them as seen. Demo never posts system notifications or touches production storage.

## Engine requests

- Every request is asynchronous. Commands have a 15-second deadline, presentation queries 3 seconds and the hello handshake 10 seconds; the deadline includes waiting for the write gate.
- Rendering reads a bounded cache and returns at once; identical requests share one pending operation; there is no polling loop. A missing projection shows a placeholder, and a failed settings edit saves nothing.
- An engine exit fails pending requests. If the engine stops after running at least 10 minutes, Pacer restarts itself, unless an update is in progress. An engine that stops sooner keeps the stopped status, so a startup failure cannot loop.
- After the first snapshot, Desktop samples the libdispatch manager thread once a second to detect a worker census that keeps running. It requests the same restart as Settings if every sample for 10 seconds spends at least 20% of one logical core in the kernel. Sleep, resume, an update or a missed sample starts the 10 seconds again. Restart closes Settings and any sign-in window. An island alert awaiting display can be lost.
- Desktop allows one watchdog restart per rolling hour and saves the reservation in `engine-watchdog.json` using system uptime. The crash-report folder records restarts, budget refusals and a manager thread still missing after 30 seconds.
- Collapsed-bar and quota-chart drawing come from `projectCompactBar` and `layoutQuotaChart` (Core's `CompactBarPresentation` and `QuotaCycleChartPresentation`). `PacerWindowsBridge` supplies only geometry, finite motion and native activation.
- One collapsed-bar reply supplies the component values and lane order for both the horizontal bar and the side strip. When the reply leaves the bar the same size, WPF updates the values without measuring the panel again.
- The expanded panel's layout and choices reach the engine in `configure` (`expandedPanel`: layout, options and whether DeepSeek's former content was Detailed). Each snapshot carries `expandedPanel`: the resolved sections with each quota section's drawing in both styles, every ring's window and the choices after fallback, so a style change needs no new snapshot. The Expanded Panel tab in Layout edits blocks through `projectExpandedPanel` (Core's `ExpandedPanelPresentation`) and saves the layout it returns.
- `SlowEngineChecks` covers silent, slow and exiting engines.

After each engine start, the production host verifies the saved API price table at `%LOCALAPPDATA%\CodexPacer\Pricing\history-pricing-v1.signed` with the app update key and sends its path and SHA-256 to the engine. With automatic checks on, the updater also checks GitHub for prices one minute after launch and daily thereafter, tries jsDelivr on failure and retries in an hour if both fail. A verified download replaces the file atomically. If the engine rejects it or already has current prices, the host restores the previous copy. Demo, reference fixtures, read-only diagnostics and test channels skip both steps.

## Main window

Settings is the main window, as on the Mac. Windows-specific points:

- It opens at 980 × 660 and resizes down to 860 × 560. Help & Updates, Support & Feedback and Quit sit in the sidebar footer, because Windows has no app menu. There is no Dock icon setting.
- The page and sidebar each show a 36-DIP fade while more than 1 DIP of content remains below the viewport. The sidebar fade ends above the footer. When Settings opens, each scrollbar appears for one second if its content overflows. Opening another page or Layout tab repeats the cue on the page only. Scrolling restarts the one-second delay. The outer 16 DIPs provide room to grab the wider thumb. Windows’ **Always show scrollbars** keeps it wide, and turning animations off makes fades instant.
- The Remote page also lists WSL. Every collapsed-bar size is offered, since there is no camera housing to match.
- Multicolor follows the Windows accent color; synthetic previews and checks keep the classic blue. The theme applies to the main and guide windows only.
- The open page is saved in `settingsPane`. An unknown value opens Overview. The old ID `history` opens Tasks. The old IDs `collapseExpand`, `showExpand` and `appearance.position` open Position & Expand (`position`). `reminders` opens Alerts & Notifications (`notifications`), `connections` opens Remote, and `whatsNew` or `help` opens that tab of Help & Updates.
- Layout remembers its editor in `settingsLayoutTab`. The old `collapsed`, `collapsedBar` and `expandedPanel` page IDs open the corresponding tab.
- Alerts & Notifications opens with pop-up alerts, task alert sound, system notifications and ended-task retention in one card. The first visible warning card (quota, DeepSeek or low credits) carries the two column labels.
- Search matches page and editor titles, setting labels and the shared `main.search.*` words. Return opens the first match; Escape clears the query before it closes the window.
- The update banner remembers a closed version in `PacerUpdateBannerDismissed`, in the updater's state file.

Opaque WPF windows (Settings, sign-in windows, dialogs and non-layered popups) use `RenderMode.SoftwareOnly`, because hardware rendering showed an empty client area on a machine with several physical and virtual display adapters. The layered island keeps hardware rendering. This costs CPU only for mostly static windows; measure before extending it to animated surfaces.

### Overview, Tasks, Stats and Quota

[History analytics](development.md#history-analytics) describes what these pages show and how their numbers are worked out. The engine computes every value and Windows draws them.

- General → History shows the recording issue returned with the retention choices. Before the first import, the row shows the size of available logs and stays hidden if none were found. A temporary read failure during import shows the skipped count and offers Continue.
- Each page is a `HistoryPage` with a slot that names its query. It reads when it opens, when the window becomes active again after another app, and after its sources change: a module, a data folder, an account or Hide Project Names. A new read cancels the one before it. Leaving the page cancels its reads and sends `historyLeave`.
- A page polls only while `Live`. The window must be visible, uncovered and not minimized in a connected, unlocked session with the display on. Overview catches up once when it becomes live again. `HistoryClient` sends the queries and applies one deadline to each kind.
- Stats keeps its metric, grouping and date or hour choice on the History client across visits. These controls redraw the last reply while any pending read continues.
- Overview, Tasks and task details use `HistoryTaskTable.Model` for the speed mark, model and optional effort. A request shows its mode beside the speed reading. Missing and unknown `speedMode` values read as unspecified.
- **Models and speed** shows up to ten rows. The mark follows the model name so names stay aligned. Selection and the chart use service, model and mode, while colors use service and model. The arrow opens Tasks filtered by mode only when another mode of that model is visible. The model tag names the mode, including Standard. Changing or removing the model clears the mode. CSV export keeps the displayed filters.
- A task opens over the list, which keeps its filters and scroll position. A quota window shows both times and limits the task page and CSV to that interval. Esc and the mouse’s back button return to it.
- `HistoryFormat` writes numbers and dates with the patterns of the engine’s `historyFormats`, so both hosts read the same. `HistoryPalette` has the colors. Quotas are keyed by service and group (`HistoryMeter`), and pages take the services from the reply instead of naming any.
- `./scripts/windows/test-presentation.ps1 -Group history` checks the pages against the engine’s example replies in `windows/Tests/Fixtures/History`. Group `historyGallery` only saves pictures of the charts and pages in both themes.

### Module Library

Use the same layout in WPF and on the Mac. Read supported modules in Core registry order. Keep the sidebar’s existing `main.pane.modules · modules.sidebar_more` treatment and count the modules omitted from the sidebar.

1. Show the page title `main.pane.modules` (“Module Library” / “模块库”).
2. Always show `modules.on_this_computer` (“On This Computer” / “这台电脑上的服务”) with every detected module. When empty, show `modules.empty` (“No services found on this computer yet.” / “这台电脑上还没有找到服务。”) in secondary text.
3. Show `modules.not_found` (“Not Found on This Computer” / “未在这台电脑上找到”) only when there are undetected modules. Show all of them immediately, including any turned on manually. Use the engine’s module detection field (`installed`) to group tiles. Both headings are plain section titles. There is no expander or Show/Hide row.
4. Append exactly one `modules.more_coming` (“More coming” / “更多服务即将推出”) to the last visible grid. If the host supports zero modules, it follows the first group’s empty message.

Each group uses a leading-aligned adaptive grid with a minimum tile width of 280 and an 8-point gap in both directions (DIPs on Windows). At the normal Settings width it has two equal columns. Fill rows left to right in registry order, with tiles aligned at the top.

A closed tile is about 54 high. Give every module the same neutral card fill and thin border, with a 10-point corner radius. The main row contains these elements in order:

| Element | Layout and behavior |
| --- | --- |
| App icon | 28 × 28, inset 12 from the leading edge. Use 55% opacity only when undetected and off. |
| Name and ⓘ | Leave 10 after the icon. Use the Settings name (`module.<id>.title` when available, otherwise the descriptor name) in 13-point medium type. Allow long names to wrap. Place the 20 × 20 ⓘ control 3 after the name. |
| Flexible space | Push the state and round control to the trailing edge. |
| State | 11.5-point text. When enabled, use `modules.state.on` (“On” / “已开启”) in monitoring-status green (`SettingsSuccess`). Otherwise use `modules.state.off` (“Off” / “已关闭”) if detected or `modules.state.not_found` (“Not found” / “未找到”) if undetected, both in secondary text. |
| Round button | Use the shared library control, with a 24-point accent-filled check when on and an outlined plus when off. Use `modules.turn_off` or `modules.turn_on` with the Settings name as the accessible button label. |

The tile body opens the module page. Its accessible name is the Settings name and its value is the state. The ⓘ, Get link and round button have independent hit targets, keyboard actions and accessible names. Activating them stays on the library page.

- The ⓘ starts closed. Activating it reveals `module.<id>.summary` inside that tile, below and aligned with the name. A second activation hides it. Give the sentence space to wrap and the tile room to grow. Use secondary 11.5-point text. Each summary describes what Pacer shows for that app. The ⓘ uses `main.info` with the Settings name and reports `main.info_shown` or `main.info_hidden`. It has no hover tooltip or popover.
- An undetected module with a website shows `modules.get` (“Get %@” / “获取 %@”) only while its ⓘ is open, on the line under the summary, in the summary’s secondary color with a small ↗ glyph (not an accent-colored link). The closed tile never shows it. Open the descriptor’s website on activation.
- The final placeholder occupies a regular grid slot, 54 high, with the same corner radius. Draw a thin dashed outline (4 on, 4 off), a neutral sparkles glyph in the icon slot and the title in secondary text. Leave the interior unfilled. Expose the title as static text, with no interactive target, state or controls.

Run `./scripts/windows/test-presentation.ps1 -Group moduleLibrary` to check the page in English and Simplified Chinese in both themes. The checks use synthetic engine snapshots and a fake website launcher. They also run in the `settings` group.

## Island

- An unpinned island can hide at the top center or when docked in Free Move. A floating bar stays visible. The Hide When Collapsed choices in Settings follow the island’s position. The default, `never`, keeps the bar or strip visible. With `always`, it hides unless a request or a task waiting for input needs attention. With `idle`, a running task or a top-level unread ending also keeps it visible. The shell checks each preference change and snapshot, including the one the engine sends when an unread ending expires.
- `pacer_hidden_frame` uses Core to center the line on the edge of the collapsed bar or strip. A top or bottom dock leaves a horizontal line along the work area. A side strip leaves a vertical line on its left or right edge. The line is 44 DIPs long and 4.5 thick. Hover grows it to 52 by 6 and opens the panel after 400 ms. Leaving cancels the timer. In click mode one click opens the panel. Only the line takes input, and UI Automation exposes it as the collapsed-island button. Alerts grow from the bar or strip’s placement and retract into the line when hiding is active.
- Motion bridge ABI 2 takes a rest (hidden, hidden hover, bar, alert or panel). Swift supplies the frame, velocity, header and handle opacity, and alert face in a 50-double sample. WPF draws the fractional line inside the integral window. With animations off, transitions involving the line use Core’s 150 ms fade at the target size.
- The island keeps one transparent HWND canvas across transitions, so its window can stay large after the panel closes. Its root UIA `ExpandCollapse` pattern reports the logical state; input tests should read that, not infer it from the window size. Hover exit keeps the Mac's 0.4-second grace period.
- When a dragged island opens, the panel picks a direction and anchor from the free space, slides inward to fit the work area, and keeps that direction until it closes or the placement changes.
- On the expanded island and taskbar flyout, `SpeedMark` puts one bolt before a Fast model and two before an Ultrafast model, including on delegated runs and subagent lines. The mark and its 4-DIP gap disappear with the model. Standard and unspecified modes take no space. A row's accessible name includes the mode after the model.
- Task icons use `TaskProgressRing` and `TaskGlyphArt`. Their loops use leased WPF clocks so a rebuilt row stays in step and a removed row releases its clocks. `TaskStatusIcon` fills the working orb or ended disc by area using the engine's context fraction. An ended disc fills inward before its waterline settles. Rows and child lines include the rounded percentage in their accessible names.
- During compaction, `TaskProgressRing` holds the first estimate for that start time. The two chevrons and the water share a 2.4-second press cycle anchored to `compactingSince`, capped at 30 fps. Hiding the island or turning off motion stops the press. After compaction, the water eases from its last visible height to the next reading.

### Task alerts

The engine builds each eligible notice's `alert` from Core's task rows and pending requests. Core selects the newest arrival and supplies the initial summary and announcement. WPF handles the notice even when it combines several panel snapshots into one redraw.

Windows passes a notch width of zero to Core. The centered header shows the app icon, module and task name above the projected columns. The first engine snapshot supplies Core's light and dark palettes. The motion bridge supplies the alert size in logical points, 580 × 86 or 580 × 112 with a summary.

`pacer_alert_place` calls Core's `IslandAlertPlacement.place`. An attached island uses the screen's top center. Free Move passes the collapsed frame, dock edge and panel anchor. A top or bottom bar keeps its edge and centers the alert on the bar. A side strip keeps its top or bottom outer corner as the alert grows inward. A floating bar centers the alert on itself. The bridge fits the frame inside the monitor's work area, including when a taskbar occupies the top edge.

WPF passes the returned anchor to the entrance spring and the island's own anchor to the retraction. The shell and alert canvas follow the sampled size, even when a strip is taller than the alert. The flat-side mask squares the corners along the dock. The other corners use Core's radius for the current height. The rim, shadow and landing glow stay on the free sides.

The shadow and glow live in an owned window above the alert. Its native window region leaves out the alert face, so even an opaque decoration window cannot cover the task text. The region's hard edge runs one pixel inside the face: the WPF clip still draws the smooth outline, and the rounded corners blend with the shadow as before. Returning to the normal bar clears that region.

The shell sends `setAlertTask` with the leading row ID. Each subsequent snapshot carries Core's summary of the other tasks and the full announcement. WPF matches updates to both the task and the notice. A summary change updates the accessible name and resizes the shell when needed. Each new presentation raises one UI Automation notification.

Landing starts a five-second dismissal timer. A 400 ms dwell opens the task's page with the island's normal panel expansion. Leaving sooner starts a 1.5-second dismissal timer. Clicking anywhere on the alert opens the conversation. Dismissal clears the engine selection. Closing the panel restores the previous page and scroll position and returns the island to its bar or strip.

Run `./scripts/windows/test-presentation.ps1 -Group alert`. The suite saves 56 entering and landed captures in English and Simplified Chinese on graphite and light glass. Eight more captures show the top dock, bottom dock, side strip and floating bar on dark and light glass. Each run has its own folder under `output/windows/presentation/alerts`.

### Idle rendering

- The collapsed badge ring is drawn by Windows.UI.Composition in a small non-activating HWND, not by a forever-running WPF animation. Without the compositor it falls back to a 30 fps WPF rotation and retries after display or compositor notifications.
- Quota rotation uses a one-shot timer to the next switch deadline (four-second slots, 350 ms fade); a late wake jumps to the current phase.
- Finite animations hold controllable clocks and stop them explicitly when they finish, are replaced or unload. Production code never forces garbage collection.
- When an opaque fullscreen window fully covers the island, cosmetic motion pauses. WinEvents and checks after a raise share a 250 ms trailing throttle. Layered and `WS_EX_NOREDIRECTIONBITMAP` windows never count as covering, because their transparency cannot be proven.
- The engine publishes a snapshot only when its encoded state changed at display precision, ignoring the sequence number, capture times and sub-display changes of clock-derived numbers.
- Each frame of the layered island costs a few milliseconds, so repeating motion is rationed: estimate and breath loops run at 30 fps expanded and 12 fps collapsed, task-row icon and progress-ring loops at 12 to 20 fps, and the quota swap fades at 15 fps. When a transition settles, the window gives back the spring's canvas at its right and bottom edges and keeps its origin; the next transition grows those edges in place. A moved layered window shows its previous bitmap at the new place until WPF draws again, so a new origin made the shell, its glass and its shoulders or shadow jump apart for a frame or two.
- A locked session, a disconnected remote session or a display that is off (`DisplayPresence`) stops every decoration, like fullscreen cover.
- While collapsed, a snapshot only marks the hidden panel dirty; it is rebuilt once when it opens. While open, rows with the same tasks update in place and quota, DeepSeek and menu sections rebuild only when their inputs change. A burst of snapshots renders once with the newest, while every snapshot still reaches notification subscribers.

Targets and measurement commands are in [idle CPU checks](windows-engine.md#idle-cpu-checks).

## Taskbar mode

One hidden window owns the notification-area icons through `Shell_NotifyIconW`. Icon 1 keeps its ID across display modes. Extra quota icons use IDs derived from their layout UUIDs, within the 16-bit range that version 4 callbacks carry. The host re-adds its icons on `TaskbarCreated`. If Explorer rejects an add because it still has the ID, the host tries to modify it and sets the callback version on success.

Settings → Layout → Taskbar saves the `icons` choice in `taskbarConfiguration`. Until the first edit, the engine uses Core's `menuBarStandard(enabled:)` with Separate Icons, the activity badge, the first available default quota and warnings. Windows omits output speed. The default follows the enabled services and includes no quota when none is available. Saved layouts keep their icon choice. The taskbar reads quotas from the leading lane, then the trailing lane. The island keeps its own layout. Search finds Layout by either icon choice and both Layout and Position & Expand by Taskbar.

- **One Icon** (`single`, also used for saved layouts without `icons`) previews one icon and groups the tiles under While tasks run (activity), When idle (quota) and With warnings (warnings). A placed activity badge takes priority for running tasks, attention requests and unread endings. Otherwise the icon shows the first visible quota, then the idle badge or the Pacer logo.
- **Separate Icons** (`separate`, the default for unsaved layouts) puts all three tiles in one grid. The activity badge gets its own icon, followed by one for each quota. A quota without a reading keeps a faint ring so Windows won't move it when the reading returns. Windows and the user control the order on screen.

In One Icon the Quota tile works like the other two. A plus adds a quota when none is placed, and a check removes the quota the icon shows. Click the tile to edit the idle quota, or the first placed quota if none is visible. Other quotas stay saved for Separate Icons, and the next one takes over if you remove the shown quota.

Both modes show the logo if only warnings or nothing is placed. The idle badge has a faint ring. Quotas draw only rings, with `CompactQuotaGlyph` as on the collapsed bar; its split ring follows the Mac's compact split ring geometry in [development](development.md). An active warning adds a dot at the top left of the first icon if warnings are in the layout. The inspectors omit number controls, warning style and warning limit.

The DeepSeek ring link and the Alerts & Notifications page use the active layout. The engine uses that layout's warning kinds and placement for reminders.

Click a preview icon or press Enter or Space to inspect it. In Separate Icons, use Left or Right to move a quota after the primary icon, or Delete or Backspace to remove it. The same actions are in its context menu. Use the inspector to remove a component on the primary icon.

Shell projections keep up to 64 answers and evict the least recently read one. WPF renders static faces at the taskbar monitor's small-icon size and converts the pixels to alpha HICONs. The host checks for drawing changes after snapshots, projection replies and preference changes. It redraws on theme, high contrast, system color, DPI and display changes, and frees replaced handles. In high contrast the window background determines light or dark ink. A pending projection keeps the last face. A failed projection or stopped engine falls back to the logo.

The panel and alerts use the icon rectangle from `Shell_NotifyIconGetRect`, which can be the overflow chevron. Alerts use icon 1. The shell places the HWND once in the anchor monitor's work area before showing the flyout. The surface rests 12 pixels from the taskbar. Height changes resize the surface and its region inside the fixed window. The glass backdrop follows the same outline, and clicks outside it pass through.

After the first snapshot, the shell lays out the flyout by icon 1, shows it behind an empty window region, then initializes the hidden glass backdrop. Each step runs separately at dispatcher idle so a click can interrupt between steps. The shell draws full and partially faded frames before hiding the flyout and keeping its controls and backdrop for the next open. This repeats when you switch to Taskbar mode or a display change invalidates the canvas.

The panel and alerts start transparent. Ticks less than half a display frame apart count as the same frame. The fade begins after two consecutive intervals no longer than the greater of 1.5 display frames and 25 ms, or on the first tick after a 120 ms timeout. Each tick advances the fade and slide by at most the greater of 1.5 display frames and 1/60 second, so slow frames stretch the motion. At regular cadence the panel and alerts open in 200 ms with cubic ease-out and close in 140 ms, then the window hides. A tray click during motion reverses the panel immediately from its current progress, with duration scaled to the distance left. Turning off Windows Animation effects keeps the fade and removes the slide. Panel input ends when closing starts. A tray click within 400 ms of a deactivation close is consumed so the same click cannot reopen the panel.

For both glass appearances, WPF draws the tint in the same layer as the rim and content, so they fade together. The native underlay still supplies blur, brightness and noise.

On Windows 11, the visible Settings or Welcome page checks the registered IDs against `IsPromoted` in `HKCU\Control Panel\NotifyIconSettings`. It watches the key with `RegNotifyChangeKeyValue`. Explorer writes an executable's record some time after its icon first appears; a new build had none even after quitting. Until a record exists, a background read compares each icon's `Shell_NotifyIconGetRect` with the taskbar's UI Automation buttons. A hidden icon reports the overflow button (`SystemTrayIcon`), and a promoted one reports its own `NotifyItemIcon`. A record always wins. Windows 10 shows no promotion hint.

The tray menu takes the foreground before it reads the panel state, so an unpinned panel has already closed and the first item says Open Panel.

Run `./scripts/windows/test-presentation.ps1 -Group taskbar` for the panel, menu, alerts and settings checks.

## Glass and Composition backdrop

`islandAppearance` uses the Mac values `classic` (Black), `liquidGlass`, `liquidGlassLight` and `graphite`. A missing or unknown value means `liquidGlass`. A change saves at once without restarting the engine or collectors.

- Glass is a native Composition backdrop HWND (`WS_EX_NOREDIRECTIONBITMAP`, `WS_EX_NOACTIVATE`, tool window) directly below the layered WPF content HWND. It uses `CreateHostBackdropBrush()` with an 18 DIP blur, a dark tint at 0.72 opacity (the host backdrop lacks the Mac material's dark base, so light text needs it) and a noise texture generated once.
- Light glass is the same material with a near-white wash (`pacer_surface_tone`, opacity 0.78) and turns the whole island light; without native support it falls back to an opaque light surface. Switching between dark and light glass rebuilds the backdrop. Graphite is drawn by the island and loads no backdrop.
- Both HWNDs use the same outline, device-pixel origin and DPI, and both get the same native window region. The region is required: WPF's layered bitmap commits later than the backdrop, so without it text briefly drew outside the glass.
- The backdrop takes no input, is hidden from UI Automation and the taskbar, and clicks never activate the island.
- If Windows moves the glass above the content while both windows are still topmost, the existing window-order check puts the glass back underneath. This shares the topmost repair limit and leaves focus and the island's position unchanged.
- Glass falls back to Black, keeping the saved choice, when the build is below 22621 (the DLL is not even loaded), transparency effects are off, high contrast is on, creation fails or the graphics device is lost (a D3D11 event). It is rebuilt when settings recover, after display or DWM change messages, or when the user picks Classic and then Liquid Glass. Nothing polls.

Checks, after building the desktop and in a screen slot of their own (pixel checks need Pillow and NumPy):

```powershell
./scripts/windows/test-backdrop.ps1 -Mode overlay   # also input, cpu, motion, settle, interactive
```

`overlay` compares each capture with the scene alone. Outside the shell's outline, only the outer bounds of the shoulders and floating shadow that the decoration window reports may differ.

`settle` opens and closes the island 24 times in Black and Liquid Glass, attached and floating, samples the screen about every 9 ms and fails when the outline moves more than 2 pixels after the last frame. It keeps only outlines; `PACER_SETTLE_FRAMES=1` also saves the synthetic frames around a failure.

Each run needs a fresh output folder (default `output/windows/backdrop/<id>/`) and refuses to start while another Pacer screen test runs. An unavailable native backdrop fails the run instead of passing Black as glass. `interactive` keeps the window for up to 180 seconds; create a `finish` file in its output folder to end it early. Not automated: real changes of system settings, several monitors or mixed DPI, Narrator, recovery after sleep, lock, Remote Desktop or a GPU switch, and other GPUs.

## Accessibility and reduced motion

- The collapsed bar's main button works through UIA and the keyboard: Space runs the main action, Alt+Left and Alt+Right change pages (WPF reports these as `Key.System`, so read `SystemKey`), Esc collapses. Text fields keep their own arrow keys.
- A page that fades out leaves the automation tree at once and disables hit testing, focus and its old peers. Hiding the island closes its menus.
- `SystemAppearanceSource` reads light or dark mode, client animations, high contrast and transparency from system events and publishes immutable snapshots on the window's dispatcher. It never polls and never saves these values.
- High contrast uses the system's semantic colors and keeps the area outside the island's outline transparent. Transparency off or high contrast disables glass but keeps the saved material.
- Reduced motion stops window, page, hover, dimming, quota-rotation and badge animations at once; reversed or repeated input keeps the last target.
- Compact values scale their full text and never add an ellipsis.
- Known difference kept by decision: badge curves are linear on Windows, cubic or spring on the Mac.

The `accessibility` group checks UIA names, roles and actions and the keys above in both languages, with injected system snapshots. `Pacer.PresentationTests --unit-only` runs the windowless checks. Not covered: Narrator speech, real system broadcasts, other monitors and scales, other high-contrast themes and IME focus.

## Displays and fullscreen

- In Settings → Position & Expand, the link under the position choices opens the collapsed bar layout for Island and Free Move, or the taskbar layout for Taskbar. In Taskbar it follows the hidden-icon hint. With per-display memory on, choosing Island or Free Move from Taskbar replaces the place remembered for the selected display.
- Island and Free Move show the hide and expand choices below the position card, followed by a preview. Switching to Taskbar hides both and stops the preview.
- The picker offers Main Display, Follow Pointer and each monitor. `displayID` stores the monitor's device-interface path (from [`EnumDisplayDevicesW`](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-enumdisplaydevicesw)), never the unstable `DISPLAY1`/`DISPLAY2` names. A unique name and position is the fallback; an ambiguous match uses the main display.
- Follow Pointer checks the pointer on foreground window changes, display changes, wake and before an alert opens. An open or pinned panel, drag or visible alert holds the island in place. When released, it checks again. An unknown pointer keeps the current display if available, otherwise the main display.
- If the chosen monitor disconnects, the island moves to the main display while Settings keeps and explains the choice; it returns on reconnect. If enumeration fails, the window's current screen is used and the preference is kept.
- Windows use the DPI of the screen they are on and jump directly across screens or DPI changes instead of animating. Topology, work-area and DPI changes arrive through events and are handled while hidden too; the app is PerMonitorV2.
- While dragging, the pointer's physical position picks the screen and an edge outline previews the snap. Position and display are saved only on release.
- With **Show in Full Screen** off (`showInFullscreen`, default off), the island hides while a fullscreen app covers its screen and returns afterwards; only policy hiding is undone. With it on, the island is raised with `SetWindowPos` and `SWP_NOACTIVATE`, never activated. Detection shares the occlusion observer and excludes minimized, other-desktop, desktop, taskbar, layered, tool and Pacer windows. A maximized window with a title bar is not fullscreen.
- After a raise, the observer checks the actual window order again. Pacer tries at most three times in ten seconds for the same fullscreen app on the same display. If the app stays above the island, Pacer waits until the oldest attempt is ten seconds old, then checks the order and raises the island if needed. A new fullscreen app or display, a visibility policy change, display wake or a topology change resets the limit.
- The island detaches WPF's hidden owner at creation, leaving the island with no owner window. `WS_EX_TOOLWINDOW` keeps it off the taskbar and out of Alt+Tab. Desktop Z-order changes, wake, return to the desktop and display relayout all request the same throttled check. If the visible island loses `WS_EX_TOPMOST`, Pacer raises it and its surfaces without taking focus, at most three times in any ten seconds. If the island needs another repair, Pacer retries when the oldest attempt reaches ten seconds. A fresh repair window starts when display presence returns or the monitor topology changes.

Checks: `-Group display` (synthetic fullscreen windows and injected two-screen topologies on one real screen), `-Group displaySettings` and `-Group position`. Not covered: real multi-monitor connection changes, mixed DPI, taskbar positions, exclusive or cross-screen fullscreen apps. Two identical monitors that swap places and change interface paths cannot be told apart; the user picks again.

## Welcome, What's New, Help and Support

- Welcome opens with a sample collapsed bar. Its magnifiers show how to read the task count, average progress and quota pace. The Position & Expand card cycles through an attached island, a side strip, a floating bar and a taskbar with separate icons for the task badge and the Codex quota ring. On the second page, choose any of the six numbered parts of a task to see what it means. Choosing a part stops the cycling. With Windows animations off, the examples stay still.
- The third page covers placement and follows changes in Settings. Island and Free Move show the hide and expand controls. Taskbar uses the same space for a Layout hint about One Icon and, when needed, the hidden-icon instructions. The Pop-up alerts and Alert sound switches stay in place in all three modes. The fourth page lists services and folds away those missing from this computer. The last page starts with the two Codex setup steps when Codex is on, followed by progress rings, notifications, Open at Login and a shortcut to the collapsed bar settings.
- In Help & Updates, What's New shows the installed version and update controls above the release notes. It opens first when an update is available or the last check failed.
- For the 4.11.0 taskbar highlight (`useMenuBar`), the engine reads Core's `whats_new.menu_bar_windows` and `whats_new.menu_bar_windows_detail`. In both views, `IconGlyph` draws `menubar.rectangle` as a screen with the taskbar along its bottom edge.
- The update note has one **Show in Taskbar** button. It sets only `taskbarMode` and leaves the note open. The button stays visible but disabled in Taskbar mode and turns back on when you switch to either island mode. In Help & Updates history, **Settings ›** always opens Position & Expand (`position`). The quota highlight (`openCollapsedBar`) opens the Collapsed Bar or Taskbar tab of Layout (`collapsedBar`), depending on the mode.
- The alert sound and pop-up alerts highlights (`openNotifications`) open Alerts & Notifications. Hide the Island (`openCollapseExpand`) and the click-to-open highlight open Position & Expand.
- The 5.0.0 highlights (`openOverview`, `openStats`, `openQuota`) link to **Overview**, **Stats** and **Quota**, with the page’s name on the link (`PaneLink` in `GuideContent.cs`).
- Help has shortcuts to Welcome, the user guide and the issue tracker. Its four tabs fit the default Settings window. In Reading the Bar and Reading a Task, the numbered parts light up every 2.4 seconds until you choose one. The card keeps the height of the tallest tab you've opened.
- Reading the Bar and Everyday Use follow `taskbarMode` on the open tab. Reading the Bar shows the island and its magnifiers or two dark taskbar strips comparing Separate Icons and One Icon. Both use `TaskbarIconFace` and show warnings as a dot on the first icon. Picking Quota shows the idle ring in One Icon. Picking Speed leaves the taskbar examples dim.
- Everyday Use demonstrates opening the panel, returning to a conversation and clearing ended tasks. With the island, the last step shows dragging the bar, and both the first and last buttons open Position & Expand. With Taskbar, the demo clicks an icon to open and close the panel, then switches to One Icon. Only the last step has a settings button, **Customize the Taskbar**. Choose a step number or a dot to jump there. Claude Calls Codex shows the collaboration walkthrough. The demos pause when hidden and show still frames with Windows animations off.
- The engine's read-only `guidePages` query supplies the sample task rows and badges, the five-hour warning, release notes, version records and project links from Core.
- Welcome shows on first launch or when `WelcomeGuide.currentMajor` rises (5.0.0 keeps 4) and records `welcomeGuideVersion` on close. What's New shows unseen entries within a major version and records `whatsNewVersion`. Running an older version never lowers a record.
- Demo and `--settings` launches never open these windows on their own. Records use the normal preference transaction; a failed save keeps the old record, and an unreadable production file is never overwritten.
- The pages make no network requests. QR codes are bundled images; the share sheet and Copy pass only the fixed public project link or the QQ group number; HTTPS links open in the default browser. Help and Support navigation is not saved.

The `pages` group covers both languages and themes with injected browser and clipboard services. It checks the placement page height, Help in both modes and the engine's 5.0.0, 4.11.0 and 4.10.0 highlights in the update note and Settings history. The system share sheet, scanning a QR code and real sign-in need manual checks.

## Preferences file

Preferences live in `%LOCALAPPDATA%\CodexPacer\preferences-v1.json`. Keep the file name across upgrades. Schema 2, used by every released build since 4.2.2, stores the Mac UserDefaults keys. Schema 1 (development previews only) migrates on the next successful write. Ordinary reads leave valid files untouched, and unknown root keys survive edits.

When the file is missing, `PreferencesStore.Load` uses the same profile check for Position, alerts and Claude cloud projects. The [install registration](windows-installation.md#upgrade-and-repair) takes precedence. Without a registration, a missing or empty data folder means a fresh profile and any entry means an existing one. Production startup calls `Load(migrateOptIns: true)` to persist the initial choices and any pending opt-in migrations.

Fresh profiles start in Free Move (`islandDisplayMode = floating`) with cloud projects off. Pop-up alerts and the alert sound both start on. Upgrades keep existing choices. Older files use the defaults below for missing keys, including `automatic` for the display mode and off for the alert sound. **Back Up and Use Defaults** restores a new profile's settings (`DesktopPreferences.NewProfile`). Automatic damaged-file recovery keeps the `DesktopPreferences` display default of `automatic`, as for an existing profile.

| Choices | Keys | Default when missing |
| --- | --- | --- |
| Language | `appLanguage` | `system` |
| Window theme and accent | `appTheme`, `accentColor` | `auto`, `multicolor` |
| Position | `islandPlacement`, `islandDisplayMode`; legacy `islandPosition`, `floatingIsland` | no explicit position, `automatic` |
| Display and fullscreen | `displaySelection`, `displayID`, `displayName`, `displayX`, `displayY`, `showInFullscreen` | Main Display, off |
| Place per display | `islandPositionPerDisplay`, `islandDisplayPlaces` | on, none saved |
| Surface | `islandAppearance`, `expandedQuotaStyle` | `liquidGlass`, `split` |
| Collapsed bar | `compactBarConfiguration`, `compactBarSize` | Core’s standard layout for the enabled services and the `standard` bar size |
| Taskbar | `taskbarMode`, `taskbarConfiguration` | off, Separate Icons for an unsaved layout, One Icon for a saved layout missing `icons` |
| Expanded panel | `expandedPanelLayout`, `expandedPanelOptions` | automatic layout, Core's defaults |
| Position & Expand | `islandHideMode`, `islandExpandMode` | `never`, `hover` |
| Alerts & Notifications | `islandAlertPopups`, `taskAlertSound`, `taskAlertSoundName`, `systemNotifications`, `completedRetentionMinutes` | on, off, Windows Notify System Generic or the first available sound, off, `30` (`0` until clicked) |
| Legacy quota windows and rings | `quotaWindowID`, `claudeQuotaWindowID`, `quotaRingOuter`, `quotaRingInner` | `auto`, automatic rings |
| DeepSeek | `deepseekPanelStyle`, `deepseekMode`, `deepseekBalanceSource`, `deepseekDailyBudget`, `deepseekWeeklyBudget`, `deepseekRingPeriod`, `deepseekSpeedSource`, `deepseekShowsTurnCost`, `deepseekLowBalanceLine`, `deepseekSpikeLimit` | `detailed`, `balance`, `automatic`, no amounts, `day`, `local`, turn cost on |
| Task progress rings | `codexProgressRing`, `claudeProgressRing`, `deepseekProgressRing` | on |
| Privacy and visible tasks | `hideProjects`, `showAppButtons`, `showEmbeddedCodexSessions`, `showEmbeddedClaudeSessions`, `showClaudeCloudProjects` | off, then on |
| Remote sources | `monitorSSH`, `monitorDurable`, `monitorWSL` (Windows only); `monitorRemoteControl` is retired and ignored | on, off (see Dot), off |
| SSH hosts with monitoring off | `sshHostsOff`, up to 64 stable host IDs in a JSON string array, newest first | `[]` |
| Settings page and Layout tab | `settingsPane`, `settingsLayoutTab` | `overview`, `collapsedBar` |
| Source overrides | `codexExecutable`, `codexHome`, `claudeHome`, `deepseekHome`, `claudeWebOrganizationID` | empty |
| Modules | `providerModule.codex`, `providerModule.claude`, `providerModule.deepseek` | `automatic` |
| Updates | `SUEnableAutomaticChecks` | on |
| Welcome and What's New | `welcomeGuideVersion`, `whatsNewVersion` | `0`, unset |

Windows stores `compactBarConfiguration` and `taskbarConfiguration` as base64-encoded UTF-8 JSON in schema 2, each limited to 32,768 decoded bytes. Both hold lanes, warnings, quota instances, shared ring choices and other component settings. The wallet still reads `deepseekRingPeriod` for its budget ring.

In Settings > Layout > Collapsed Bar, the round + on the Quota tile adds an instance. Clicking the tile selects the next one in lane order. If you turn off one of two services, the bar shows the other one, and so does the card's summary. The component hides only when all its services are off, and only then does the card explain why. It keeps its settings and position. A credits service such as WorkBuddy adds a menu for the figure the bar shows.

Encoding rules:

- Each default follows the enabled services until the user edits that layout. Reads and unrelated preference changes leave its key absent. When Core imports 4.10.0 layout, component, ring or quota window settings, the shell saves the result under `compactBarConfiguration` and keeps the old keys for downgrade.
- A damaged island or taskbar configuration reads as absent. An explicitly empty layout stays empty. The expanded layout, its options and `islandDisplayPlaces` also use base64 for the Mac's UTF-8 JSON Data and fall back independently on damage.
- During migration, an empty or unknown legacy ring value means no ring. An absent key selects the automatic ring.
- `islandPlacement` holds `edge` (`Free`, `Top`, `Bottom`, `Left`, `Right`) and the collapsed bar's center as work-area fractions `x` and `y`; a docked edge fixes the coordinate across it. Notch mode keeps the last free placement. A move to another monitor saves placement and display in one edit; while a disconnected display falls back to the main one, a move saves only the placement.
- `displayID` absent, null, empty, `0` or `"0"` defaults to Main Display. Other IDs are Windows device-interface paths. A monitor without a device path is saved as `displaySelection: "specified"` with its name and position. Legacy `displaySelection` values `automatic` and `primary` both mean Main Display and survive unrelated edits.
- Follow Pointer saves `displaySelection: "followPointer"` without a display ID so older versions use Main Display. The target stays in memory. Dragging to another monitor saves the place there and keeps following.
- Open at Login is an OS registration, not a preference. Credentials and browser sessions live in their own stores.

DeepSeek keeps the original amount keys for yuan. Dollar accounts use `deepseekDailyBudgetUSD`, `deepseekWeeklyBudgetUSD`, `deepseekLowBalanceLineUSD` and `deepseekSpikeLimitUSD`. When the wallet currency changes, Settings loads the matching amounts and discards unsubmitted text.

DeepSeek budgets and balance or spike reminders accept a period or comma before one or two decimal places in an ungrouped amount. Grouped amounts still use the Windows regional format. For example, with Romanian number formatting, `12.50` and `12,50` both mean twelve and a half, while `1.234` means 1234.

Writes:

- The engine accepts up to 96 preference keys per acknowledgement. WPF omits `settingsLayoutTab`, `islandHideMode` and `islandAlertPopups` from that request and saves them locally after the engine replies.
- Every edit first waits for the engine's `validatePreferences` (3 seconds), which returns a SHA-256 acknowledgement of the payload. The digest covers the compact configuration by its own SHA-256 hash, and the reply includes Core’s normalized configuration and warnings. Edits that change collectors also wait for `configure` (15 seconds). A failed write restores the last acknowledged fields and collector configuration, and offers a restart if that rollback fails. WPF never recalculates budgets, billing, thresholds or day and week boundaries.
- Edits from all windows are serialized and written off the UI thread under a named mutex (1-second wait). The file must still match the version the session loaded, so a stale writer fails instead of overwriting another process.
- The file is limited to 60 KiB, written to a flushed temporary file and atomically replaced. Redirected paths are refused.
- A malformed file is renamed to `<original>.damaged-<UTC timestamp>` (at most three backups per file) and the app starts from defaults, telling the user once with only the backup's name. A file from a newer schema is never overwritten by ordinary edits; Settings offers **Back Up and Use Defaults**.

## Quota history storage

- Codex and Claude keep Core's `QuotaCycleCache` format, home-path hash, account-scope checks and separate provider folders. Windows supplies bounded reads and atomic replacement through `PlatformFileSystem`. Writing still coalesces over 30 minutes, writes at once on context changes, flushes at shutdown and keeps seven days.
- DeepSeek keeps `DeepSeekBalanceHistory`: eight days, bound to the billing source and credential fingerprint (changing the log home does not split it), version-1 format, 64 KiB, local credential salt.
- Damaged or oversized history and completion-acknowledgement files are quarantined with the preference backup rule and rebuilt empty. A valid cache for another account is not damage. `storageRecoveryStatus` reports only counts per store.
- A failed history write keeps live readings; Codex and Claude show a cache-write warning. Files from a newer version stay untouched until the user backs them up from Settings. Read-only diagnostics refuse that action, and maintenance only inspects.

`PreferencesPersistenceChecks`, `DisplaySelectionChecks`, `PersistentSettingsChecks`, `PreferencesResponsivenessChecks` and `WindowsHistoryPersistenceTests` cover saving every field through a real offline engine, reading it back in a new process, migration, independent writers and damaged or future files.

## Web sign-in

- Claude and DeepSeek sign in through separate Pacer-owned WebView2 profiles. No external browser profile, cookie store or account is imported.
- Before showing the site, the host records the current session's one-way fingerprint. A changed fingerprint confirms sign-in and closes the window after 1.5 seconds; an unchanged session keeps its history and workspace. A browser-process failure never completes sign-in. Navigation and a one-second timer are watched only while the window is open.
- A new session revokes old quota reads before the profile can change. Claude clears the saved organization only for a new session. DeepSeek passes an optional `webNewSession` flag; omitting it keeps the older protocol behavior.
- Sign-out cancels reads before clearing the owned profile; a failed clear stays paused.
- Claude's quota reads run in Claude's own profile, the browser that passed claude.ai's verification. Cloudflare had challenged the engine's WinHTTP client again after every sign-in (#243). How a read works:
  - The host announces `webFetch` with `setClaudeWebHost`. The engine then sends each read as a `claude.fetch` host request.
  - A blank claude.ai reader document fetches it. That document may make only the account, organizations and usage GETs.
  - The reply (`claudeFetchResult`) carries the status, `Content-Type`, `cf-mitigated`, `Retry-After` and at most 40 KB of body. The engine decodes it as its own response.
  - A host without `webFetch` keeps the engine's client. Cloud project reads still use it.
- When the host reports a completed sign-in (`resetClaudeConnection` with `signedIn`) and a challenge still comes before any read succeeds, the message names the network instead of asking for another sign-in.
- The `web` and `deepseek` presentation groups and `DeepSeekOptionPersistenceChecks` use intercepted pages and synthetic profiles.

## System notifications

The system notifications switch (`systemNotifications`, off by default) uses Windows App SDK notifications driven by Core's existing notice, attention, quota and DeepSeek policies. The current Hide Project Names setting applies at delivery, and changing it clears Pacer's notification history. If Windows denies notifications, the saved choice stays and Settings offers Open Settings.

Activation privacy rules:

- Arguments contain only a fixed action name and a random 128-bit reference. The engine keeps at most 128 references for 24 hours with hashed source and task fingerprints; no labels, paths, URLs, account identifiers or credentials.
- A reference is issued and consumed once, both committed before the action runs. The callback waits for initialization and rechecks the source, account or organization and task.
- A second COM process forwards only the reference to the running app. Top Up opens a fixed DeepSeek URL; task and Harness actions use the validated navigation routes. There is no custom URI protocol.

`NotificationRegistryTests`, `NotificationActionChecks`, `NotificationChecks`, `NotificationActivationWindowChecks` and `ReminderSettingsChecks` run in CI. For native checks, build the desktop, then publish `windows/Tests/NotificationProbe/Pacer.NotificationProbe.csproj` self-contained. The probe has its own QA identity, offline engine and synthetic content:

- `--native` checks delivery, its own history and cleanup.
- `--warm all` waits for the `--invoke-show`, `--invoke-task`, `--invoke-topup`, `--invoke-harness` and `--invoke-snooze` callbacks.
- For a cold action, run `--prepare-cold <action>` to completion, then the matching `--invoke-*`. Results go to `notification-activation.result.jsonl` beside the probe.
- `--cleanup` removes only the probe's history, registration, reference store and the SDK's path-to-AppId mapping.

Run cold checks as the interactive user outside an agent's sandboxed process tree, for example from a temporary current-user scheduled task: inside Codex's process tree HKCU is isolated and cold activation fails with `0x80040154`. Clicking real banners and changing system notification settings are not automated.

## Embedded sessions and host applications

- Codex and Claude each have a "sessions from other apps" switch (`showEmbeddedCodexSessions`, `showEmbeddedClaudeSessions`, on by default). Turning one off hides that provider's embedded families, completion cards and reminders; collection continues and hidden endings stay unread. Zotero translation sessions are always excluded.
- Host tracking uses Core's cache and bounded retries. A verified host is reused until a new launch is observed. Pending lookups pause during sleep. A bounded native process snapshot gives parent links, and each candidate is checked by PID and creation time.
- Opening a card uses its verified live host. If the host has exited, the engine may restart the captured executable or packaged app after checking its file identity, size and modification time again. It passes no transcript arguments or prompt. Executable paths stay in the engine; WPF gets a one-use navigation context. Any failure leaves the ending unread.

### Claude Desktop data folder

A Claude task without a live host opens through Desktop's `claude://code/continue` link only when the active Desktop account's `local_<UUID>` session metadata maps it. The same folder supplies the Desktop account check, the SSH and WSL mirror exclusion and `ssh_configs.json`.

- Desktop 4.23118 and later keep this data in `%LOCALAPPDATA%\Claude-Data\claude_pzs8sxrjxfjjc`, named for the package family. When that folder has a `config.json`, it is the only folder read.
- Older builds use `%APPDATA%\Claude` or the package's `LocalCache\Roaming\Claude` and `RoamingState\Claude`. A folder containing Desktop's `.user-data-left.claude_pzs8sxrjxfjjc` marker is skipped, so leftover files from another account cannot break every mapping.
- Without a verified mapping the card falls back to its host or reports that the starting app is unknown.

## Antigravity progress guide

Core supplies the steps, each step’s optional `detail` and the attention summary in `HarnessProgressGuide`. On Windows, both `newConversation` and `conversationMissedTool` occupy the step after Restart. Settings and the float show the current instruction followed by Core’s localized `example`. **Copy** copies the displayed text and briefly changes to **Copied**. The ordinary instruction has no retry detail. If the conversation missed Pacer’s progress tool, the instruction asks the user to start one more conversation and paste the same sentence. Other stages omit the example and its button. At approval, Settings shows Core’s localized step and the float its `floatTitle`; both tell the user to select option 3, “Yes, and always allow”, then click “Submit” or press Enter, and keep Core’s scope explanation.

Settings draws `picture` under the current step’s detail, or under the status line when there are no steps. Adding can show just the picture. Ready and removal have no picture. WPF must draw the docked approval card in Settings and the float using Core’s English `approvalCard` labels in both languages, as Antigravity shows it above the input box: a rounded grey panel; a lock beside the bold `title` (“Allow using this MCP tool?”); `resource` in a monospaced rounded field underneath; then the `once`, `conversation`, `always` and `no` rows numbered 1 to 4 with plain grey digits (no badges) and no separators. Row 3 is drawn selected — a light grey rounded fill, primary text — with a pulsing ring; the other rows use secondary text. Row 4 shows “No”, then `noHint` (“(tell the agent what to do instead)”) in muted text, and on the same line at the right a microphone glyph, plain `skip` (“Skip”) and a blue capsule `submit` (“Submit”) with the ↵ symbol, marked by a second ring. Both rings stay still when animations are off. The illustration is decorative; the user selects and submits in Antigravity.

Open and Restart show the float without taking focus. The float can also open automatically on the foreground window’s screen while Settings is closed. This requires an active Pacer session with Antigravity and its progress ring enabled. A new ID in `progressApprovals` takes priority when `floatPicture` is `antigravityApproval`. Otherwise, at `conversationMissedTool`, the float opens for a new `missedProgressConversation.id`. The host remembers approval IDs and missed conversation IDs separately until Pacer exits, even if the user closes the float or an ID disappears between polls.

Core clears the retry instruction when it sees an approval or a progress report. At Ready, neither trigger opens a float, and an open float shows Ready for eight seconds. The ordinary demo suppresses both automatic opens. During a restart the float displays Core’s `pendingFloat`, then follows `floatTitle` and any `floatNext` or `floatPicture` the guide supplies.

While the float is waiting on the app, it requests a connection check every 1.5 seconds. The engine also inspects the plugin when an approval ID disappears. If a setup or inspection is already running, it checks again after that operation finishes.

Core reads `%USERPROFILE%\.gemini\config\config.json` through the same bounded, regular-file, link-rejecting path as the plugin switch. The profile folder itself may belong to Administrators. In `userSettings.globalPermissionGrants`, an exact match for `mcp(codex-pacer_pacer_progress/report_progress)`, `mcp(codex-pacer_pacer_progress/*)` or `mcp(*)` in `allow` makes a configured, enabled plugin ready immediately. Any of those entries in `deny` takes precedence. An edited target falls back to readiness from a completed progress report. Only the effective permission is retained. Antigravity owns the config and keeps the grant when either Pacer switch is turned off.

The `approvalGuide` presentation group exercises both WPF surfaces with an in-memory module. The `antigravity` group also checks the guide supplied by the demo engine.

## Codex hooks

Local Codex reaches Pacer only through the shared [Codex hooks](development.md#codex-hooks); on Windows only the start differs.

- Codex runs a hook command through Windows PowerShell 5.1, so the command is `& '<Codex home>\pacer\bin\codex-hook.cmd'`. A quoted path at the start of a PowerShell command is only a string, and Codex would still record that hook as completed. Each hook start costs about 220 ms of PowerShell CPU, which is why tool events are not registered.
- `PacerInstallerHooks --prepare-codex-hook` writes the launcher and `<Codex home>\pacer\codex_hook.py` (the shared program inside the Claude hook bootstrap) and prepares the same bundled CPython as the [Claude hooks](windows-engine.md#claude-python-runtime). The launcher is ASCII: it finds the home from its own folder, reaches the runtime through `%LOCALAPPDATA%` or an 8.3 short path, discards all output and always exits 0.
- The engine installs the plugin while the Codex module is on and removes it when the module is off or Pacer is uninstalled. It runs the shared coordinator at startup, on wake, when Codex settings change and once a minute. The coordinator checks local files first. It starts Codex only for initial setup, repair, a local change, Retry or Update. While approval is pending, the engine checks `config.toml` every two seconds. Temporary failures keep the last confirmed status. See [Windows engine development](windows-engine.md#protocol).
- **Open Codex** in the Codex page's Task Monitoring row, shown while approval is pending and the Store Codex package is installed, opens `codex://settings` with a floating guide in the corner of Settings' screen: the three clicks on Codex's Hooks page, a drawing of that page with the pending count, and the shorter way from a chat. It shares its shell with the WorkBuddy guide, never takes focus, says it's done for eight seconds once the engine sees the hooks allowed, and closes after ten minutes.
- The engine exposes an opt-in update for existing seven-hook installations in its [hook status and command](windows-engine.md#protocol). On Overview and in the Codex page's Task Monitoring card, **Update** sends `updateCodexHooks`. Once the user updates the plugin, the guide follows approval of all nine hooks.
- The engine sends the approval notice once per Windows user and records it in `%LOCALAPPDATA%\CodexPacer\Notifications\codex-hooks-approval-v1`. On macOS, the `codexHooksApprovalNotified` preference serves the same purpose. The Task Monitoring row offers Open Codex or Retry when available. The sidebar and Overview flag pending approval, a required Codex update or a setup failure. The notice's `openCodexSettings` action opens the Codex page.

`test-engine.ps1 -Filter "WindowsCodexHookTests|EngineCodexHookStatusTests"` runs the launcher through Windows PowerShell in a path with spaces and Chinese characters, follows a rollout that a hook row names through `\\?\`, forward slashes or the home in another letter case, and checks the status, the collapsed-bar mark, the single notice and a failed trust read with a synthetic setup. Nothing touches a real Codex profile.

## Dot Durable Codex

`monitorDurable` is off for new profiles. The first launch after an upgrade sets it once from local Dot receipts (`durableOptInMigrated` records the decision), and the Codex page's Dot Tasks switch changes it. With the default Codex profile, each poll looks for the one `codex.exe exec-server --remote` whose parent runs from a registered Microsoft Store Codex package with that package's identity; with none or several, nothing is read. The parent is checked before the child's command line is read, and a parent that started after its child is a reused process ID. A managed copy of the CLI can identify the executor, but Pacer launches the CLI from the verified package. `DurableActivityState` turns the catalog and latest turns into tasks, as on the Mac.

The catalog and turn history use WinHTTP over TLS. Pacer checks the executor and the profile's authentication file before publishing either. The Codex **Progress Ring** switch installs or removes Pacer's local plugin. Turning it off revokes connected reporters immediately. Desktop picks up plugin changes on its next executor registration, which a Codex restart triggers. When the reporter script changes, Pacer uses a new runtime path so Store Codex can load it even if its private cache still holds an older copy.

`test-engine.ps1 -Filter WindowsDurableTests` checks the socket and packaged reporter with synthetic data. `EngineDurableTests` feeds the engine a synthetic poll. With Store Codex Desktop running a local executor, set `PACER_DURABLE_DESKTOP_QA=1` to also check executor detection and plugin setup in a disposable profile. `PACER_DURABLE_CATALOG_QA=1` checks a read-only catalog request with the current Desktop login. It prints no catalog contents.

## WSL sources

- Windows lists distributions with the [WSL commands](https://learn.microsoft.com/en-us/windows/wsl/basic-commands) and probes only distributions that are already running, as their default user. It never installs WSL, Python or a provider, and never changes a distribution's state. The feature needs an existing `/usr/bin/python3`. The setting is `monitorWSL`.
- A source is bound to the distribution, Linux user and UID, canonical home and directory identity; Codex and Claude keep separate roots. Helpers verify that identity before starting, then run the shared Core protocol. Their program arrives over bounded stdin, as for SSH, and Windows credential and environment overrides are removed. A Windows drive or another distribution's path can never become the Linux profile.
- Discovery, helpers and quota reads have owned work slots; sleep, source changes and switches cancel them. Directory replacement revokes old navigation and acknowledgements. Each provider shares one monitor for up to eight SSH and eight WSL targets.
- Claude hooks use the same installer, cache and retry rules as [SSH](windows-engine.md#claude-remote-hooks). The Linux supervisor ends the owned installer when stdin closes, without stopping the distribution.
- Quota reads use read-only Codex RPC or the shared Claude client on a bounded, owner-checked Linux file snapshot. They never borrow Windows credentials or write a credential cache, and they stay separate from the Windows account's history.
- Opening a task uses a console mode of the engine (`--wsl-terminal`) that validates the same distribution, user and root first; failure keeps the ending unread.

Tests use synthetic profiles, private helpers and intercepted transport; a real WSL lifecycle and terminal activation are not covered.

## Remote page

The Remote page lists other machines only. It draws `ConnectionPagePresentation` with `hostsOnly` (Core's `SSHHost` and `ConnectionSummary`): SSH and WSL hosts with Codex, Claude and Antigravity side by side, problems first, and No Remote Hosts when none is set up. Antigravity shows on the hosts in its own SSH list, and on other hosts only where it was found. The SSH switch stays available while any of the three modules is on. Session counts exclude a Claude source whose hooks are still being set up or failed. Each module's own tasks on this computer show in the Task Monitoring row of its page: the engine sends every enabled module's `monitoring` (Core's `ModuleMonitoring`) and Codex's `account` (`CodexAccountState`) with the module.

- A host whose connection keeps failing has its own Retry, which clears backoff for inactive helpers and refreshes discovery without restarting healthy subscriptions. A failed Claude setup has its own Retry. Quota and balance have their own actions.
- Setup buttons carry the source and its context. Removing, disabling or replacing a source invalidates old buttons, and a second retry is refused while setup runs.
- The `connection` group and synthetic Swift tests cover grouping, counts, source switches and retry ownership.
