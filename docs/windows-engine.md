# Windows engine development

The root `Package.swift` builds `PacerEngine` and its Windows adapters. The WPF host is described in [Windows shell development](windows-shell.md), the installer in [Windows installation](windows-installation.md). The Mac app builds from `native/Package.swift`; see [development](development.md#continuous-integration) for its tests and CI.

## Build and test

Use Windows x64 with the Visual Studio C++ build tools and a Windows SDK. `windows/toolchain-lock.json` pins Swift, the .NET SDK, Windows App SDK, WebView2 and the minimum Windows build (19041). `setup-swift.ps1` installs the pinned, verified Swift toolchain under the ignored `output/toolchains` when needed.

```powershell
./scripts/windows/setup-swift.ps1
python scripts/windows/check-contract.py
python scripts/windows/test_contract.py
./scripts/windows/test-engine.ps1            # -Filter <suite> runs one suite
./scripts/windows/build-engine.ps1 -Configuration release
```

- Builds stage an immutable source snapshot outside OneDrive and reuse an isolated SwiftPM cache under the temporary directory. `output/windows/engine-location.json` records the snapshot, cache and configuration; the executable is `<scratch>/x86_64-unknown-windows-msvc/<configuration>/PacerEngine.exe`.
- Parallel worktrees should set `PACER_WINDOWS_SCRATCH_PATH` so one build cannot replace another worktree's test executable or resources.
- Toolchains outside the worktree are named with `PACER_SWIFT_ROOT`, `PACER_WINDOWS_SDK_ROOT` and `PACER_DOTNET_ROOT`.
- Each checkout keeps its own .NET CLI home in `output/dotnet-home`. `environment.ps1` sets `DOTNET_ADD_GLOBAL_TOOLS_TO_PATH=0`, so a first build in a new worktree no longer adds that home's `.dotnet\tools` folder to the user `PATH`. Dozens of such entries made the user `PATH` too long for the Visual Studio developer shell, and engine builds then failed to find `vcruntime.h`.
- SwiftPM's native build system prints deprecation and `debug` symlink notices; those are build-tool notices, not compiler warnings. CI fails on compiler warnings in both the test and build logs.

In x64 release builds, Swift 6.4.2 can copy the return address from and to slots 16 bytes too high when an async function uses a frame pointer and tail-jumps to a function with more stack arguments. The Platforms workflow checks the engine and both adapters, including cached builds. To check one locally, run `python scripts/windows/check-async-calls.py <path-to-PacerEngine.exe>`. If it reports a wrong copy, move heavy work into a synchronous helper or reduce the arguments to fit in four registers, then rebuild and check again. The check reads x64 only. ARM64 passes eight arguments in registers instead of four, and its builds have not been examined for this.

## Protocol

The engine speaks bounded newline-delimited JSON on stdin and stdout. Requests carry `protocolVersion: 1`, an `id` and a `method`. `initialize` supplies the enabled providers and source roots; `shutdown` closes owned work. New fields must be optional so existing DTOs stay compatible. The host serializes stdin writes. Once a frame starts, its writer keeps the pipe until the newline is delivered. A caller's timeout can abandon the reply immediately. A transport failure, or stdin that accepts nothing for 60 seconds, closes the engine before another command can use a partial frame.

- Never save live protocol bodies: they carry task display metadata. Diagnostics and acceptance records exclude credentials, account identity and private task content.
- The optional `hello.harnessModules` lists extra module IDs supported by the engine. A host that understands them sets `supportsHarnessModules` on `initialize`. Without that exchange, both sides keep the original three modules on protocol 1.
- At startup, on wake and once a minute, Windows compares the local hook installation with its last verified fingerprint. A match reports `running` without starting Codex or the installer helper. A transient error keeps the last confirmed state for that target. With no confirmed state, the engine sends `settingUp`. While approval is pending, the engine checks the trust file every two seconds and asks the coordinator to verify a change. Spool and rollout events update tasks independently of hook status. Each failed or inconclusive attempt adds one line to `Diagnostics\codex-hook-failures.jsonl` beside the host's `CrashLogs` folder, capped at 64 KB. A line holds only the time, stage, category, JSON-RPC code, attempt and elapsed milliseconds.
- `codexHooks.updateAvailable` is true only while a seven-hook installation is running and the installed Codex supports both compaction events. Codex trusts the whole hook file, so ordinary setup and `retryCodexHooks` preserve those seven hooks. Send `updateCodexHooks` with no parameters to install all nine. The engine rejects the command when the update is unavailable. After the update, `codexHooks.pending` counts every installed hook awaiting approval. See [Codex hooks](development.md#codex-hooks) for capability detection and first setup.
- While configuration suspends task projection, the engine holds at most four DeepSeek browser requests. Cancellation, a new binding, sleep and shutdown clear them.
- DeepSeek web replies include `normalUSD`, `bonusUSD`, `alertEnabledUSD` and `alertBoundUSD` alongside the yuan fields. The native account bridge also takes `alertBoundUSD`. Core chooses the wallet. Its `currency` and `symbol` apply to the displayed amounts.
- `configure` sends `dailyUSD` and `weeklyUSD` in `deepseekSettings` and `lowLineUSD` and `spikeLineUSD` in `reminderSettings`. The fields without a suffix keep their yuan values. The wallet supplies budget suggestions, `settings.pricingNote`, automatic placeholders and reminder help.

`installHistoryPricing` takes a local `path` and the lowercase hex `sha256` of the whole signed file verified by the host. The engine reads a regular file up to 256 KiB plus 256 bytes, checks its hash and applies Core’s price table rules. The result gives the active `revision` and a `status` of `installed` or `current`. A `current` reply includes `bundled: true` when the build’s own table has caught up with the file, so the host can discard that saved copy. Read, hash and validation failures return `pricingUnreadable`, `pricingChanged` and `pricingInvalid` respectively.

### Quota components

WPF sends `useQuotaComponents: true` with every `projectCompactBar` request. A fresh profile omits the layout and options. For migration, the shell supplies the 4.10.0 settings, enabled providers and current readings. It saves the returned `configurationJSON` under `compactBarConfiguration` and passes it back as `configuration`. Each instance has a lane ID of the form `quota:<uuid>`. Its component contains the `quota` drawing and number entries. The editor uses `quotaServices` for service names, availability and periods.

| Action kind | Fields |
| --- | --- |
| `addQuota` | The reply identifies the new instance in `addedQuota`. |
| `quota` | Set `component` to an existing instance ID. Use `field` and `value` to edit `track` (`one` or `two`), `show` (`ringAndNumber`, `ringOnly`, `numberOnly`), `number` (`remaining`, `pace`) or `numberFrom` (`first`, `second`, `alternate`). For `service` and `period`, include the row in `offset` (0 or 1) and a provider ID or period (`5h`, `7d`) in `value`. |
| `shared` | Set `field` to `paceTick` or `lowColor` and `value` to the string `"true"` or `"false"`. |
| `option` | Set `field` to `multiRing`, `multiCore`, `endMark`, `statusShow`, `statusWidth`, `rateMeasure`, `firstOutput`, `clockShow`, `warningStyle` or `warningLimit`. The string in `value` contains a JSON literal, including the quotes for a string option. The other options keep their saved values. |
| `singleTask` | Set `value` to `stage`, `count` or `percent`. |
| `icons` | Set `value` to `single` or `separate` for the taskbar. The island ignores this choice. |

`hide`, `move` and `shift` accept instance IDs. `restore` replaces the configuration with the standard one for the enabled services. Core rejects the whole request for an unknown instance or edit field, an invalid row, or a value it cannot read, including an option literal of the wrong type or an unknown choice.

The wallet context's `budgetWindow` carries the budget chosen by `deepseekRingPeriod`, with the other budget as fallback. The optional `credits[].hasReading` distinguishes a startup placeholder from a credit response whose percentage is unavailable. A placeholder remains eligible when Core migrates automatic rings.

## Shared Core and platform boundaries

- `PacerCore` owns provider parsing, state, projections and lifecycle policy: source versions, work slots, the two-second host-scan cadence, sleep and wake order, and the 650 ms cleanup budget. Hosts run platform IO and connect native timers and power events.
- `PacerMacSupport` supplies Mac IO. `PacerEngineSupport` (`windows/EngineSupport`) supplies Windows IO and protocol assembly; Win32 calls live under `windows/Native`. Core cannot depend on either host target.
- Both packages compile the whole `native/Sources/PacerCore` directory, so a new Core file enters both builds; there is no Windows source list. Claude clients, metadata parsing and DeepSeek scripts compile from the Core files; there is no generated Swift copy.
- Windows adapters implement Core's file, process, executable, installation, credential and localization ports. A file's identity is its volume plus its full file ID.
- Windows keeps its named mutex and activation channel, named-pipe authentication and writer proofs; the Mac keeps Unix sockets, kevent and the flock singleton.
- Both platforms run the full `PacerCoreTests` target. Mac-only IO tests live in `PacerMacSupportTests`. Synthetic Python programs take their arguments from temporary files so the Windows command-line limit cannot drop coverage.

The platform contract (`windows/platform-contract.json`, checked by `check-contract.py` in CI) scans every Core source and rejects host imports and platform or business conditionals. Only `FoundationNetworking` and `CoreGraphics` may appear in a conditional import, and only as the import. It also checks package identity, dependency pins, native resources and target wiring, and pins the digests of the Mac shipping files and release scripts (`protectedFiles`), so changing one of those needs a contract update in the same change. Windows CI also compiles a forbidden Windows-type reference with the real Core compiler command and expects it to fail.

## Task history

The engine stores the installation key, manifest and UTC day shards in `%LOCALAPPDATA%\CodexPacerIsland\History`. The directory inherits access from Local AppData. Windows checks ownership and rejects reparse points and hard links. When reading an original log, Windows permits a junction at the selected home and verifies the open file's identity and final path.

`EngineRuntime` owns `EngineHistory`, which binds Core's recorder to the readers of all enabled modules at startup, on source changes and on wake. Disabling a module or changing its source retires its ticket and flushes the store. SSH and WSL readers attach through the shared remote factory. A WSL connection supplies the distribution name for all tasks with that host digest, including earlier ones. History falls back to `WSL` if the name is unusable. The modules in `HarnessRegistry.localHarnesses` get theirs through `LocalHarnessMonitor.record`, before each `start`. Only quota readings with windows enter task history. A reading kept on screen after Antigravity closed is not recorded again.

Sleep and quit cancel the delayed read, drain readers, retire tickets and flush within the cleanup deadline. Twenty seconds after the last bind, Core reads local logs for gaps between readers. After three unsuccessful attempts the next binding counts the gap as lost and keeps the recovered records. Reconnecting helpers read missed remote activity. Ordinary demo and read-only diagnostics have no recorder.

### History queries

Protocol 1 takes one object under `params.history`, even for an empty request. Commands still fit in 64 KiB. The host must allow 8 MiB plus the envelope for a History result and enforce the separate 1 MiB snapshot limit. Use integer Unix milliseconds for dates and decimal strings for revisions. Missing optional fields are absent. Treat service lists and readings per service as open sets. [Synthetic replies](../windows/Tests/Fixtures/History/replies.jsonl) use method names as correlation IDs, with `.poll` for unchanged results.

| Method | Slot | Request and result |
| --- | --- | --- |
| `historyFormats` | — | Fetch once per launch for the language, locale, decimal and group separators and ICU date patterns. |
| `historyStats` | stats | Send period (week, month or year), optional anchor, metric, grouping, axis and optional service, project and host filters. Returns Core’s `overview` with all metrics, groupings and both axes, plus display names. |
| `historyQuota` | quota | Returns `allowances` from today’s independent analysis, `now` and display names. |
| `historyTasks` | tasks | Send range, sort, offset and filters. Returns the interval, page, totals, running rows, choices and names. A missing machine clears that source filter and sets `sourceDropped`. |
| `historyTitles` | tasks | Resolve omitted titles of the last list page. Search and export match titles already resolved for this list. |
| `historyTask` | task | Send id, day, optional last, the list’s `range` for a span, provider/project/host filters, optional agent, offset and reuse. Returns a page when present, places, running state and names, and for a running task `activity`, its row's ID in the snapshot. Reuse keeps the same task snapshot across agents and request pages. A poll after a write passes that snapshot to Core’s `taskAnalytics` to replace only the changed shards. |
| `historyTaskText` | task | Resolve the last task’s title, commands and agent names. Set `refreshNames` to force another lookup. |
| `historyOverview` | overview | Send the previous tag if available. Returns island cards, endings and today’s totals. Without a recorder it still returns island rows with `connected` false. |
| `historyRecords`, `historyRetention` | records | Read retention and choices in days, with an optional `issue` of `unsaved`, `newer` or `damaged` in priority order. Setting `days` stops import before changing retention. |
| `historyEstimate` | records | Returns an optional `import` row. One observer sends `historyImport` frames at most four times a second until the page leaves, sleep or quit. |
| `historyImport` | — | Send action `start` or `stop`. Start returns immediately. Estimate again after stopped or failed, then start to continue. A temporary log read failure returns `stopped` with a `failures` count. |
| `historyExport` | — | Send the displayed interval, list filters and absolute save path. The parent must exist. The worker writes Core’s task CSV atomically. |
| `historyClear` | — | Clear all services and drop page state. |
| `historyLeave` | — | Send a page name in `slot`. Cancels its work and drops its state. Leaving the last page releases Core’s decoded day cache. |

Snapshot tasks, island task rows and delegated runs carry `speedMode`. A subagent line uses `row.speedMode`. Overview cards, branch lines and endings, task rows, agents, request details and Stats model rows use the same integer field. The values are 0 for unspecified, 1 for Standard, 2 for Fast and 3 for Ultrafast. Stats groups replies with no recorded speed under Standard and returns adjacent rows for each model's modes.

`historyTasks` and `historyExport` accept an optional `speedMode` to match the main conversation's latest reply. Omit it to include all modes. An unknown value returns `invalidCommand`.

The list’s `slot` filter is a Monday-based hour of the week (0–167). List and task reads accept `since` and can return only `revision` and `unchanged`. The list watches the preceding 48 hours and the task watches from its start, both through one second after now. Sample revisions before reading so a concurrent write causes another read. A new read cancels just that slot. Title and text requests queue behind the read they complete. A source, home, enabled module or Hide Project Names change invalidates cached results, as do Clear, sleep and quit. Read afresh on wake.

The runtime captures the island’s presentation and links, owns the work tickets and writes whole frames in order. Detached work reads, projects and encodes each value once. The slot generation guards publication. Never log payloads, paths, lookup text or underlying errors. Bad inputs return `invalidCommand`. History errors are `historyUnavailable`, `historyCancelled`, `historyReadFailed`, `historyWriteFailed`, `historyExportFailed` and `historyTooLarge`. Only Formats and Overview work without a recorder.

Use `machines`, `models` and `providers` for display. Keys are host digest, provider/model and provider ID respectively. A service with several weekly quotas has them in `quotaGroups`, in order, and its quota rows carry `group`. Key quota data by service and group. Stats sends `undivided` and `undividedValues` for rises without a device split. Subtract those and the local share from the corresponding totals to get other devices. `mixedVendors` lists the services whose models come from several vendors, which color each model on its own. The store’s digests are 22 unpadded base64 characters. Core encodes task transport as 0 (local), 1 (SSH) or 2 (WSL), while display machines use `ssh` or `wsl`. The engine ignores project and machine filters when names are hidden, skips text and machine lookups, empties folders and removes identifying places. For a hidden remote row whose island ID contains the host, match its opaque ID to the snapshot link’s `context` to open it.

DeepSeek usage and extra cache costs carry either `cny` or `usd`. The spending series identifies the same currency in `unit`. A currency change refreshes open History pages.

Core’s page models keep their original JSON. In `usage.tokens`, total tokens add read, write, input and output. The hit percentage uses only `splitRead` and `splitInput` when both exist (zero for a zero denominator). API dollars add `api.read`, `api.input` and `api.output`. Show a positive sum only when `api.unpriced` is at most 2% of total tokens. Apply the same rule to positive `share.points` using `share.unpriced` and `share.tokens`. In a task’s time split, combine generation, first output and model into a single model time if model exceeds 10% of their sum. Otherwise include model in generation.

Request Overview only while visible and uncovered, every two seconds and after relevant snapshots. Each request makes one pass. Live pages follow writes and changed tasks or quota prices. Today refreshes on a write after a minute, at midnight or three seconds after the active set changes. Missing texts get up to three attempts at least ten seconds apart. The tag excludes the clock. A matching tag returns only `tag` and `unchanged`. The icon uses island row glyph and progress fields, with tone `provider`, `secondary`, `attention`, `danger` or `paused`. All History times, including icon times, are milliseconds.

For offline UI tests, launch with `--demo --reference-fixture --history-fixture <absolute folder>`. Use an existing private temporary folder. The reference clock is fixed at 1800000000000 ms in GMT. The real recorder uses its `store` child. Only import and lookup use the children named after a module's ID (`codex`, `claude`, `workbuddy-ai`), and `antigravity-cli` for agy. A child’s `quota.json`, a `QuotaSnapshot` as JSON, stands for the account that is signed in. The quota pages need it, because they show only the readings of a verified account. Import checks the first record’s timestamp because a test can create a file after the fixed clock. No live readers start. The engine refuses provider profile and app data directories, their descendants and reparse points.

## Time zone

Foundation on Windows reports GMT as the current zone. The host passes the user's zone at launch: its IANA name (`--time-zone`), chosen for the Windows "Country or region" where one Windows zone covers several (Hong Kong within China Standard Time), and always its current UTC offset (`--time-zone-offset`). The engine sets the name as `NSTimeZone.default`, or the offset when Foundation can't load the name. With "Adjust for daylight saving time automatically" off, the host passes only the offset, since Windows then keeps standard time all year. The zone is read once per engine launch.

`Calendar.current` and an unzoned `DateFormatter` follow that default; `TimeZone.current`, `TimeZone.autoupdatingCurrent` and a `Date.FormatStyle`'s own zone stay GMT. Core therefore formats dates only through `L10n.format` and `L10n.date`, which take the zone from the calendar, and names the user's zone with `L10n.timeZone`. `LocalTimeZoneFormattingTests` rejects a bare `.formatted(` or `TimeZone.current` in Core. The reference fixture runs in GMT.

## Antigravity

Antigravity 2.35.2 installs an unsigned Electron application and an unsigned language server. The engine and desktop look for the app in the current user's Google Antigravity uninstall entry, the current user's protocol registration, then `%LOCALAPPDATA%\Programs\antigravity\Antigravity.exe`. They verify the fixed drive, regular files, product and company version strings, and the bundled `resources\bin\language_server.exe`. The desktop starts the verified executable with no arguments. The guide asks the main window to close before reopening it.

Antigravity leaves old hub files behind on Windows. The engine lists up to 4096 directory entries and checks the 32 most recently modified hub candidates. Exactly one of those candidates must pass verification. Its file must have one link and belong to the current user. Before binding, the engine verifies the process user, image path, creation time and ownership of the IPv4 loopback listener. Each request checks the hub stamp and process creation time. Each WinHTTP POST connects directly to that listener and has two seconds to finish, including reading the bounded, uncompressed response.

The `quota` projection follows the group saved in `harnessQuotaGroups` under the descriptor's defaults key. Gemini is the default. The optional `groupedQuota` snapshot and quota alerts cover both groups. The desktop uses `modules[].quotaGroups` for the picker and `quotaDashboard.providers[].groupWeeks` for each weekly reading and its available history. `applicationInstalled` tells the desktop whether it can offer Open Antigravity or Get when only the data folder remains.

On Windows, Antigravity's "Keep in menu bar" (Settings, Application) starts off, so closing its last window quits the app and its language server. When the hub goes away, the engine keeps the last reading instead of retiring it. A new hub's coordinator shows it until it reads its own value or reports an error. With no hub at start, the engine restores the newest saved reading for the data folder (`QuotaHistoryStore.restoreLatest`, at most a week old). The reading ages like any other quota and shows as late after ten minutes. While the module is on, the engine watches `%APPDATA%\Antigravity\app_storage.json`, which Antigravity replaces by renaming. Only the string `"true"` under `runInBackground` counts as on; a missing file or value means Antigravity's Windows default, off. `modules[].keepsRunningInBackground` carries the value, and Settings shows its guide row while it is `false`. The value is `nil` when the app is not installed or the module is off; a file that can't be read, such as during Antigravity's own write, keeps the last value. `--demo-antigravity` projects `false`.

Restart Antigravity to load its Pacer plugin. If its reporter still holds the plugin directory open during removal, the engine retries each minute and when the desktop reports that Antigravity has exited. The profile folder itself only has to be a plain folder, since Windows often gives it to Administrators or SYSTEM; `.gemini` and everything below it must belong to the current user.

The engine also reads the agy CLI's `%USERPROFILE%\.gemini\antigravity-cli`. `WindowsAntigravityLocalHost.cliHolders` uses `WindowsProcessOwnership.writers` to find an `agy.exe` that holds a conversation's database or its root's presence lock open for writing; that writer's process also supplies the terminal a click returns to. If the database's writers cannot be read, the turn's liveness stays unknown.

SSH hosts read Antigravity's SSH list from `%APPDATA%\Antigravity\app_storage.json` through `WindowsAntigravityAppSettings.sshDestinations`. The host helper and the progress plugin setup run through `WindowsSSHServices`, as Codex and Claude hosts do; a command longer than the process command-line limit goes through `WindowsSSHInvocation` on stdin, which the helper also reads for interval changes. The engine passes the ring to the monitor from `scheduleLocalHarnessProgress` and before a monitor starts. Clicking an SSH host's Antigravity App task carries `sshHost` in the navigation plan so the desktop activates the verified running Antigravity window titled `(SSH: <host>)` when open, falling back to opening Antigravity with no arguments if no matching SSH window is open. A host's agy task reports `remoteAntigravityCli` when clicked, and the desktop shows its message.

## WorkBuddy

WorkBuddy (the China build, data in `%USERPROFILE%\.workbuddy`) and WorkBuddy AI (the international build, `%USERPROFILE%\.workbuddy-ai`) are separate modules. Like the other services, each is automatic: it turns on when Pacer finds its app or its data folder, and its own Settings page or the Module Library turns it off. The app is found in `%ProgramFiles%` or `%LOCALAPPDATA%\Programs`, or in a folder the user chose while installing it, through the `workbuddy://` or `workbuddy-ai://` handler it registers (HKCU, then HKLM). Pacer opens it only from a local drive, by its own executable name, with Tencent's signature. Pacer opens `workbuddy.db` read-only when the WAL and SHM are present. Set `WORKBUDDY_CONFIG_DIR` or `WORKBUDDY_AI_CONFIG_DIR` to an absolute path in Pacer’s environment, or choose a folder in the module's Settings page, to use a different directory. The account snapshot limits reads to the signed-in user. The query checks the 512 most recently inserted session rows and follows observed sessions by primary key. Pacer can miss an older session resumed outside those rows.

WorkBuddy AI 5.9.4 wrote both a reply and a manual stop as `completed`. Pacer checks the same turn in the local transcript to distinguish completion, cancellation and a pending question. It keeps task metadata, not the text of prompts, replies or answers. A completed or interrupted turn can remain in the inbox; a baseline read does not send an alert. The default profile can open an exact conversation through the signed WorkBuddy app.

A running task shows its stage like the other modules (starting, thinking or a tool), never the cloud icon that cloud polls use. The transcript holds a model response only once it ends. WorkBuddy's HY models think for 2.5 to 3 minutes before their first step, so `WorkBuddyRunLog` reads the stage live from WorkBuddy's process logs, `logs/<date>/<name>__<32 hex digits>.log`. A task's process is named after the task's folder, and WorkBuddy's own new-task folders are named by date and time; `__workbuddy_cli_host` also runs tasks, so every such log is read. It reads only the `[SessionRunStateMachine] transition` lines: session, event, state, whether a tool is named, and the local time at the start of the line. That time follows the system region's format: `[2026年11月15日 下午10:05:20.514]` on a Chinese Windows, `[11/15/2026, 1:54:39 PM.902]` on a Mac with US formats. The reader takes the numbers in order, with the four-digit year first or third. It uses a 12-hour clock when the text says AM or PM, and when day and month could swap it picks the reading nearer the file's last write. The time is read in `Calendar.current`'s zone, which follows the [zone the host passes at startup](#time-zone); Foundation's `TimeZone.current` is GMT on Windows. Without a readable time, a line takes the file's last write. It follows the eight newest logs written in the last 15 minutes, today's and yesterday's, lists them again at most every 5 seconds, and reads what they appended during the monitor's 1-second check. A new stage triggers a refresh; other log lines don't. A state from before the turn started is ignored. Without the log, an open tool call means a tool and anything else means thinking.

A tool call that writes a file holds the whole file, and WorkBuddy appended 342 KB in three seconds while writing a web page. The transcript reader catches up on up to 32 MB of new lines and parses lines up to 8 MB. A first read, or a larger gap, starts at the latest request: it searches back for `"startsNewUserRequest":true` in raw bytes, up to 32 MB. Before 11/15 a burst over 256 KB restarted the reader at the last 256 KB, past the request that opened the turn. The row then lost its turn: no ring, model or speed, and "Awaiting usage".

WorkBuddy settings and Overview can show context and credits for the latest session. Account credits come from the WorkBuddy site after the user signs in through Pacer’s own WebView2 profile. The host reads the account independently of the local task monitor. The task progress ring is on by default (a module listed in `disabledHarnessProgress` has it off): it adds the local MCP tool and its reporting rule, and the user trusts the tool once in WorkBuddy, guided by the card on the module's Settings page. A percentage appears after WorkBuddy calls the tool and records a successful reply for that turn.

## Log paths longer than MAX_PATH

`PacerEngine.exe` embeds an `asInvoker`, `longPathAware` manifest, as does the desktop. File ports and directory watches convert absolute drive and UNC paths to extended Win32 paths only at the IO boundary; canonical URLs, source identities and saved paths keep their normal form. A folder watch reports only entries created, removed or renamed in that folder, like the Mac's vnode watches; appends to a log are seen by that file's own watch, so activity elsewhere under `~/.claude` or `~/.codex` wakes nothing.

`WindowsFileSystemTests` and the desktop's `LongPathChecks` cover paths beyond 260 characters. Known limitation: the whole app has only been run with `LongPathsEnabled=1`.

## HTTP through WinHTTP

On Windows, FoundationNetworking's URLSession keeps one worker thread busy for as long as a response stays open: libdispatch re-signals a libcurl socket write source each time it is armed, and `_SocketSources` cancels it only when libcurl removes the socket. Claude's cloud message streams stay open (up to four project and six thread streams) and cloud polling sends up to 16 requests every 30 seconds, so the engine uses WinHTTP's asynchronous API instead, through `WindowsHTTPStream`. Claude's quota reads go through the host's private browser when it offers them ([web sign-in](windows-shell.md#web-sign-in)); WinHTTP remains their fallback.

| Client | Used for | Limits |
| --- | --- | --- |
| `WindowsClaudeCloudStream` | `GET` on `https://claude.ai` message-stream paths only | 4 MiB line limit, eight-line buffer, 60 s idle, 24 h total |
| `WindowsHTTPClient` | Claude web usage, Claude cloud polling, Claude OAuth usage for WSL profiles | Claude web usage: 30 s request, 33 s total, 32 MiB body; cloud polling: 12 s and 15 s. Claude OAuth usage: 30 s and 33 s, 2 MiB |

Rules both clients keep:

- No redirects are followed; a redirect is returned as the response. Cookies, stored or default credentials and caches are off. Headers that could start another line are rejected.
- Each request has a dedicated thread waiting on WinHTTP events, started through `WindowsThread`, which closes the thread handle at once. Foundation's `Thread` never closes the handle `_beginthreadex` returns, which leaked one handle per request.
- EOF is confirmed by a read. Fixed-length bodies are checked against the encoded byte count, so an early disconnect fails even when the prefix is valid JSON. The memory bound applies to decoded bytes.
- Proxies come from `https_proxy` or `all_proxy`, honoring `no_proxy`. Direct connections and plain HTTP proxies use WinHTTP directly. SOCKS4, SOCKS4a, SOCKS5, SOCKS5h and HTTP proxies with credentials go through `WindowsProxyRelay`, a loopback proxy started for one request that accepts only that request's host and port. TLS stays end to end. A failed proxy request is never retried directly.
- Only HTTPS proxies and proxy values WinHTTP cannot express keep the URLSession path and its CPU cost. DeepSeek balance reads still use URLSession; they run only with a DeepSeek key and finish within seconds.

`WindowsClaudeCloudStreamTests`, `WindowsHTTPClientTests`, `WindowsRemoteControlHTTPTests` and `WindowsProxyRelayTests` run loopback requests through the real WinHTTP path and assert that an idle open stream, a pending request and an idle relayed stream each use less than 10% of one core. `WindowsURLSessionCompatibilityTests` covers the remaining URLSession path.

## Child processes

Helper commands run through swift-subprocess 1.0.2; launching a task's host application uses `CreateProcessW`.

- Short commands (WSL list and probes, SSH probes, Codex progress setup, Claude hook setup) use `WindowsSubprocess.capture`. It bounds stdout and gives the child two `NUL` descriptors that the engine opens once.
- Do not pass `.none` input or `.discarded` output on Windows. swift-subprocess then opens `NUL` through the C runtime on every run and never releases the descriptor; the 30-second WSL discovery once exhausted the runtime's 8,192 descriptors in about 15 hours and stopped the engine. `WindowsSubprocessTests` checks that captures keep no descriptors.
- Long-running helpers (Codex app-server, SSH and WSL helpers) stream `.sequence` output through `WindowsCodexProcess`.
- Codex hook setup and trust checks, progress reporter registration, and Dot plugin setup allow 30 seconds for each app-server reply. The first request can include a cold start or a network call.

### WSL discovery

WSL monitoring starts disabled. The desktop applies the one-time opt-in migration before it initializes the engine. The Remote page can check the installed distributions even when monitoring is off. The engine validates that at least one is installed before it accepts an enable request.

While monitoring is on, Pacer watches the current user's WSL registrations and refreshes the installation list when they change. It starts helpers only in running distributions. If a helper disconnects, Pacer rechecks its route before reconnecting it. Other helpers in that distribution can keep reporting unless their own route changes or the distribution stops. Unread completions stay when a distribution stops and are removed when it is unregistered.

Pacer checks the running list once a minute if it cannot watch the registry or if any of the first eight installed distributions still lacks a route for an enabled provider. That includes stopped distributions, missing Python, and providers whose configuration directories do not exist yet. The fallback reuses the installation list while the watch is working and normally probes each incomplete profile at most every five minutes. Registration changes, a restart, a disconnect or a manual refresh can trigger an earlier probe. WSL discovery does not refresh the Remote Control directory.

After sleep, a distribution's clock can lag behind Windows. Discovery compares the time reported by each probe with the interval Windows spent running it, allowing five seconds on either side. A clock outside that interval keeps the same one-minute fallback armed for that distribution. When its offset changes by more than five seconds, Pacer reconnects its activity helpers on the verified routes so History gets fresh handshakes. Once the clocks agree, all enabled routes are verified and the watch is working, streams and registration notifications take over.

## Writers of a session file

Host tracking, opening a task and the Codex Desktop source binding ask which processes hold a session file open for writing. The Desktop source binding rechecks a granted thread's proof at most once a second and retries a denied thread after 2, 2, 2, then 300 seconds, or at once when a follow names its owner. `WindowsFileOwners.c` asks Restart Manager for candidates, captures each one's handle table with `PssCaptureSnapshot`, and compares the file identity of every handle with write access.

Always request `PSS_CAPTURE_HANDLE_NAME_INFORMATION` with the basic information. Windows 10 (through at least build 19045.7725) clears the capture's name buffer only when names are requested and otherwise leaves stale stack pointers there, which can crash the engine in `ntdll.dll`. Windows 11 and CI clear it either way, so they cannot show the fault. The fix has not been run on a Windows 10 machine. `WindowsProcessOwnershipTests` checks that the capture reports names.

## Crash reports

When the engine stops on an unhandled exception, a damaged heap or `abort()`, `CrashReport.c` writes `%LOCALAPPDATA%\CodexPacer\CrashLogs\engine-crash-<identifier>.txt`. The desktop gives each engine start its own identifier with `--crash-log-id`, `--crash-log-directory` and `--app-version`, so a reused process number cannot mix two starts. After the engine's output ends, the desktop's `EngineCrashLog` appends the exit code and running time, or writes the whole report for a fail-fast exit. The ten newest reports are kept.

Reports are meant to be attached to public issues, so they hold a fixed set of fields and no free text:

- Pacer and Windows versions, the exception and faulting address, and the stack and modules as file names with offsets, plus each module's link time, image size and symbol identity.
- No memory contents, register values, paths, arguments or environment. The stack walk stops at a frame outside every module.
- From Swift's error text only the kind, module, file name and line are kept (as `swift:`); the message and the runtime's printed stack are dropped.

The handlers do only what a damaged process still can: the file is opened at install time and marked for deletion, text is built in static storage without the heap, locale or loader lock, and the stack is unwound from the faulting registers. A vectored handler catches heap corruption and a `SIGABRT` handler catches `abort()`, because Windows skips the unhandled-exception filter for both.

```powershell
PacerEngine.exe --crash-log-directory <existing folder> --diagnose-crash access-violation   # or fatal-error, abort
python scripts/windows/symbolize-crash-report.py <report> [--binaries <folder with this build>]
```

The symbolizer fetches Microsoft's symbols by the identities in the report and reads the engine's own modules from `--binaries`. `WindowsCrashReportTests` crashes the real engine each way; `EngineCrashLogChecks` covers the desktop's part.

## Heap below 2 GB

Swift 6.4.2 keeps either a string's UTF-16 length or a pointer to its breadcrumbs in one word of the string's storage, and reads any value up to `Int32.max` as a length ([swiftlang/swift#92199](https://github.com/swiftlang/swift/pull/92199)). Windows places a process's heap far above 2 GB only while both bottom-up and high-entropy address randomization apply to it. With either turned off in Exploit Protection, the heap starts a few megabytes up. The length of a non-ASCII string of 64 UTF-8 bytes or more then becomes a heap address once its breadcrumbs exist, and Foundation stops the engine with `0xC000001D` in `NSString.getCharacters` (`Foundation.dll+0x103785` in 4.5.1). The first such string is usually a path under a user folder with a non-ASCII name, while the engine looks for `codex.exe`.

The desktop's `EngineLaunch` asks Windows which randomization applies (`GetProcessMitigationPolicy`), for itself and then for the engine it started. Where both forms apply, the engine starts through `Process.Start` as before. Otherwise the desktop creates the engine suspended, reserves every free region below 2 GB in it with `VirtualAllocEx(MEM_RESERVE, PAGE_NOACCESS)`, and resumes it. Windows creates the process heap when the first thread runs, so no heap block can lie below the limit. The reservation takes address space only, no memory.

- The guard covers the engine the desktop starts. `PacerInstallerHooks.exe`, `PacerWindowsBridge.dll` inside the desktop and the engine's console modes (`--ssh-terminal`, `--wsl-terminal`) are not covered. The fix is on Swift's `release/6.4.x` branch and in no release up to 6.4.2; a pinned toolchain that has it covers them too.
- `PacerEngine.exe --diagnose-low-addresses` prints `heap high` or `heap low` and checks the lengths in that process.
- `EngineAddressSpaceChecks` clears `IMAGE_DLLCHARACTERISTICS_HIGH_ENTROPY_VA` in a copy of the engine outside the build, which gives it the low heap on any machine, and runs it with and without the guard: `dotnet run --project windows/Tests/DesktopTests/Pacer.DesktopTests.csproj -- --address-guard-only <PacerEngine.exe>`.

## SSH sources

Windows reads hosts already saved by Codex or Claude, with the shared discovery, route keys, activity monitors and shutdown deadline. Claude Desktop routes come from `ssh_configs.json` in the [active Desktop data folder](windows-shell.md#claude-desktop-data-folder); the selected Claude home's `settings.json` can override them.

- **Setting:** Monitor Tasks on SSH Hosts uses the Mac key `monitorSSH` (absent means on). Turning it off closes owned helpers. Sleep and exit close stdin and use the shared 650 ms cleanup deadline.
- **ssh.exe:** `%SystemRoot%\System32\OpenSSH\ssh.exe` first, then absolute PATH entries. Routes resolve through bounded `ssh -G` output.
- **Connection policy:** `BatchMode=yes` and `StrictHostKeyChecking=yes`; password prompts, host-key updates, local commands, agent and port forwarding and connection sharing are off. Pacer never edits SSH config or `known_hosts`. A host without access stays unavailable until the user sets access up.
- **Commands:** the shared collector command travels in a bounded, length-prefixed stdin frame that a small remote Python bootstrap reads before running it. This avoids the Windows command-line limit without writing a helper to the remote host.
- **Opening a task.** Official Codex SSH tasks on the default profile try Codex Desktop (`codex://threads/<UUID>?hostId=...`) when installed. If Windows cannot launch the link, the desktop requests `prepareCodexSSHResume` once with the original context. The engine checks that the task and SSH route are still current before returning a terminal token. Other profiles, embedded sessions and machines without Desktop use the terminal directly.
- **Terminal resume.** The `--ssh-terminal` mode of `PacerEngine.exe` revalidates the base64 token's route and UUID before launching SSH with a TTY in Windows Terminal or a normal console. Codex runs `codex resume <UUID>` using PATH, then the first executable in the user-local directories, then the highest numeric nvm version containing Codex. Claude uses the shared `ClaudeRemoteResume` program. Neither supplies a prompt.

### Claude remote hooks

Reachable Claude sources use Core's `ClaudeRemoteAutoSetup` and `ClaudeRemoteSetup`, sharing the installer, digest cache and scheduler with WSL.

- Setup needs an existing remote Claude home, preserves user hooks, wraps the previous status-line renderer and respects telemetry conflicts. The adapter digest controls upgrades.
- A failed attempt waits 30 minutes or a manual retry, on one sleeping timer. Core limits setup to 15 seconds. Disabling, source replacement, sleep and quit cancel it; late results are discarded.
- The bounded version-1 cache (`claudeRemoteSetupDigests`) holds only validated SSH aliases and digests. Losing it only makes the idempotent installer check again.
- Snapshots carry `claudeRemoteSetups` rows (`sourceID`, opaque `context`, `configured`, `inFlight`, `canRetry`, optional `message` and `retryAt`). `retryClaudeRemoteSetup` takes the row's `sourceID` and `context`; the caller can never supply a host or command.
- Read-only diagnostics and demo never install hooks.

`WindowsSSHTests` and `WindowsClaudeRemoteTests` use a synthetic SSH executable and disposable remotes. They do not cover a real host, Windows Terminal TTY resume or remote sleep and reconnect.

## Claude Python runtime

The package ships the official CPython embeddable runtime for its architecture, so Claude hooks and the status line never depend on a user Python, PATH or the Store alias. Using Python lets Windows run the unchanged shared `claude_hook.py` with the same event, ownership, quota and privacy rules as the Mac. Telemetry stays on the engine's loopback HTTP server.

**Pins.** `windows/InstallerSupport/Resources/python-runtime-lock.json` (x64) and `python-runtime-lock-arm64.json` hold the version, URL, SHA-256, publisher and signed files. The build checks the ZIP hash and the Python Software Foundation Authenticode signatures and writes a per-file manifest. The official ARM64 archive carries an x64 `vcruntime140_1.dll`; `prune-arm64-runtime.py` removes it from the staging copy after confirming nothing references it. To take a security update, update both lock files from the official release, then rerun the shared tests, `test-claude-runtime.ps1` and the installer lifecycle test. Pacer never downloads a runtime at run time.

**Location.** The first time the local Claude module is on, the runtime is deployed to `%LOCALAPPDATA%\CodexPacer\ClaudeRuntime\<version>-<first 12 hex digits of the ZIP SHA-256>\`, shared by every Claude home. Moving the app or using the portable ZIP does not change commands already written. The Codex progress reporter uses the same package under `CodexProgressRuntime`, with its own ownership.
- For Codex, the folder name also carries the first 12 hex digits of the reporter's SHA-256. Store Codex can prefer a private AppData copy at the previous path, so a reporter change needs a new path.
- WorkBuddy trusts a command by its path and arguments, so its reporter lives in the Python-only folder and is replaced in place. Python reads the script and closes it before it runs, so a running reporter doesn't block the replacement. A Pacer update then keeps WorkBuddy's trust; only a new Python pin changes the command.

**Ownership.** The root and each version folder carry a `.pacer-owned.json` marker; an unmarked non-empty folder is never taken over. Files are checked by handle for owner, reparse points and hard links before any write or truncation. The owner must be the current user's SID, or BUILTIN\Administrators only when the token is elevated with that group enabled.

Codex and WorkBuddy can prepare the runtime at the same time after an update. The Windows mutex has a 30-second timeout. The engine gives the helper eight seconds to prepare a reporter. Every ten minutes the engine retries Codex and local harness progress setups that still have a `failed` status.

**Hook command.** Claude Code runs hooks through Git Bash, or PowerShell when Git Bash is missing, so the command is chosen in this order:

1. Unquoted absolute paths (`C:/.../python.exe -S C:/.../pacer/hook.py hook C:/...`) when the paths contain no spaces or shell characters.
2. Otherwise 8.3 short paths, when the volume provides safe ones. Pacer never changes volume settings.
3. Otherwise the system PowerShell (`-File`, found through the system directory, `RemoteSigned` for that process only) with a thin forwarding script. This adds about 150 to 400 ms per hook event, and Settings says so; group policy can still block it.

Old `cmd.exe /D/C` wrappers are migrated, because Git Bash can rewrite `/D` into `D:/`. The user's original status line runs through `CLAUDE_CODE_GIT_BASH_PATH`, then Git for Windows' standard location, then the system PowerShell, never through cmd.exe. It keeps byte-exact stdio and a 10-second timeout.

**Limits.** Local drive paths only. Paths with control characters or any of `` " $ ` % ! ^ & | < > `` are refused; spaces and Chinese are fine. Commands are capped at 7,000 UTF-16 units. The root records at most 128 Claude homes.

**Upgrades and removal.** A new runtime goes to a new folder. Old versions are removed file by file only when no recorded home's settings or saved status line still references them; invalid or unreadable configuration keeps them. App start, the module switch and home changes trigger one asynchronous install or removal with a 5-second deadline and a retry in Claude settings. Turning the module off removes the current home's entries; quitting keeps them. Demo and read-only engines never install hooks. Uninstall is described in [Windows installation](windows-installation.md#uninstall-and-data).

`test-claude-runtime.ps1` uses synthetic stdin, isolated `HOME`, `CLAUDE_CONFIG_DIR` and `LOCALAPPDATA`, and a PATH without Python. It covers each command tier with Bash and PowerShell (timing five hook calls per tier), ownership, concurrency, lock timeouts, privacy, repair, moving the app and cross-home uninstall. CI also runs `check-claude-shell.py` from PowerShell and Git Bash before compiling, because Git Bash gives new files a different default owner. Hooks copied by hand into unrecorded homes are not found, and ARM64 devices are not tested.

## Idle CPU checks

Idle work must be driven by events or deadlines, never by polling. Valid data, deadlines and business refreshes still wake the app; do not disable them to improve an idle number.

| Target | Limit (percent of one core) |
| --- | --- |
| Engine with empty provider homes | ≤ 1 |
| Shell, collapsed, unchanged data | ≤ 1 |
| Shell, expanded, unchanged data | ≤ 2 |
| Shell, hidden or covered by an opaque fullscreen window | ≤ 0.5 |

Engine with empty homes, for at least 120 seconds. CI runs this; it also changes the Codex source and checks a bounded shutdown:

```powershell
python scripts/windows/check-engine-idle.py --engine <engine-path> --output output/windows/engine-idle.json
```

Engine against real provider homes, read-only (`--read-only-diagnostics`: no quota clients, browser sessions, hooks or persistence; only numeric counters are recorded):

```powershell
python scripts/windows/check-engine-idle.py --engine <engine-path> --seconds 300 --real-data --output output/windows/engine-real-idle.json
```

The script cannot sign in to Claude on the web, so the WinHTTP paths are covered only by the loopback tests above. A signed-in engine that falls back to URLSession holds about one full core while idle.

Shell, in a screen slot of its own: build `windows/Tests/BackdropTests/Pacer.BackdropTests.csproj` in Release, then run `python scripts/windows/check-shell-idle.py --probe <probe> --output <new folder> --seconds 300 --appearance classic|liquidGlass --snapshot <synthetic snapshot>`, optionally with `--states collapsed expanded hidden covered`. CPU is read only at the start and end. Process CPU excludes DWM and GPU work.

The engine compares snapshots at display precision: clock-derived percents and the wallet hand at 0.1, amounts at 0.01, and a reading's reference time not at all, so a source callback that changes nothing visible sends no frame. Codex Desktop is looked for by checking that its `codex-ipc` pipe exists (without connecting) before any package query or connection; a closed Desktop costs one lookup per discovery tick. Provider installation is detected at most every ten minutes, and at once when settings change.

`QuotaScheduleChecks`, `IdleSchedulingChecks`, `OcclusionPolicyChecks`, `OcclusionSchedulingChecks` and `EngineSnapshotEmissionTests` guard the idle rules in CI. The shell's rules are in [Windows shell development](windows-shell.md#idle-rendering).

### Measuring the Windows worker pool

Use Python 3.14 or later and an engine folder containing its runtime DLLs and resource bundles. Run each build separately. These commands measure ambient wait-chain latency, observe a process by PID, run a local workload, and check idle CPU with an empty profile.

```powershell
$engine = 'windows/Desktop/bin/Release/net10.0-windows/Engine/PacerEngine.exe'
python scripts/windows/check-engine-census.py --probe
$enginePid = Read-Host 'PID of the engine to observe'
python scripts/windows/check-engine-census.py --pid $enginePid --output output/issue-327/observed.json
python scripts/windows/check-engine-census.py --engine $engine --output output/issue-327/workload.json
python scripts/windows/check-engine-census.py --engine $engine --scenario idle --seconds 90 --warmup 5 --output output/issue-327/idle-windows.json
python scripts/windows/check-engine-census.py --engine $engine --scenario heavy --seconds 90 --warmup 5 --output output/issue-327/heavy-windows.json
python scripts/windows/check-engine-idle.py --engine $engine --isolated --output output/issue-327/idle.json
```

The workload starts a new engine in read-only diagnostic mode, with a temporary profile, AppData and provider homes. The first scan starts with 32 synthetic Codex rollouts. The fixture updates one rollout, a DeepSeek log and the WorkBuddy and Antigravity SQLite databases every three seconds. SSH, WSL and Durable are off. The develop engine binds Claude's shared telemetry port even in diagnostic mode, so both builds omit Claude here. `WindowsTelemetryTests` exercises its sockets on a private ephemeral port.

The sampler reports one-second intervals. By default the average covers minutes 1 through 11 after launch. CPU percentages use one logical core as the denominator. The Windows 6.4.2 binary runs the manager loop on the user-interactive overcommit root. The sampler attributes its CPU only when one candidate thread survives the whole window. It also recognizes a separately named manager root. `managerKernelMsPerSecond` includes the thread's other kernel work.

`managerEverySecondPeakPercent` gives the highest percentage of one core the manager spent in the kernel in every sample of any 5, 10 or 20 consecutive one-second intervals, including warmup.

With `--engine`, `processKernelPeakPercent` gives the highest process kernel CPU over complete 2, 4, 6, 10 and 20 second windows. The two series start at process launch and receipt of the first snapshot. These peaks include the warmup. The probe reads cumulative kernel time about every 250 ms and at the first snapshot, and interpolates between readings. `processKernelSamples` keeps the readings in 100 ns ticks. A null peak means the run was too short for that window.

The idle scenario starts with empty homes. The heavy scenario seeds 256 Codex rollouts, 256 DeepSeek turn frames and 256 sessions in each SQLite database before launching the engine. It then updates all four providers every 250 ms. The JSON holds counts and timings only.

`namedRootWorkers` counts threads named for the six non-overcommit QoS roots, including idle workers. `byNamedRootWorkers` gives the time spent at each observed pool size and the corresponding manager CPU cost. Queue occupancy and individual census calls require a trace. The JSON also records first snapshot and first task times, memory, shutdown, and gaps between snapshots. The ambient probe times nine WCT calls on a sleeping thread in the probe process.
