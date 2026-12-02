# CodexReset

<img width="1280" height="258" alt="image" src="https://github.com/user-attachments/assets/766c58f1-5264-469b-b641-bfe8787caefa" />

**An app that keeps Codex on the job.**

A tiny macOS menu-bar companion for the **Codex** desktop app. It watches your
5-hour / 1-week usage windows, detects conversations that were paused because
you hit your usage limit, and **automatically resumes them with “继续” (or any
command) the moment your usage is back** — so you never have to babysit the
"upgrade / try again at HH:MM" wall again.

> Not an official OpenAI product. CodexReset is an independent, open-source
> utility that only talks to the local Codex app on your own machine.
>
> This is [HuYang-oss's fork](https://github.com/HuYang-oss/codex-reset) of
> [boyso/codex-reset](https://github.com/boyso/codex-reset). See
> [ATTRIBUTION.md](ATTRIBUTION.md) for upstream, PR and fork credits.

---


<img width="2048" height="1218" alt="image" src="https://github.com/user-attachments/assets/c4ddef65-c347-40ff-8487-13db60605e76" />




## Why

When a Codex session hits its usage cap, Codex pauses the active conversation
and says something like:

> You've reached your usage limit. Upgrade your plan or top up to continue, or
> try again at 13:18.

Usage resets on a rolling **5-hour window**, and every paused conversation has
to be manually continued by switching to it and typing "继续". If you run
several agents/projects at once, that's a lot of babysitting.

**CodexReset does it for you.**

## Features

- **Menu-bar status** — remaining 5h / weekly quota, next-reset countdown,
  backend permission state, plan type and credit balance.
- **Safe auto-resume** — only after the backend explicitly reports ordinary
  usage as allowed, confirmed by two independent reads. Checked conversations
  whose latest turn failed with `usageLimitExceeded` are resumed once per
  failed turn; new quota cycles can resume again.
- **Goal-aware** — reads `goals_1.sqlite` read-only and resumes a
  `usage_limited` Goal through Codex's official `thread/goal/set` app-server
  method. Paused/blocked/complete/budget-limited Goals are not auto-resumed.
- **Verified delivery** — every send is recorded per failed turn. A timeout or
  ambiguous result becomes `uncertain` and stops automatic retries; it never
  falls through to GUI for the same attempt.
- **Local-first transport** — owns a private `codex app-server` over stdio.
  No localhost listening port, no `pkill`, and only this child process is
  terminated on quit or reconnect.
- **GUI fallback, last resort** — only when the app-server clearly did not
  submit, the target chat title is unique and verified, the screen is unlocked,
  Accessibility is granted, and the composer is empty. A non-empty draft is
  never overwritten or submitted. Delivery is confirmed from the history
  DB/rollout before the chat is marked handled. `--gui-preflight` reports the
  current window/composer/draft state read-only.
- **Native multi-line command editor** — full-width, 3–4 lines by default,
  grows with content up to a cap then scrolls internally; automatic wrapping,
  multi-line paste, Chinese IME, Enter for newline, autosave, and Clear /
  Reset-to-default. Standard ⌘A/C/V/X/Z and ⇧⌘Z work in both the editor and
  search field through a native Edit menu and the responder chain.
- **Search and selection** — search titles/project paths; selections persist
  across restarts; manual continue, stop-this-round, custom command.
- **Light/dark native UI** — Simplified Chinese interface, adaptive palette,
  no forced appearance.
- **Local logs and history** — 5h window timeline; JSONL activity logs under
  `~/Library/Logs/CodexReset/` with 7-day retention and user-only permissions.
- **CLI mode** — `--query` prints usage, quota permission and paused threads;
  `--continue <thread_id>` resumes one thread from the terminal.

### How auto-resume works

1. **Runtime discovery** — resolves the desktop app bundle via Info.plist and
   `Contents/Resources/codex-cli/codex-package.json`, and the CLI from
   `CODEX_CLI_PATH`, `~/.local/bin`, ChatGPT.app, Homebrew, npm, or PATH.
2. **Quota gate** — `ordinaryUsageAllowed` is authoritative. Reset times and
   percentages are only display hints; `rateLimitReachedType`,
   `spendControlReached`, individual limits and all `rateLimitsByLimitId`
   buckets must also be clear. Auto-resume waits for a second independent read.
3. **Goal + conversation** — a `usage_limited` Goal is activated with
   `thread/goal/set`; then `thread/resume` + `turn/start` run through the
   private app-server.
4. **Receipts** — a successful `turn/start` is a server receipt; GUI sends
   require a new user message in the history DB or current rollout. An
   unconfirmed/ambiguous result stops automatic retries instead of sending a
   duplicate.
5. **Bounded recovery** — at most one initial send plus three retries per failed
   turn, with a 30-second verification interval. State is persisted.

## Requirements

- macOS 14+
- The [Codex desktop app](https://openai.com/codex/) and/or a Codex CLI
- Xcode command line tools for building (`xcode-select --install`)

## Install & run

### Build

```bash
git clone https://github.com/HuYang-oss/codex-reset.git
cd codex-reset
./test.sh                              # Swift Testing suite
INSTALL_DIR="$PWD/build" ./make_app.sh # build the .app with the working SDK
```

On a Command Line Tools-only Mac the default SDK (27.2) is missing SwiftUI
macro plugins, so `swift build` alone may fail. `make_app.sh` / `test.sh`
automatically use the 26.5 SDK when present.

### Use as a menu-bar app (recommended)

```bash
./make_app.sh              # builds & installs /Applications/CodexReset.app
./install_launchagent.sh   # (optional) auto-start at login via LaunchAgent
```

`make_app.sh` automatically uses the macOS 26.5 Command Line Tools SDK when it
is present. The newer CLT 27.2 SDK does not ship the SwiftUI macro plugin, so
`@State`/`@AppStorage` would fail to compile; set `CODEXRESET_SDK` to override
the SDK explicitly.

Then click the menu-bar icon to open the panel. Optionally:

- Give **CodexReset** Accessibility permission (System Settings →
  Privacy & Security → Accessibility) only if you want the GUI fallback. The
  local app-server channel does not need it. Ad-hoc re-signing changes the
  code identity, so re-grant after replacing the app.
- Use `./install_launchagent.sh` to start the app at login without a terminal.
  The LaunchAgent's stdout goes to `~/Library/Logs/CodexReset.log`; structured
  activity logs go to `~/Library/Logs/CodexReset/activity-*.jsonl`. Both are
  user-only.

### CLI only

```bash
.build/release/CodexReset --query                    # usage + paused threads
.build/release/CodexReset --continue <thread_id>     # resume one thread now
.build/release/CodexReset --gui-preflight            # read-only AX/composer diagnostic
```

## Keep Mac awake while a selected task is pending (opt-in)

In Settings (gear icon), turn on **Prevent sleep while waiting** / **等待恢复时防止睡眠**.

- When auto-continue is enabled and a **checked** conversation's latest turn has failed with `usageLimitExceeded`, CodexReset temporarily prevents macOS **idle system sleep** while awaiting quota recovery.
- It also holds the activity while a checked conversation is executing a turn (including after an automatic resume), to avoid going to sleep midway through the task.
- As soon as no checked task is awaiting quota or running, or you deselect the chat, disable auto-continue, turn off the option, or quit the app, the activity is released. State is rechecked every 30 seconds.
- **Off by default.** This may drain the battery more quickly. It does not keep the display on, stop lid-close or manual sleep, or protect against battery depletion.

The setting does not change system-wide macOS sleep preferences; it uses a temporary per-process activity.

## Configuration

| Setting | Where |
|---|---|
| Auto-resume on/off | panel toggle `用量恢复后自动继续` |
| Prevent idle sleep while selected tasks wait/run | Settings gear → `等待恢复时防止睡眠` (off by default) |
| Command sent | panel `指令` multi-line editor (default `继续`); Enter inserts a newline; auto-saved |
| Clear / restore default command | buttons below the multi-line editor |
| Which conversations | checkbox list; selection persists across restarts |
| Search | search field above the tabs (title or project path) |
| Stop this round | button appears while a recovery batch is running |
| Editing shortcuts | ⌘A/C/V/X/Z, ⇧⌘Z via the native Edit menu |
| Codex CLI path | `CODEX_CLI_PATH` env var; otherwise auto-discovered |
| `CODEX_HOME` | env var overrides `~/.codex` (advanced) |
| Activity logs | `~/Library/Logs/CodexReset/activity-*.jsonl` (7 days, 0600) |

CodexReset never writes `~/.codex/config.toml`. An empty command is never
sent; the panel disables “Continue Now” and auto-resume stops until a command
is entered or the default is restored.

## Editing shortcuts

CodexReset is an `LSUIElement` menu-bar app, so it has no nib main menu. It
installs a native application + Edit menu (`Undo`, `Redo`, `Cut`, `Copy`,
`Paste`, `Delete`, `Select All`) and makes the popover key when opened. Menu
key equivalents travel through AppKit's responder chain to the focused
`NSTextView`/field editor; there is no global keyboard listener, event tap, or
private API. The multi-line editor itself is a native `NSTextView` inside an
`NSScrollView`.

## Privacy

- CodexReset reads only **local** files (`~/.codex` state, history and
  `goals_1.sqlite`, opened with `SQLITE_OPEN_READONLY` + `PRAGMA query_only`)
  and talks to its own Codex app-server over stdin/stdout. There is no local
  TCP listener.
- It does not read `auth.json`, does not write `config.toml`, and never kills
  app-server processes by command-line pattern.
- Logs may contain chat titles and project paths; they stay local with 0700
  directory / 0600 file permissions. No data leaves your machine. No account,
  no telemetry.

## Building the .app icon

`Resources/generate_icon.py` turns a transparent-background/irregular
`logo.png` into a proper `AppIcon.icns` (center-padded to a square canvas,
LANCZOS scaling). Replace `logo.png` and re-run `./make_app.sh`.

## Contributing / disclaimer

PRs and issues are welcome. This project was reverse-engineered from local
behavior and may break when Codex updates — please open an issue with the
error and version. Use at your own risk; automated "继续" will consume usage in
the normal way within your plan.

## Fork changes (2026-12-03)

This fork keeps the Simplified Chinese UI and native appearance. It integrates
the verified parts of upstream PRs #3 and #4, plus targeted fixes from fork
review:

- PR #3: latest-turn-only pause detection, per-failed-turn deduplication,
  selected-chat persistence, opt-in idle-sleep prevention, regression tests.
- PR #4: removed the startup `pkill -f "app-server --listen"`; cleanup is
  limited to the child process owned by this manager.
- Fork review: PR #5 was not merged (English-only/forced dark, old PR #3 core).
  Ideas were selectively adapted from ryoma-oss (Goal state, rollout receipts),
  censujiang (screen-lock awareness, bounded retry), EdgarZhong (stdio
  transport, quota semantics), and arthurglaizal (remaining quota, search).
- Local architecture: owned stdio app-server (no localhost port), runtime
  discovery via `codex-package.json`/Info.plist, read-only SQLite, structured
  `ordinaryUsageAllowed` quota gate with two reads, official Goal activation,
  delivery receipts, bounded retry ledger, uncertain-send stop, screen-lock
  deferral, search, persistent selection, stop-this-round, remaining-quota UI,
  adaptive light/dark palette, and 7-day local JSONL logs.

### Verification status

- `./test.sh`: 23 Swift Testing tests pass (quota gate, Goal reader, retry
  ledger, receipts, search, logs, runtime discovery, client timeout).
- Isolated end-to-end: real `codex app-server` stdio, synthetic thread,
  `usage_limited` Goal -> app `--continue` -> Goal active and `turn/start`
  confirmed; temp CODEX_HOME removed afterwards.
- Launchd-like environment: discovered `~/.local/bin/codex` (0.173.0), read
  live quota, desktop bundle `com.openai.codex`, Goal status; existing Codex /
  VS Code / exec-server PIDs unchanged.
- Process recovery: killed the app's own app-server child; it reconnected with
  a new child; quitting stopped only its own child. Other PIDs unchanged.
- UI: light and dark panel/settings screenshots verified with quota-limited
  and normal states.
- `--gui-preflight` found the ChatGPT window and exactly one composer; on a
  non-empty draft it reported `wouldRefuseDraft=true` without clicking or
  typing. This verifies the GUI safety gate, not GUI delivery.
- Targeted real-keyboard test on an isolated test app (identical binary,
  `CGEvent.postToPid` so events cannot reach another app):
  multi-line editor passed ⌘A/C/V/X/Z, ⇧⌘Z, Enter-newline, multi-line paste,
  Chinese text insertion, auto-save, Clear/Reset and relaunch restore; search
  field passed the same standard shortcuts. 12-line paste grew the editor to
  the 132 pt cap (internal scroll).
- Installed verification: launchd starts the app, quota reads succeed, checked
  chats and command persist across replacement, and an empty command blocks
  sending. CodexReset has no `config.toml`-writing path.
- **Not yet live-verified:** an actual quota reset resuming a real task; GUI
  fallback delivery to a real disposable chat; lock-screen deferral on a real
  lock; weekly reset; multi-day resource use.

### Known caveats

- Ad-hoc signing changes the code identity; macOS may require re-granting
  Accessibility after each rebuild. The core app-server path does not need it.
- Goal rows are read read-only; if `goals_1.sqlite` is temporarily unreadable,
  automatic recovery stops rather than guessing. Objective text is not stored.
- The app-server path writes the resumed turn to the same thread/rollout. If the
  desktop has the chat open, Codex may hold the writer lock; the app then uses
  the GUI fallback (if safe) or stops. When the desktop has it closed, reopen
  the chat to see the new turn.
- GUI fallback is a last resort. It verifies the front-window title before
  input and requires a local receipt, but it still uses a coordinate click into
  the composer; live validation on a disposable chat is required.
- Automatic screen-lock prevention is intentionally not implemented. The app
  only detects locks and defers GUI input.
- Replacing an ad-hoc-signed build can invalidate its Accessibility grant.
  Re-grant it from the panel if GUI fallback is needed. A stable local signing
  certificate would avoid repeated re-grants but is not enabled by default.
- An empty command is deliberately not sent; use the multi-line editor's
  “Reset” button to restore the localized default (`继续` / `Continue`).
- Rollback: keep a copy of the previous app and LaunchAgent before replacing;
  ad-hoc re-signing may require re-granting Accessibility.
- launchd may not have the same login-keychain access as a terminal launch.
  When `~/.codex/auth.json` exists, the private app-server is started with
  `-c cli_auth_credentials_store="file"` (process argument only; no
  `config.toml` change). This is required for quota reads under LaunchAgent on
  the tested configuration.

## Credits

CodexReset is based on [boyso/codex-reset](https://github.com/boyso/codex-reset)
(MIT, © 2026 BOYSO). This fork also credits the upstream PR authors and the
reviewed forks/projects listed in [ATTRIBUTION.md](ATTRIBUTION.md).

## License

[MIT](LICENSE) © 2026 BOYSO; fork modifications © 2026 HuYang-oss.
