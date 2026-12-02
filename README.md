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

- **Menu-bar status** — live 5h / 1w usage bars, next-reset countdown, plan
  type and credit balance at a glance.
- **Auto-resume** — when the 5h window resets, CodexReset automatically sends
  "继续" to the conversations you've checked. Nothing is pre-selected: tick the
  paused conversations you care about (or hit "select all"), or add any other
  conversation from the full list.
- **Browse all conversations** — every project and its conversations are listed
  (grouped by project, archived and sub-agent threads filtered out). Check any
  conversation, even one that isn't paused yet, to have it resumed too.
- **Double-click to jump** — opens the conversation in Codex via its deep link.
- **Usage history timeline** — each 5h window reset is recorded automatically,
  so you can see the exact time usage recovers every day.
- **Detects pauses for you** — conversations stopped by
  `usageLimitExceeded` are found automatically, with their recovery time shown.
- **CLI mode** — `--query` prints usage, `--continue <thread_id>` resumes one
  thread from the terminal.

### How auto-resume works

Most reliable first:

1. **Local app-server (preferred)** — CodexReset discovers a Codex CLI
   (`CODEX_CLI_PATH`, `~/.local/bin/codex`, the ChatGPT.app bundle, Homebrew,
   npm, or PATH) and starts a private app-server instance sharing the same
   `CODEX_HOME`. It never kills app-server processes owned by Codex or other
   agents.
2. **Legacy control socket** — if an older Codex build exposes
   `~/.codex/app-server-control/app-server-control.sock`, CodexReset reuses it.
3. **GUI fallback** — if the local protocol cannot take the thread, it
   deep-links into Codex, focuses the input box, pastes your command and sends
   it with **⌘Enter** (requires **Accessibility** permission, optional).

## Requirements

- macOS 14+
- The [Codex desktop app](https://openai.com/codex/) (this is a companion, it
  doesn't bundle Codex itself)
- Xcode command line tools for building (`xcode-select --install`)

## Install & run

### Build

```bash
git clone https://github.com/boyso/codex-reset.git
cd codex-reset
swift build -c release
```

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
  Privacy & Security → Accessibility) so the GUI fallback channel can type into
  Codex. This is optional: the local app-server channel does not need it. The
  panel shows a live "Accessibility" status so you know when it's granted.
- Use `./install_launchagent.sh` to start the app at login without a terminal.
  Its log is written to `~/Library/Logs/CodexReset.log` with user-only
  permissions.

### CLI only

```bash
.build/release/CodexReset --query                    # usage + paused threads
.build/release/CodexReset --continue <thread_id>     # resume one thread now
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
| Command sent | panel `指令` field (default `继续`) |
| Which conversations | checkbox list in the panel |
| Codex CLI path | `CODEX_CLI_PATH` env var; otherwise auto-discovered |
| `CODEX_HOME` | env var overrides `~/.codex` (advanced) |

CodexReset never writes `~/.codex/config.toml`.

## Privacy

- CodexReset reads only **local** files (`~/.codex` state and history
  databases, opened with `SQLITE_OPEN_READONLY` + `PRAGMA query_only`) and talks
  to Codex's local app-server over loopback or a Unix socket.
- It does not read `auth.json`, does not write `config.toml`, and never kills
  app-server processes by command-line pattern.
- No data leaves your machine. No account, no telemetry.

## Building the .app icon

`Resources/generate_icon.py` turns a transparent-background/irregular
`logo.png` into a proper `AppIcon.icns` (center-padded to a square canvas,
LANCZOS scaling). Replace `logo.png` and re-run `./make_app.sh`.

## Contributing / disclaimer

PRs and issues are welcome. This project was reverse-engineered from local
behavior and may break when Codex updates — please open an issue with the
error and version. Use at your own risk; automated "继续" will consume usage in
the normal way within your plan.

## Local adaptation notes (2026-12-03)

This local branch keeps the Chinese UI and integrates the verified parts of
upstream PRs #3 and #4:

- PR #3: latest-turn-only pause detection, per-failed-turn deduplication
  persisted across restarts, selected-chat persistence, opt-in idle-sleep
  prevention, and regression tests.
- PR #4: removed the startup `pkill -f "app-server --listen"` that could kill
  Codex or other agents' servers; cleanup is now limited to the child process
  owned by this manager.
- Additional local fixes: launchd-safe Codex CLI discovery (including
  `~/.local/bin/codex` and the ChatGPT.app bundle), read-only SQLite access,
  bounded reconnect/backoff, request timeouts, WebSocket handshake validation,
  `SO_NOSIGPIPE`, AppleScript argument passing, and private log location.
- PR #5 was reviewed but not merged: its English-only UI and forced dark theme
  conflict with the requirement to preserve the Simplified Chinese interface
  and native macOS appearance; its reliability changes are already covered by
  #3/#4.

## License

[MIT](LICENSE) © 2026 BOYSO
