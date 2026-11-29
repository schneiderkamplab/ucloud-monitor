# uCloud Monitor (macOS)

A little menu-bar app for the Mac that monitors **active UCloud jobs** —
including the live utilization charts (CPU / Memory / Network / GPU
utilization / GPU memory) that the UCloud web app shows on a job page — plus
a real WidgetKit desktop/Notification-Center widget and a floating glass card.
Stocks-style dashboard, liquid-glass surfaces.

## Screenshots

The menu-bar popover: live job list on the left (own runs on top), the
featured job's telemetry on the right — tabbed Stocks-style chart, live
stat grid, one-click SSH copy, a "vscode" button that opens the job in a
new VS Code window over Remote-SSH (the `ucloud` Host entry in
`~/.ssh/config` — created when missing — gets its Port pointed at the
job's live endpoint; the entry's other settings are left alone), and a
"+ time" allocation extender:

<img src="docs/screenshots/popover.png" width="560" alt="ucloud-monitor popover — job list and live utilization detail">

The desktop widget. Every size is a glanceable of your own jobs: the small
widget is one job's headline numbers, the medium pairs the live plot with
the other running jobs, the large adds the full chart and stat grid:

<p>
  <img src="docs/screenshots/widget-medium.png" width="320" alt="Medium widget — live plot and other jobs">
  <img src="docs/screenshots/widget-large.png" width="320" alt="Large widget — full chart, stats and other jobs">
</p>

Screenshots come straight from the real UI running with `--demo` — a
built-in demo mode that serves a fabricated fleet of jobs, projects and
telemetry (no network access, no real users), so the pictures show the app,
not anyone's actual workloads.

The popover footer carries a live pill for status.cloud.sdu.dk; the gear opens
Settings as a page inside the popover (back with the header chevron), and the
full status overview opens as a sheet from it. Settings cover auto-stop rules,
finish notifications, refresh cadence and which browser opens UCloud links
(system default, or a specific one — the pickers list what's installed):

<p>
  <img src="docs/screenshots/settings.png" width="330" alt="Settings page inside the popover — auto-stop rules per machine type, finish notifications, refresh cadence">
  <img src="docs/screenshots/status.png" width="330" alt="Status page overview sheet">
</p>

It is deliberately built on the same mechanisms as the UCloud platform
(web client, provider integration, CLI):

| Concern | Mechanism | Where in the UCloud codebase |
|---|---|---|
| Login token | Refresh token from the UCloud CLI config, swapped for an access token via `POST /auth/refresh` | `ucloud-cli/pkg/shared/config.go`, `provider-integration/shared/pkg/rpc/client.go` |
| Server binding | A token saved by `ucloud connect --web` is only valid for the server it was issued for | Peter's `cli-web-login` branch (`ucloud-cli/pkg/shared/config.go`) |
| Job discovery | `GET /api/jobs/browse?filterState=RUNNING\|IN_QUEUE` with the `Project` header; personal / all projects / one project | `frontend-web/webclient/app/UCloud/index.ts` (`JobsBrowseRequest`) |
| **Live utilization** | **`jobs.follow` WebSocket** (`wss://<server>/api/jobs`, subscribe `{call, bearer, payload:{id}, project}`) → log entries on the `ui`/`data` channels carry ucviz widget packets; `utilization-data` rows feed the charts | `frontend-web/webclient/app/Applications/Jobs/View.tsx` (`useJobUpdates`), `JobViz/StreamProcessor.ts`, `provider-integration/im2/pkg/ucviz` |
| Sampling semantics | Same numbers as the provider's on-machine sampler (cgroup CPU/mem, nvidia-smi) | `provider-integration/im2/pkg/ucmetrics` |

Key insight that makes the charts possible: the web app's utilization tab is
**not** served by `jobs.retrieveUtilization` (that endpoint does not exist on
production cloud.sdu.dk — it returns 404). The data streams over the
`jobs.follow` WebSocket as `ucviz` widget packets, emitted roughly every
0.3 s. `Sources/VizStream.swift` is a Swift port of exactly that client.
The auto-stop guard eats from the same dish: a second follow stream rotates
across your own running jobs (one at a time, ~45 s dwell), so idle
detection works on production even though `retrieveUtilization` does not.

## What it shows

- **Stocks-style two-pane popover**: job list on the left (your own runs on
  top, `you` chip), big detail pane on the right — tabbed live chart (CPU →
  Memory → Network → GPU utilization → GPU memory, whatever the job's `ucviz`
  emits) with Stocks-style autoscaling, and a stat grid below. Time-left chip
  in the header (orange under one hour).
- Scope picker with an **Everything** view: the personal workspace **plus**
  all your projects fetched in parallel — combined with the user filter
  (all users / only me / pick a user, built from the owners of the fetched
  jobs) that gives "all my active jobs across projects" or everyone's.
- **WidgetKit widget** ("UCloud jobs", small/medium/large): a glanceable of
  **your** jobs — the featured job's live chart plus the other running ones —
  styled after the stock Notification-Centre widgets (glass, big hero number,
  colored-dot rows, mini plot). The app decides what each size shows: click
  the **star** on any job row (yours or a colleague's — or the ★ in the job
  detail) and that job becomes **the** widget job — featured in every size,
  with its own live telemetry stream so its charts are really that job's.
  In the widget itself the chart pills (CPU, memory, network, …) are
  tappable and each size remembers its own chart — no app activation, the
  tap travels over the same loopback channel and the widget re-renders
  within seconds.
  As a fallback, long-press → **Edit Widget** pins a project/job per
  instance (the pickers list **your** jobs across all projects and every
  project you are in, independent of the app's popover scope). Unconfigured
  sizes follow the app's selection. The
  full overview lives in the menu-bar app. Add it from Notification Center →
  Edit Widgets, or right-click the desktop → Edit Widgets. Freshness: the app
  asks WidgetKit to reload after every poll (≥5 s apart) and pre-schedules a
  minute-spaced entry timeline so the countdown chips tick between reloads —
  but WidgetKit still applies its own energy budget, so chart numbers land
  within seconds, not instantly. Transport: the app serves the snapshot over
  a tiny loopback HTTP server (`127.0.0.1:47801`) — a sandboxed widget
  extension can share no file with its host on current macOS (app-group and
  temporary-exception entitlements need a provisioning profile), but outbound
  loopback HTTP is allowed. When the app is quit, the widget keeps showing
  the last snapshot it fetched.
- UCloud links open in Chrome/Chromium when installed, leaving Safari as the
  system default.
- **Finish notifications** (native banners when a job finishes — opt-in) and
  **auto-stop of idle jobs** (opt-in, off by default): two independent
  rules — one for GPU machines, one for CPU machines — each with its own
  idle-minutes choice (5 / 10 / 15 / 30 / 60, or an explicit **Off**) in
  Settings. A job counts as idle while it stays below 5 % of its allocated
  cores; on GPU machines the GPU must be quiet too. When a rule's timer
  runs out the job is stopped through the API, releasing the allocation.
- **status.cloud.sdu.dk watching**: the eScience status page is fetched and
  parsed every few minutes (it is hand-rolled HTML — no API). A pill in the
  popover footer always shows the current state; clicking it opens the full
  list — per-service levels, ongoing incidents, upcoming maintenance. The
  menu-bar label grows a ⚠ while something is wrong, and a native
  notification fires whenever the page's structural state changes (an
  incident opening, a service degrading, recovery).
- **Guided first-run sign-in** through a bundled UCloud CLI build
  (`connect --web`). The app stores no credentials of its own — it reads the
  CLI's `~/.config/ucloud/config.yaml` on every poll.
- **"+ time" extension** in the job detail: add 1 / 8 / 24 hours to a job's
  allocation via `jobs.extend` — the same call the web client's +1/+8/+24
  buttons and `ucloud job extend` make. Offered for every job that has an
  expiry; failures surface as native notifications with the provider's reason.
- **Expired-but-still-listed jobs** show a red **expired** state instead of
  a green "running", in the popover and the widget alike.

## How the widget gets its data

The menu-bar app is the single live data source (polling + `jobs.follow`).
After every poll and every stream update it writes a compact, key-free
snapshot to the shared **App Group container**
(`~/Library/Group Containers/<TEAMID>.dk.ucloud.monitor/widget-snapshot.json`,
atomic replace) and calls `WidgetCenter.reloadTimelines` (coalesced to ~12 s;
WidgetKit applies its own budget). The sandboxed extension only reads that
file in `getTimeline`. The build script derives the group id and entitlements
from the signing certificate's team automatically.

Notes on building/running the extension without Xcode (documented here so it
doesn't have to be rediscovered):

- The appex must be linked with the **`_NSExtensionMain` entry point**
  (`swiftc -application-extension ... -Xlinker -e -Xlinker _NSExtensionMain`).
  Without it `WidgetBundle.main()` returns immediately and the process dies
  silently (same failure as CodexBar #1095 on macOS 26).
- The appex **must be sandboxed** (`com.apple.security.app-sandbox`); the
  system refuses unsandboxed plug-ins. Data sharing goes through a real
  **App Group** (`TEAMID.dk.ucloud.monitor`) — inside the sandbox,
  `~/Library/Application Support` is silently remapped into the extension's
  own container, so a plain file path does not survive the boundary.
- chronod caches widget descriptors only for **Apple-issued signatures** —
  ad-hoc appexes get registered by pluginkit but silently purged
  ("purging instead … isApple? false"). The build script therefore picks up
  an "Apple Development" identity from the keychain when one exists.
- Install the app in `/Applications` (or `~/Applications`) and launch it once;
  discovery outside standard locations is unreliable. Go/no-go check:
  `pluginkit -m -p com.apple.widgetkit-extension | grep ucloud`.

## Build & run

```bash
./build.sh
cp -R build/ucloud-monitor.app /Applications/ && open /Applications/ucloud-monitor.app
```

Requires the UCloud CLI to be logged in at least once (`ucloud connect`; on
installations without the external CLI login service, `ucloud connect --web`
from Peter's `cli-web-login` branch). The app re-reads
`~/.config/ucloud/config.yaml` on every poll, so re-logging-in is picked up
live without restarting the app.

QA/demo flags: `--demo` runs the whole app — popover, widget, menu bar — on a
fabricated fleet of jobs, projects and live telemetry, touching no network
and persisting nothing (`--demo-filter=me|all|<name>` and
`--demo-select=<job id>` preset the view); `--debug-popover` opens the
popover by itself a few seconds after launch, and `--debug-settings` /
`--debug-status` additionally auto-open the Settings page / status sheet for
screenshots.

### Distributable .dmg

```bash
./release.sh   # → dist/ucloud-monitor.dmg (universal: Apple silicon + Intel)
```

When a **Developer ID Application** certificate and a notarytool credential
profile (`ucloud-notary`) are configured, the app and dmg are signed with
hardened runtime, notarized and stapled; otherwise the script falls back to
the development identity (recipients right-click → Open once). Building the
embedded onboarding CLI expects a UCloud monorepo checkout containing the
`cli-web-login` ref next to this folder — see `CLI_REF` in `build.sh`.
Without it the app still builds, but first-run sign-in is absent.

## Files

- `Sources/ConfigStore.swift` — minimal parser for `~/.config/ucloud/config.yaml`
- `Sources/ApiClient.swift` — refresh + bearer auth, `jobs.browse`, `projects.v2.browse`, `jobs.retrieveUtilization` (fallback)
- `Sources/VizStream.swift` — `jobs.follow` WebSocket client + ucviz widget-packet parser (port of `JobViz/StreamProcessor.ts`)
- `Sources/MonitorModel.swift` — polling loop, project/user scoping, featured-job stream lifecycle, own-runs-first sorting, snapshot publishing
- `Sources/StatusPage.swift` — status.cloud.sdu.dk fetch/parse (hand-rolled HTML), change digest + notification wording
- `Sources/DemoData.swift` — `--demo` mode: a fabricated fleet of jobs,
  projects and telemetry (no network, nothing persisted) for screenshots
  and UI QA
- `Sources/Views.swift` — the Stocks-style popover (list pane + chart + stat grid, adaptive glass)
- `Sources/WidgetSnapshot.swift` — compact snapshot model + App-Group file store + shared compact-view helpers
- `Widget/UCloudWidget.swift` — the WidgetKit extension (small/medium/large)
- `Sources/Main.swift` — app entry, `NSStatusItem` + `NSPopover`, the
  hand-drawn status-bar rocket, notification delegate
- `Sources/ConnectFlow.swift` — first-run onboarding: spawns the bundled
  CLI's `connect --web` browser login
- `Sources/Notifier.swift` — `UNUserNotificationCenter` wrapper
