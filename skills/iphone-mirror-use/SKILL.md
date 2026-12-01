---
name: iphone-mirror-use
description: Non-intrusive, background macOS iPhone Mirroring automation for AI agents (Antigravity, Claude Code, Claude Desktop). Zero cursor hijacking and zero keyboard focus stealing. Use when automating or reading mobile-only iOS apps through macOS iPhone Mirroring.
---

# iphone-mirror-use

Control macOS **iPhone Mirroring** (`com.apple.ScreenContinuity`) **and any user-registered Mac / iOS-on-Mac apps** (`~/.config/iphone-mirror-use/apps.json`) silently in the background — without moving the user's physical mouse cursor or stealing keyboard focus.

## Multi-App Registry (`apps.json`)

- Call `mirror_apps(action: "list")` (or `mirror-use app list`) to see all user-allowed target apps and their live status.
- Call `mirror_apps(action: "discover")` to list currently running Mac / iOS-on-Mac windows and register new ones via `mirror_apps(action: "add", ...)` or editing `~/.config/iphone-mirror-use/apps.json`.
- Pass `app: "<id|alias>"` (MCP) or `--app <id|alias>` (CLI) to any command (`snapshot`, `screenshot`, `click`, `fill`, `type`, `key`, `scroll`, `swipe`, `wait`, `batch`, `pack_*`). Defaults to `iphone-mirroring`.
- Each app keeps its own independent `@1..@N` snapshot ref table. Mac / iOS-on-Mac (`UIKitForMac`) apps automatically use 100% background `AXScroll` (`AXScrollDownByPage` / `AXScrollUpByPage`) with zero focus/cursor stealing.

## First Step

Run:
```bash
mirror-use skill
```
to print the exact usage guide matching the installed binary, or call the MCP tools directly (`mirror_status`, `mirror_snapshot`, `mirror_click`, `mirror_fill`, `mirror_scroll`, `mirror_swipe`, `mirror_type`, `mirror_key`, `mirror_wait`, `mirror_batch`, `mirror_pack_*`).

## Speed-First Workflow (ego-lite pattern)

1. **Check Experience Packs first**: Call `mirror_pack_list(matchCurrentScreen: true)` to see if a pack already has tips, danger zones, and reusable recipes for the active iPhone app.
2. **Default to `mirror_snapshot` (text-only, ~120ms)**: Uses Apple Vision OCR to return structured `top_bar` / `content` / `bottom_bar` text with clickable `@1..@N` refs. Only pass `withScreenshot: true` (Set-of-Mark `@1..@N` badges) or call `mirror_screenshot(grid: true)` when icons/images without text are involved.
3. **Collapse steps with `mirror_fill` and `mirror_batch`**: Group known steps into ONE tool call with `settle: true` and `observe: "snapshot"` so the next turn acts immediately without a separate observation round.
4. **Use adaptive waiting**: Prefer `settle: true` or `mirror_wait` (`query` or visual change) over fixed sleeps.
5. **Save learned workflows**: When you solve a repeatable multi-step flow or hit an app quirk, persist it via `mirror_pack_save` (`~/.config/iphone-mirror-use/packs/<id>.json`).

## Reading Results Correctly

- Snapshots of iOS-on-Mac apps include Accessibility controls tagged `<button>`, `<tab>`, `<input>` (icon buttons and faint placeholders OCR misses). Prefer them as targets.
- `text=` picks an exact match first, then a control, then other substring hits; use `text="exact"` or `occurrence` to disambiguate. An out-of-range `occurrence` is an error, never a silent fallback.
- If the screen changed since the snapshot, an `@ref` is re-located by its text; if it's gone you get an error asking you to snapshot again. Don't retry blindly.
- A `WARNING:` line after `type`/`fill` means the text isn't visible afterwards (unfocused field, password field, or the iPhone keyboard is in Chinese pinyin mode, with letters waiting in a small `× …` chip). Press `escape`, tap the field, and retype.
- On iPhone Mirroring, `scroll` briefly brings the window forward (Apple ignores background wheel events); one call with a direction moves about a screen, so don't spam small scrolls.

## Safety Boundaries

- Stay above `safeMaxY` (`windowHeight - 34`) to avoid triggering the iOS Home bar gesture.
- If `screenState` is `locked`, `in_use`, or `paused`, stop and tell the user rather than retrying.
- Never attempt to solve CAPTCHAs, bypass authentication, or touch unrelated apps.
- Never tap buttons that act for the user (apply, chat with a recruiter, add friend, purchase) unless the user asked for exactly that. Check the pack's `dangerZones` first.
