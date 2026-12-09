# AGENTS.md

Repository guide for coding agents.

## What this is

A native macOS menu bar app, "AI Quota Studio", plus a WidgetKit extension: desktop widgets
showing quota usage for Claude Code, Antigravity and Codex. The project is **100% Swift**, with
no external scripts.

The app runs as a menu bar agent (`LSUIElement = true`): no Dock icon, a compact status popover
opens from the menu bar icon.

Percentages everywhere show **usage**, not what is left, so the numbers match `/usage` in
Claude Code.

## Language

Code, comments, logs and docs are in English. The UI is localized (English by default, Russian
available) and the language is picked in Settings, independently of the system language:

- Translations live in `Shared/Localizable.xcstrings`; the key is the English text.
- Visible strings go through `L10n.tr("…")` / `L10n.tr("… %@", arg)` (`Shared/L10n.swift`),
  which looks up the `.lproj` of the chosen language. Use `Text(verbatim:)` for text that must
  not be localized (numbers, product names).
- The app keeps the choice in its own defaults (`L10n.languageKey`, drives `@AppStorage`) and
  mirrors it to `settings.json` in the shared data directory, so the sandboxed widget renders in
  the same language. Changing it reloads widget timelines.
- Widget gallery names (`configurationDisplayName`, `description`) are resolved by the system
  in the system language — WidgetKit does not let the app choose.
- `STRING_CATALOG_GENERATE_SYMBOLS` is off: keys like "No data" and "no data" would clash.

To add a language: add a case to `AppLanguage`, add translations to the catalog and the region
to `knownRegions` in `project.pbxproj`.

## Building

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

# The app; the extension is built as a dependency and embedded into the .app
xcodebuild -project "AI Quota Studio.xcodeproj" -scheme "AI Quota Studio" -configuration Debug build

# The extension only
xcodebuild -project "AI Quota Studio.xcodeproj" -scheme AIQuotaWidgetExtension build
```

Bump `CURRENT_PROJECT_VERSION` whenever widgets change: macOS caches the widget list per build
number and may not notice a new widget otherwise.

## Releasing

`scripts/release.sh` builds a universal, ad-hoc signed Release (no `get-task-allow`), zips it,
tags `v<MARKETING_VERSION>`, creates a GitHub release and updates the cask in
`speakfo/homebrew-tap`. Bump `MARKETING_VERSION` first; `--dry-run` only builds into
`build/release/` and publishes nothing; any other argument is refused. A release that failed
halfway is finished by running the script again on the same commit: the tag on HEAD is reused,
the zip is re-uploaded, and the cask is pushed only if it changed. There is no notarization (no paid Apple account),
so the cask's `postflight_steps` strips `com.apple.quarantine` — otherwise Gatekeeper refuses to
open the app. Homebrew only requires signing and notarization for the official `homebrew/cask`.

## Project layout

The project uses Xcode 16 synchronized groups (`PBXFileSystemSynchronizedRootGroup`).
- `AI Quota Studio/` → the menu bar app
- `AIQuotaWidget/` → the widget extension
- `Shared/` → models, collectors and localization, compiled into both targets
  (`ClaudeCollector`, `AntigravityCollector`, `CodexCollector`, `CLIRunner`, `CLILocator`,
  `QuotaSnapshot`, `QuotaStore`, `QuotaConfig`, `L10n`, `Localizable.xcstrings`)
- `Config/` → signing and identifiers (`Base.xcconfig`, `Local.example.xcconfig`)
- Entitlements: only the widget has them (`Entitlements/AIQuotaWidget.entitlements`)
- Shared data: `~/Library/Application Support/AIQuota/`

## Data flow

```
AI Quota Studio (QuotaBridge, background timer with a configurable interval)
  ├─ ClaudeCollector ──→ `claude --safe-mode --no-session-persistence -p /usage --output-format json`
  ├─ AntigravityCollector ──→ `agy --print-timeout 30s -p /usage`
  ├─ CodexCollector ──→ `codex app-server`, JSON-RPC `account/rateLimits/read`
  │    └─ all locate the CLI via CLILocator and run it via CLIRunner
  ├─ QuotaStore.save ──→ ~/Library/Application Support/AIQuota/<provider>-quota.json
  │                      ──→ WidgetCenter.reloadAllTimelines()
  └─ collection error (CollectorError) ──→ …/AIQuota/<provider>-error.json,
                                           removed on success
Desktop widgets (WidgetKit, sandboxed)
  └─ QuotaStore.load reads the same files (read-only sandbox exception)
```

`~/Library/Application Support/AIQuota/` is the only storage. The app is not sandboxed and writes
there; the sandboxed widget reads it through the
`com.apple.security.temporary-exception.files.home-relative-path.read-only` entitlement.
`QuotaStore` finds the real home via `getpwuid`, because inside the sandbox `NSHomeDirectory()`
is the widget's container. Do not go back to an App Group: on macOS 15+ the group container is
only accessible when the group ID is prefixed with the app's Team ID, and an ad-hoc signed build
has none — the system silently denies access and both the menu and the widget show "No data".
Both the menu and the widget read the error file: the widget shows the reason ("agy not found", "no quotas from agy")
instead of "No data" or "data is stale". If a CLI is not found and there has never been data
for it, its card is hidden from the menu. A failed attempt also waits for the interval, so a
broken CLI is not hammered every 30 seconds.

## Codex

Codex has no `/usage` in non-interactive mode, so `CodexCollector` starts `codex app-server`,
writes `initialize` → `initialized` → `account/rateLimits/read` to stdin and kills the process
as soon as the response with `id: 2` arrives (`CLIRunner.run(input:until:)`). The request goes
straight to OpenAI and does not spend messages.

Windows are mapped by `windowDurationMins`, not by `primary`/`secondary`:
300 → `five_hour`, 10080 → `seven_day`, 43200 → `thirty_day`. Plus/Pro get 5 hours and a week,
the free plan only a month (`secondary: null`). The Codex menu card and widget build rows via
`QuotaSnapshot.codexRows`: "5 hours" is always present (without a window it is a dimmed
"not in your plan" row), longer windows only when they arrive.

## Antigravity

`agy -p /usage` prints family-wide limits ("Gemini Models" / "Weekly Limit Remaining",
"Claude and GPT models" / …) and, on top of them, limits of single models
("Gemini 4 Argon" / "Gemini 4 Argon Weekly Limit"). A single-model line names the model in the
window label; it goes to `QuotaSnapshot.models`, not `windows`, otherwise it would overwrite the
family limit. The menu card and the widget show model limits as extra rows under their family
(in the widget: medium and large, at most one per family, the most used; both switch to denser rows
to keep the height, the small one has no room). Only the text output is parsed: the app does not
ask `agy` for JSON.

## Locating CLIs

A menu bar app starts with a trimmed PATH, so `CLILocator` first checks the usual directories
(`~/.local/bin`, `~/.claude/local`, Homebrew, `/usr/local/bin`, `~/.npm-global/bin`, volta, bun),
then asks an interactive login shell (`$SHELL -l -i -c 'whence -p … || type -P …'`) — that is
how nvm installs are found. The path is cached. A CLI the login shell does not know is asked about
again only after an hour or a forced poll (the refresh button): the shell runs the user's rc files, and
a user with one CLI out of three would get two of them per poll. `CLIRunner` adds the binary's directory to PATH,
otherwise an npm script with `#!/usr/bin/env node` cannot find node.

## Signing and identifiers

No personal identifiers live in the repository. `Config/Base.xcconfig` (the project-level base
configuration) signs ad-hoc by default (`CODE_SIGN_IDENTITY = -`, no team), so anyone can build
without an Apple Developer account. It includes the git-ignored `Config/Local.xcconfig` with the
developer's own values (template: `Config/Local.example.xcconfig`): `BUNDLE_ID_PREFIX` and,
optionally, team signing. Team signing is only a convenience — with ad-hoc signing macOS ties
privacy permissions to the binary hash and asks again after every rebuild.

- Bundle IDs: `$(BUNDLE_ID_PREFIX).AI-Quota-Studio` and `….AIQuotaWidget`.
- Do not put `DEVELOPMENT_TEAM`, `CODE_SIGN_STYLE` or bundle IDs back into target settings: they
  would override the xcconfig.
- Deployment target is macOS 26.5.

`claude` runs with `--safe-mode` (no hooks, MCP servers or other customizations of the user) and
`--no-session-persistence` (no session `.jsonl` per poll). Whether this `claude` knows them is
asked once per installed version via `claude --help`; an older one is polled without them.

CLIs run with an empty temporary directory as their working directory, not `~`.
`claude` still touches `~/Documents` on start (most likely checking project paths from
`~/.claude.json`), so the first collection may trigger a "Documents folder" privacy prompt; while
the prompt is unanswered, the Claude collection times out.

## Running CLIs in the background: what not to do

When `agy` loses its silent auth it falls back to interactive OAuth and opens a Google sign-in
tab. From a background poll this looks like browser tabs popping up on their own. The trigger is
system sleep: a closed-lid laptop wakes into DarkWake for a few seconds, the timer manages to
start the CLI, the system goes back to sleep and freezes the process mid TLS handshake. Half an
hour later `agy` sees expired deadlines, decides it is signed out and calls the browser.

Hence three rules in the code — do not remove them:

1. **CLIs run only through `CLIRunner`.** It puts a stub `open` first in `PATH` (and sets it as
   `$BROWSER`), so a background process physically cannot open a tab.
2. **Wall-clock timeouts** (`wait(wallTimeout:)`). Plain `DispatchTime` stops while the system
   sleeps: a hung process lived for tens of minutes instead of 30 seconds. On timeout — SIGTERM,
   then SIGKILL.
3. **`QuotaBridge` is power-aware.** Polling happens only while the display is awake
   (`CGDisplayIsAsleep`). On `NSWorkspace.willSleepNotification` `CLIRunner.suspend()` kills
   running CLIs and refuses to start new ones until wake-up; a poll that was cut short drops its
   results instead of saving a bogus error. After wake-up no CLI starts for 20 seconds, user
   actions included, so the network can come back; `CLIRunner` enforces both at launch, so a
   poll that began before sleep cannot slip through.

`CLIRunner` refuses to run a CLI when the `open` stub cannot be created.

Diagnostics: `agy` logs are in `~/.gemini/antigravity-cli/log/`. The tell-tale chain is
`keyringAuth: timed out after 10s` → `silent auth failed` → `triggering interactive OAuth` →
`consumerOAuth: starting OAuth flow`.
