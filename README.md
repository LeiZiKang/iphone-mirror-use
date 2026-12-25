# iphone-mirror-use

**English** | [简体中文](README.zh-CN.md) · [Website](https://leizikang.github.io/iphone-mirror-use/) · [Changelog](CHANGELOG.md)

**Fast, non-intrusive background macOS iPhone Mirroring and Mac / iOS-on-Mac automation for AI agents.**

Built in native Swift for macOS 14+ (`ScreenCaptureKit` + Apple `Vision` + `Accessibility` + `CGEvent.postToPid`), `MirrorUse` lets Antigravity, Claude Code, Codex, and Cursor operate iPhone and Mac apps in the background — without hijacking your cursor, stealing keyboard focus, or letting agents clobber your Mac clipboard.

> **Interactive Web Demo & Changelog:** https://leizikang.github.io/iphone-mirror-use/

![MirrorUse overview](assets/readme-hero.svg)

## Features

- **Zero focus steal & zero cursor hijacking**: Cached `ScreenCaptureKit` screenshots (~30–60 ms), targeted `NSEvent`/`CGEvent.postToPid` taps and typing, and `AXMenuBar` shortcuts (`home`, `app_switcher`, `spotlight`, `control_center`) run silently while you keep working.
- **Text-first `@ref` snapshots**: Native Apple Vision OCR (~350 ms warm on Apple Silicon Neural Engine) returns compact `@1..@N` layouts grouped into `top_bar`, `content`, and `bottom_bar`, merged with Accessibility controls on Mac / iOS-on-Mac apps. Pass `withScreenshot: true` for Set-of-Mark badges, `grid: true`, or 2× Retina `crop`.
- **Managed staging clipboard & guarded atomic paste**: Agents stage text in private `mirror_clipboard` slots (zero macOS clipboard touch), and MirrorUse borrows `NSPasteboard.general` under a global lock for one brief atomic paste with `TransientType` markers, locale-independent `Cmd+V`, `changeCount` conflict detection (auto-Undo + retry), and full multi-type clipboard restoration. Short single-run text stays 100% off the clipboard.
- **Multi-agent & multi-window parallelism**: Per-window `LaneGate` queuing runs different apps and windows concurrently (`--window` for Xcode or document windows), with background `AXPress`, `AXScroll`, crash-safe `AXValue` typing, `mirror_menu`, and modal-dialog protection.
- **Extensible app allowlist & Experience Packs**: Register any Mac or iOS-on-Mac app dynamically in `~/.config/iphone-mirror-use/apps.json` (`mirror-use app discover` / `add`) without rebuilding, and share reusable `{{param}}` playbooks in `~/.config/iphone-mirror-use/packs/`.
- **Unhideable Metal GPU glow & floating Stop**: Every operated window glows around its real rounded corners (Violet, Sapphire, Frost, Mint; Pause is always Amber) with one draggable Stop pill and Touch ID / password resume. Click the pill or alert to open Settings. The red ■ stops actions without taking focus. After four seconds on pause, a small amber orb stays at the edge. Hover to expand it or click to open Settings.
- **Tamper-evident audit chain**: Every request runs inside `MirrorUse.app` (`--direct` removed) and is logged with kernel-resolved caller info in a Keychain-signed SHA-256 chain + macOS unified log, with an optional root-owned admin helper (`./scripts/build-app.sh --system`).

| Managed Staging Clipboard | Visible, Recorded & Stoppable |
| --- | --- |
| ![Managed clipboard](assets/readme-clipboard.svg) | ![Safety & oversight](assets/readme-safety.svg) |

## Architecture & How It Works

```mermaid
flowchart LR
    AGENT["AI Agent<br/>Antigravity · Claude Code · Codex · Cursor"] -->|"stdio MCP (19 tools) / CLI"| CLI["mirror-use binary"]
    CLI -->|"Unix socket (0600)"| APP["MirrorUse.app Daemon<br/>LaneGate · Metal HUD · Stop · Audit Chain"]
    APP --> CAP["ScreenCaptureKit + Vision OCR<br/>@1..@N SnapshotStore"]
    APP --> INP["BackgroundInput + Accessibility<br/>postToPid · AXPress · AXValue · AXScroll"]
    APP --> PB["ManagedPasteboard<br/>Private Slots · Global Lock · Restore"]
    CAP & INP & PB --> TARGET["iPhone Mirroring<br/>&amp; Registered Mac / iOS-on-Mac Apps"]
```

- **Single execution point**: MCP and CLI binaries only forward requests over a user-only Unix socket; every action executes inside `MirrorUse.app` so nothing bypasses the glow, Stop switch, or audit log.
- **Activity-aware iPhone scroll**: Because Apple's `iPhone Mirroring` ignores background wheel events, `scroll` waits for a human typing/mouse lull, scrolls in ~180 ms, restores cursor and previous app atomically, and re-arms background routing (`--no-focus-fallback` disables it). Mac / iOS-on-Mac apps scroll 100% in the background via `AXScroll`.

## Requirements

- macOS 14 Sonoma or later on Apple Silicon
- Xcode Command Line Tools (`swift` 5.10+)
- For iPhone apps: macOS **iPhone Mirroring** paired with your iPhone

## Quick Start

### 1. Build & Install

```bash
git clone https://github.com/LeiZiKang/iphone-mirror-use.git
cd iphone-mirror-use
./scripts/build-app.sh            # Installs ~/Applications/MirrorUse.app + ~/.local/bin/mirror-use
```

For full admin-protected audit logs and a root-held pause state, build the optional root-owned install and run the printed `sudo` commands yourself:

```bash
./scripts/build-app.sh --system
```

### 2. Grant Permissions (Once) & Verify

Open the MirrorUse window (`mirror-use window` or click its Dock icon) and grant **Accessibility** and **Screen & System Audio Recording** via **Open Settings**, then verify:

```bash
mirror-use doctor
```

> **Protect your signing key**: Permissions, Keychain access, and the admin helper identify MirrorUse by its code signature. Prefer a `Developer ID Application` certificate and set its private key in Keychain Access to confirm every use (or store it in a locked keychain).

### 3. Register Apps & Connect MCP

iPhone Mirroring is registered by default. Add any Mac or iOS-on-Mac app to `~/.config/iphone-mirror-use/apps.json`:

```bash
mirror-use app discover
mirror-use app add notes --name "Notes" --bundle com.apple.Notes --kind macos_app
mirror-use app list
```

Connect your agent over stdio MCP:

```bash
claude mcp add iphone-mirror-use -- ~/.local/bin/mirror-use mcp
```

```json
{
  "mcpServers": {
    "iphone-mirror-use": { "command": "~/.local/bin/mirror-use", "args": ["mcp"] }
  }
}
```

Have agents read `mirror-use skill` (or [`skills/iphone-mirror-use/SKILL.md`](skills/iphone-mirror-use/SKILL.md)) before acting.

## MCP Tools (19 Tools)

| Category | Tools |
| --- | --- |
| **App Registry** | `mirror_apps` (`list` / `discover` / `add` / `remove`; all tools below accept optional `app` and `window`) |
| **Observe** | `mirror_status`, `mirror_snapshot`, `mirror_screenshot`, `mirror_ocr` |
| **Act (Background)** | `mirror_click`, `mirror_fill`, `mirror_type`, `mirror_clipboard`, `mirror_key`, `mirror_menu`, `mirror_swipe`, `mirror_scroll` |
| **Flow & Packs** | `mirror_wait`, `mirror_batch`, `mirror_pack_list`, `mirror_pack_get`, `mirror_pack_run`, `mirror_pack_save` |

### CLI Examples

```bash
# Fast text-first snapshot (~350 ms warm) + optional Set-of-Mark screenshot
mirror-use snapshot
mirror-use snapshot --with-screenshot /tmp/snap.jpg --annotate

# Tap, clear, and auto-routed input (zero-clipboard for short text; guarded paste for long/mixed/multiline iPhone text)
mirror-use fill --target @2 --text "全栈工程师" --clear --enter --settle --observe snapshot

# Stage text in MirrorUse's private clipboard (0 macOS clipboard writes) and paste atomically
mirror-use clipboard set "Hello，这是一段较长的中英混排消息" --slot draft
mirror-use clipboard paste --slot draft --target @2 --settle --observe snapshot

# Multi-window Mac app targeting
mirror-use --app xcode status
mirror-use --app xcode --window MyApp menu "View > Navigators > Find"
```

## Safety & Known Limits

Goal: for an agent that plays by the rules, every action is **visible, stoppable, and traceable**. MirrorUse is not designed to contain a malicious agent that already holds shell access outside MirrorUse.

- **Appearance**: Choose Dock Only (default), Dock & Menu Bar or Menu Bar Only. Drag the pill to either edge of any display. Hover to expand after it shrinks at 1.8 seconds. Use **Reset Floating Pill Position** in Appearance or the menu bar to return to the lower right. Security alerts stay open until resumed.
- **Stop & Touch ID**: Clicking the floating red **Stop** button (or `mirror-use pause`) immediately blocks reads, `status`, discovery, clipboard, and actions until you confirm **Resume** with Touch ID or password. Replacing the binary also pauses agents until you approve the new build.
- **Protected apps**: System Settings, Keychain Access, Passwords, password managers, terminals, Script Editor, Automator, Shortcuts, Activity Monitor, agent hosts (Claude, Codex/ChatGPT, Antigravity, Cursor, VS Code, Windsurf), Surge, and MirrorUse itself are refused and omitted from discovery.
- **Audit logs**: Daily hash-chained + Keychain-signed files in `~/Library/Application Support/MirrorUse/audit/` plus a copy in macOS unified log (`mirror-use audit [--tail N] [--verify]`; root-only copy via `sudo /Library/Application\ Support/MirrorUse/MirrorUse.app/Contents/MacOS/MirrorUse audit --admin`). Mac password fields (`AXSecureTextField`) log character count only.

<details>
<summary><strong>Guarantee matrix &amp; Known limits (default install vs. root-owned <code>--system</code>)</strong></summary>

The default install (`~/Applications`, no helper) is the weaker column; the root-owned install (`--system`) is an optional upgrade.

| A program running as you… | Default: `~/Applications` (no helper) | Optional: root-owned install + approved helper + key asks every use |
| --- | --- | --- |
| …replaces MirrorUse | Can; agents pause until you accept the new build unless the signing key is unprotected | Can't (root-owned files) |
| …starts an older signed copy | Can; macOS still trusts it (delete old copies after security updates) | Can; macOS still trusts it, and older copies don't query the helper |
| …deletes or edits the user log | Detected while the key or unified log retains entries | Detected; admin copy retains every entry; starts paused |
| …clears a pause | Can if logs, Keychain items, and unified-log retention are all gone | Can't through MirrorUse's log (admin helper holds pause) |
| …reads the log | Can read user copy (typed text included) | User copy readable; admin copy requires `sudo` |
| …forges entries / reads log key | Only with your signing key | Only with your signing key |

**Known limits:**
- **Block list, not full sandbox**: Unlisted terminals, IDEs, browsers, or external password dialogs can be operated if you register them — only register apps you want agents to use.
- **Best-effort caller identity**: Agent, model, and effort are inferred from process names and launch arguments, not cryptographic proof.
- **No per-app limits on iPhone**: MirrorUse sees a video stream of the phone (including Messages codes, Settings, and payment apps) and cannot detect iPhone password fields; disable password-free payments if agents operate your phone.
- **Host app permissions bypass MirrorUse**: Grant Accessibility and Screen Recording only to `MirrorUse.app`, not to terminals or agent host apps.
- **Delete old signed copies**: macOS trusts apps by signature; remove outdated copies of `MirrorUse.app` after security updates.
- **Typed text in user log**: Your user audit copy keeps typed text in full (except detected Mac password fields and Mac fill, batch and pack requests with changing focus) and is readable by processes running as you.

</details>

<details>
<summary><strong>Multi-window tips, reading results, updating &amp; Experience Packs</strong></summary>

- **Reading results**: `WARNING:` flags actions whose effect didn't settle or appear on screen; `focusStolen` and `cursorMoved` should stay `false`. Add `--json` for raw receipts.
- **Multi-window Mac apps**: `--window` targets a specific title/id; commands that require foreground (like Xcode Build/Run/Test) accept `--foreground`, and modal dialogs block background commands safely.
- **Updating**: Run `git pull && ./scripts/build-app.sh` (or `--system`), then resume with Touch ID; connected MCP servers hot-reload automatically.
- **Experience Packs**: JSON files in `~/.config/iphone-mirror-use/packs/<id>.json` holding `appHints`, `tips`, `dangerZones`, and parameterized `{{param}}` `recipes` (see [`packs/template-app.json`](packs/template-app.json) and [`packs/ios-system.json`](packs/ios-system.json)).

</details>

<details>
<summary><strong>Troubleshooting</strong></summary>

| Symptom | Fix |
| --- | --- |
| Permission shows as missing | Open `mirror-use window` → **Open Settings**; after Screen Recording, click **Restart MirrorUse**. |
| `state=in_use` on iPhone Mirroring | Lock the iPhone; mirroring pauses while the phone is unlocked. |
| MirrorUse paused &amp; agent can't resume | By design: resume from the menu bar or MirrorUse window (Touch ID / password). |
| `<App> is protected` | Agents cannot operate protected apps through MirrorUse; perform that step yourself. |
| `mirror-use audit --admin` asks for sudo | Admin copy is root-only: run `sudo /Library/Application\ Support/MirrorUse/MirrorUse.app/Contents/MacOS/MirrorUse audit --admin`. |
| Xcode Build/Run does nothing | Add `--foreground` (or use `xcodebuild`). Answer blocking modal dialogs first. |
| Agent seems to run old code | Compare `mirror-use --version` with `git log -1` and rerun `./scripts/build-app.sh`. |

</details>

## Changelog & Update Cadence

![Update Cadence](assets/changelog-activity.svg)

Full release history lives in [`CHANGELOG.md`](CHANGELOG.md) (regenerated from `git log` via `node scripts/update-changelog-chart.mjs`).

## License

[MITNC-1.1](LICENSE)
