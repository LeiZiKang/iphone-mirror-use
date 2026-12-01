<p align="right">
  <strong>English</strong> | <a href="./README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img src="./assets/icon.png" alt="MirrorUse App Icon" width="128" height="128" />
</p>

# iphone-mirror-use

**Fast, non-intrusive, background macOS iPhone Mirroring automation for AI agents** (Antigravity, Claude Code, Claude Desktop, Cursor, or any MCP / CLI agent).

Built in native Swift for macOS 14+ (`ScreenCaptureKit` + Apple `Vision` + `NSEvent`/`CGEvent.postToPid` + `AXMenuBar`), designed to match **Codex Computer Use** accuracy while running **3–5× faster** and **without stealing your mouse cursor or keyboard focus**.

---

## Why `iphone-mirror-use`?

Many mobile apps (especially job boards, banking, messaging, and consumer apps) lock key workflows behind iOS-only screens that have no web equivalent. Existing approaches suffer from two major flaws:

1. **Slow screenshot-only loops**: Taking full PNG screenshots, tokenizing them through a VLM, guessing pixel coordinates, zooming, and sleeping 3–5 seconds per step makes simple flows take 30–60 seconds.
2. **Focus & cursor hijacking**: Traditional AppleScript / global HID event scripts steal foreground focus and warp your mouse cursor, making it impossible to keep working on your Mac while the agent operates your iPhone.

### How `iphone-mirror-use` solves both

- **Zero focus steal & zero cursor hijacking** for `snapshot`, `screenshot`, `click`, `long_press`, `swipe`, `type` (ASCII + Chinese + Emoji), `key`, and iOS system shortcuts (`home`, `app_switcher`, `spotlight`, `control_center`):
  - **Screenshots** use a cached `ScreenCaptureKit` (`SCScreenshotManager`) window filter — captures even when `iPhone Mirroring` is covered by other windows (~30–60ms).
  - **Clicks & Unicode Typing** synthesize `NSEvent.mouseEvent` / `NSEvent.keyEvent` bridged to `CGEvent.postToPid(pid)` with an automatic background activation handshake (`NSEvent.EventSubtype.applicationActivated` delivered exclusively to `com.apple.ScreenContinuity` + `AXWindow` focus), keeping `NSWorkspace.shared.frontmostApplication` and your physical mouse cursor completely untouched. You can literally keep typing in your IDE while the agent types Chinese into your iPhone!
  - **iOS apps on the Mac (BOSS直聘, 猎聘, 脉脉, 智联招聘, …)** never receive NSEvent-synthesized keys: UIKit's Mac key bridge can throw an uncaught exception on them and crash the app. Text is written through Accessibility (`AXValue`, read back to verify); apps that ignore that (Flutter) get hardware-style key events with proper keyboard data. Return and other keys are sent the same way.
  - **System Shortcuts** (`home` `⌘1`, `app_switcher` `⌘2`, `spotlight` `⌘3`, `control_center`, `cmd+a/c/v/x/z`) execute silently via `AXMenuBar` (`AXPress`).
  - **Scroll Wheel**: Because Apple's `iPhone Mirroring` app drops `scrollWheel` events while inactive, `scroll` uses a **human-activity-aware micro-burst** — waits for a brief typing/mouse lull (`CGEventSource.secondsSinceLastEventType`), scrolls in ~180ms, restores cursor and previous app atomically, and immediately re-arms background `postToPid` routing. (Pass `allowFocusFallback: false` / `--no-focus-fallback` for strict background-only mode.)
- **Ego-lite-inspired text-first speed (`snapshot` + `@ref`)**:
  - `mirror_snapshot` runs native Apple `Vision` OCR on Apple Silicon Neural Engine (~350ms warm) and returns a compact ~250-token structured layout (`top_bar` / `content` / `bottom_bar`) with clickable `@1`, `@2`, … refs — no slow vision tokenization needed for text-rich screens.
  - For iOS-on-Mac apps the snapshot also merges the app's Accessibility controls, tagged `<button>`, `<tab>` or `<input>`: icon-only buttons and faint placeholders OCR can't read. `text=` targets prefer exact matches, then controls; an `@ref` or cached `text=` target is re-checked against a fresh frame fingerprint, so an agent never taps a position from a screen that has since changed.
  - Need visuals for icons or images? Pass `withScreenshot: true` for **Set-of-Mark `@1..@N` badges**, `grid: true` for a labeled logical coordinate grid, or `crop: [x1, y1, x2, y2]` for native 2× Retina zoom.
  - Collapse multi-step flows into **one round-trip** with `mirror_fill`, `mirror_batch`, and adaptive visual settling (`settle: true` / `mirror_wait` via 32×64 frame-diff fingerprinting).
- **Extensible Multi-App Registry (`~/.config/iphone-mirror-use/apps.json`)**:
  - Works out of the box on **iPhone Mirroring** (`defaultApp: "iphone-mirroring"`), AND lets users register any Apple Silicon **iOS-on-Mac (`UIKitForMac`)** or macOS app in `apps.json` (see [`apps.example.json`](./apps.example.json)).
  - Acts as both a pluggable multi-app router (`--app <id|alias>` / `app` parameter on all 17 MCP tools) and an explicit safety allowlist so agents only touch apps you register.
  - Each app gets its own isolated `@1..@N` ref cache, and iOS-on-Mac apps automatically use **100% background `AXScroll`** (`AXScrollDownByPage` / `AXScrollUpByPage`) with zero focus or cursor stealing.
- **Metal GPU Live Activity HUD & Menu Bar Emergency Stop (`MirrorUse.app`)**:
  - While an agent operates a window, a **Metal shader** draws a soft glow that hugs the window's real outline (iPhone Mirroring's rounded phone corners included), brightens while an action runs, ripples where a tap lands, and sweeps a band of light down the window while the screen is being read. A small capsule above the window says what is happening (`51job  Tapping “搜索”`). Pick the look in the menu bar under **Glow Style** (Violet, Sapphire, Frost, Mint); pause is always amber. Preview it with `mirror-use hud-demo [--theme violet] [--screen NAME]`.
  - The overlay stacks itself directly above the target window (other apps' windows still cover it), follows the window when it moves, is click-through and non-activating, stays out of screenshots and OCR, and draws nothing once faded out (0% GPU at rest).
  - **MirrorUse window and Dock icon**: MirrorUse lives in the Dock by default (or the menu bar, never both; switch in its window). The Dock icon shows the state: plain when idle, a violet ring while an agent is working, an amber pause badge when paused. Click it (or run `mirror-use window`) to open the window: live permission status with an **Open Settings** button per missing permission, Pause, glow style, and recent activity.
  - Includes a macOS **Menu Bar status item** showing active app status, recent activity log, HUD toggle, and a one-click **Pause / Emergency Stop** switch (`mirror-use pause` / `mirror-use resume`).
- **Extensible Experience Packs (Playbooks / Plugins)**:
  - Store reusable app-specific tips, danger zones, and parameterized `{{param}}` action recipes in `~/.config/iphone-mirror-use/packs/<app-id>.json`.
  - Auto-match packs against the current iPhone screen (`mirror_pack_list`), execute proven recipes in one call (`mirror_pack_run`), and let agents record newly discovered tips/recipes on the fly (`mirror_pack_save`).

---

## Architecture

```text
Antigravity / Claude Code / Claude Desktop / CLI
          │  MCP (stdio JSON-RPC 2.0) or CLI
          ▼
   mirror-use binary  ──(auto direct if host has TCC, or Unix socket 0600)──▶  MirrorUse.app (LSUIElement daemon)
          │
          ├── ScreenCapturer    (cached ScreenCaptureKit, Retina crop, grid, Set-of-Mark)
          ├── VisionOCR         (Apple Neural Engine OCR -> @1..@N SnapshotStore + disk cache)
          ├── FrameDiff         (32x64 luminance diff for adaptive UI settle waiting)
          ├── BackgroundInput   (appKitDefined + NSEvent/postToPid + AXMenuBar + activity-aware scroll)
          └── ExperiencePacks   (~/.config/iphone-mirror-use/packs/*.json + {{param}} macro runner)
          │
          ▼
   macOS iPhone Mirroring.app (com.apple.ScreenContinuity)
```

---

## Requirements

- macOS 14.0+ (Apple Silicon recommended for Neural Engine OCR speed)
- Xcode Command Line Tools (`swift` 5.10+)
- macOS **iPhone Mirroring** paired and running
- **Accessibility** + **Screen Recording** permissions granted either to your IDE/Terminal (works immediately in auto-direct mode) or once to `~/Applications/MirrorUse.app` (shared across every client)

---

## Quick Start

```bash
git clone <repo-url> iphone-mirror-use
cd iphone-mirror-use

# Run unit tests
swift test

# Build release binary, package ~/Applications/MirrorUse.app, and symlink ~/.local/bin/mirror-use
./scripts/build-app.sh

# Verify permissions and iPhone Mirroring window detection
mirror-use doctor
```

> **Tip for persistent macOS permissions**: `scripts/build-app.sh` automatically signs `MirrorUse.app` with your local `Apple Development` certificate (or `MIRROR_USE_SIGN_ID="..."`) when available so macOS TCC permissions persist across rebuilds.

---

## Connecting to AI Agents (MCP)

### Claude Code

```bash
claude mcp add iphone-mirror-use -- ~/.local/bin/mirror-use mcp
```

### Antigravity / Claude Desktop / Cursor (`mcp_config.json`)

```json
{
  "mcpServers": {
    "iphone-mirror-use": {
      "command": "/Users/<you>/.local/bin/mirror-use",
      "args": ["mcp"]
    }
  }
}
```

### Agent Skill

An agent skill is included at [`skills/iphone-mirror-use/SKILL.md`](./skills/iphone-mirror-use/SKILL.md). Agents can also run `mirror-use skill` at any time to print the version-matched usage guide.

---

## MCP Tools (17 Tools)

| Category | Tools |
|---|---|
| **App Registry** | `mirror_apps` (`list` / `discover` / `add` / `remove` in `~/.config/iphone-mirror-use/apps.json`); every tool below also accepts optional `app` |
| **Observe** | `mirror_status`, `mirror_snapshot` (fast `@1..@N` text map + optional Set-of-Mark image), `mirror_screenshot` (`crop` Retina zoom / `grid` / `annotate`), `mirror_ocr` |
| **Act (Background)** | `mirror_click` (`@ref` / `text=...` / `x,y`), `mirror_fill` (click + clear + Unicode type + Enter + observe), `mirror_type` (ASCII/Chinese/Emoji), `mirror_key` (`home`/`app_switcher`/`spotlight`/`control_center`/`return`/`delete`/`escape`/`cmd+a..z`), `mirror_swipe`, `mirror_scroll` |
| **Flow & Speed** | `mirror_wait` (wait for text or visual settle), `mirror_batch` (multi-step macro in 1 turn) |
| **Experience Packs** | `mirror_pack_list` (auto-match current app), `mirror_pack_get`, `mirror_pack_run` (`{{param}}` recipes), `mirror_pack_save` (agent self-learning) |

---

## CLI Examples

```bash
# Fast text-first snapshot (~350ms, ~250 tokens)
mirror-use snapshot

# Snapshot + Set-of-Mark annotated screenshot
mirror-use snapshot --with-screenshot /tmp/snap.jpg --annotate

# Background click using @ref or visible text (zero focus steal, zero cursor move)
mirror-use click @4 --settle --observe snapshot
mirror-use click "text=Messages" --observe snapshot

# Atomic fill with Chinese/English Unicode (zero clipboard touch!)
mirror-use fill --target @2 --text "全栈工程师" --clear --enter --settle --observe snapshot

# Background Spotlight + typing + Escape in one batch
mirror-use batch --json '{
  "actions": [
    {"op": "key", "key": "spotlight"},
    {"op": "wait", "ms": 450},
    {"op": "type", "text": "Notes", "pressEnter": true}
  ],
  "observe": "snapshot"
}'

# Experience Packs (Playbooks)
mirror-use pack list --match
mirror-use pack get ios-system
mirror-use pack run ios-system open_app_via_spotlight --param app_name=Notes
mirror-use pack learn my-job-app "Wait 3s for autocomplete dropdown after typing company name" --hint "Search"
```

---

## Experience Packs Format

Create or share JSON packs in `~/.config/iphone-mirror-use/packs/<pack-id>.json` (see [`packs/ios-system.json`](./packs/ios-system.json) and [`packs/template-app.json`](./packs/template-app.json)):

```json
{
  "id": "my-app",
  "name": "My Mobile App",
  "version": "1.0.0",
  "description": "Reusable workflows and pitfalls for My Mobile App",
  "appHints": ["MyApp", "Search"],
  "tips": [
    "Autocomplete results take ~2 seconds after typing."
  ],
  "dangerZones": [
    { "label": "Dismiss button", "reason": "Permanently hides the card." }
  ],
  "recipes": [
    {
      "id": "search_item",
      "description": "Search for a keyword and return the updated snapshot",
      "params": ["query"],
      "observe": "snapshot",
      "steps": [
        { "op": "fill", "target": "text=Search", "text": "{{query}}", "clearFirst": true, "pressEnter": true },
        { "op": "wait_change", "timeoutMs": 4000 }
      ]
    }
  ]
}
```

---

## License

MIT — see [`LICENSE`](./LICENSE).
