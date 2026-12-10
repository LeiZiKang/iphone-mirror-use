<p align="right">
  <strong>English</strong> | <a href="./README.zh-CN.md">简体中文</a> · <a href="https://leizikang.github.io/iphone-mirror-use/">Website</a> · <a href="./CHANGELOG.md">Changelog</a>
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
  - Acts as both a pluggable multi-app router (`--app <id|alias>` / `app` parameter on all 19 MCP tools) and an explicit safety allowlist so agents only touch apps you register.
  - Each app gets its own isolated `@1..@N` ref cache, and iOS-on-Mac apps automatically use **100% background `AXScroll`** (`AXScrollDownByPage` / `AXScrollUpByPage`) with zero focus or cursor stealing.
- **Add any app without a new release**: the apps an agent may operate are data, not code. Run `mirror-use app discover` to list running windows, then `mirror-use app add <id> --name "<Name>" --bundle <bundle id> --kind ios_on_mac|macos_app` (or call `mirror_apps` from an agent). Accessibility-based tapping, typing and scrolling work for any Mac or iOS-on-Mac app; app-specific know-how goes into an Experience Pack.
- **Metal GPU Live Activity HUD & Menu Bar Emergency Stop (`MirrorUse.app`)**:
  - While an agent operates a window, a **Metal shader** draws a soft glow that hugs the window's real outline (iPhone Mirroring's rounded phone corners included), brightens while an action runs, ripples where a tap lands, and sweeps a band of light down the window while the screen is being read. A small capsule above the window says what is happening (`51job  Tapping “搜索”`). Pick the look in the menu bar under **Glow Style** (Violet, Sapphire, Frost, Mint); pause is always amber. Preview it with `mirror-use hud-demo [--theme violet] [--screen NAME]`.
  - The overlay stacks itself directly above the target window (other apps' windows still cover it), follows the window when it moves, is click-through and non-activating, stays out of screenshots and OCR, and draws nothing once faded out (0% GPU at rest).
  - **MirrorUse window and Dock icon**: MirrorUse lives in the Dock by default (or the menu bar, never both; switch in its window). The Dock icon shows the state: plain when idle, a violet ring while an agent is working, an amber pause badge when paused. Click it (or run `mirror-use window`) to open the window: live permission status with an **Open Settings** button per missing permission, Pause, glow style, and recent activity.
  - Includes a macOS **Menu Bar status item** showing active app status, the recent activity log and **Pause / Emergency Stop**. Resuming needs your Touch ID or password; see [Safety](#safety-every-action-is-visible-recorded-and-stoppable).
- **Extensible Experience Packs (Playbooks / Plugins)**:
  - Store reusable app-specific tips, danger zones, and parameterized `{{param}}` action recipes in `~/.config/iphone-mirror-use/packs/<app-id>.json`.
  - Auto-match packs against the current iPhone screen (`mirror_pack_list`), execute proven recipes in one call (`mirror_pack_run`), and let agents record newly discovered tips/recipes on the fly (`mirror_pack_save`).

---

## Architecture

```text
Antigravity / Claude Code / Claude Desktop / CLI
          │  MCP (stdio JSON-RPC 2.0) or CLI
          ▼
   mirror-use binary  ──(Unix socket 0600; every action runs in the app)──▶  MirrorUse.app (daemon: glow, audit log, Stop)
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

- macOS 14.0+ on Apple Silicon (text recognition runs on the Neural Engine)
- Xcode Command Line Tools (`swift` 5.10+)
- For iPhone apps: macOS **iPhone Mirroring** set up with your iPhone
- For Mac apps: the app installed and running (iOS apps "Designed for iPhone/iPad" work too)

---

## Getting Started

### 1. Install

```bash
git clone https://github.com/LeiZiKang/iphone-mirror-use.git
cd iphone-mirror-use
./scripts/build-app.sh
```

This builds the tool, installs `~/Applications/MirrorUse.app` and links the command `~/.local/bin/mirror-use` (add `~/.local/bin` to your `PATH` if it isn't). MirrorUse appears in the Dock.

`~/Applications` is writable by your account, so any program running as you can replace MirrorUse there. That copy runs without the admin-protected audit log (see [Safety](#safety-every-action-is-visible-recorded-and-stoppable)). For the full protection, install a root-owned copy instead:

```bash
./scripts/build-app.sh --system
```

It builds and signs a copy, then prints the `sudo` commands that install it to `/Library/Application Support/MirrorUse/MirrorUse.app` (owned by root). The script never runs `sudo` itself: run the printed commands yourself, in your own terminal, right after the build. `/Applications` isn't used because on macOS any administrator account can rename items there.

### 2. Grant permissions (once)

Open the MirrorUse window (click its Dock icon, or run `mirror-use window`). It lists **Accessibility** and **Screen & System Audio Recording**; click **Open Settings** next to each one that isn't granted and turn MirrorUse on. If MirrorUse isn't in the list, click **+** and pick it, or use **Show MirrorUse in Finder** and drag it in. Click **Restart MirrorUse** if Screen Recording still shows as missing.

Permissions survive rebuilds as long as the app is signed with the same certificate. `build-app.sh` picks a `Developer ID Application` certificate if you have one, otherwise your `Apple Development` certificate (or set `MIRROR_USE_SIGN_ID`). An ad-hoc signed build loses them on every rebuild.

**Protect the signing key.** macOS (permissions, the Keychain item holding the log's key, the admin helper) recognises MirrorUse only by its signature. Anyone who can sign with your certificate can build a copy that macOS treats as MirrorUse. If the private key sits in your login keychain and can be used without asking, any agent with a shell can do that. In Keychain Access, open the certificate's private key › Access Control and choose to confirm every use (or move the key to a separate keychain you keep locked), and use a Developer ID certificate: the admin helper then accepts only Developer ID code from your team.

### 3. Verify

```bash
mirror-use doctor
```

You should see your build stamp (`build <commit> <date>`), `Execution mode : daemon`, and all three permissions `GRANTED`.

### 4. Choose which apps agents may operate

iPhone Mirroring is registered by default. Agents can only touch apps in `~/.config/iphone-mirror-use/apps.json`, so add each Mac app you want automated:

```bash
mirror-use app discover                       # running windows you could add, with their bundle ids
mirror-use app add notes --name "Notes" --bundle com.apple.Notes --kind macos_app
mirror-use app add myapp --name "My iOS App" --bundle com.example.myapp --kind ios_on_mac
mirror-use app list
```

No code change or new release is needed. Every command takes `--app <id>` (MCP tools take `app`).

### 5. Connect your agent (MCP)

```bash
claude mcp add iphone-mirror-use -- ~/.local/bin/mirror-use mcp     # Claude Code
```

Codex (`~/.codex/config.toml`):

```toml
[mcp_servers.iphone-mirror-use]
command = "/Users/<you>/.local/bin/mirror-use"
args = ["mcp"]
```

Gemini CLI (`~/.gemini/settings.json`), Antigravity, Claude Desktop, Cursor (`mcp_config.json`):

```json
{
  "mcpServers": {
    "iphone-mirror-use": { "command": "/Users/<you>/.local/bin/mirror-use", "args": ["mcp"] }
  }
}
```

Agents without MCP can run the same commands in a shell. Either way, have the agent read `mirror-use skill` first: it prints the usage guide that matches the installed build. The same guide ships as an agent skill in [`skills/iphone-mirror-use/SKILL.md`](./skills/iphone-mirror-use/SKILL.md).

---

## Several Agents at Once, and Apps with Several Windows

- **Agents work in parallel.** Each agent can drive its own app or window at the same time (one in BOSS直聘, one in an Xcode project, one on the iPhone). Requests for the same window wait their turn; reads in different windows never wait. Actions in one Mac app run one at a time, because they briefly make their window the app's active one.
- **Pick a window** in a Mac app that has several (Xcode projects, documents): `--window <part of the title or window id>` on the CLI, `window` in MCP tools. `mirror-use --app xcode status` lists the windows; without `--window` the app's main window is used. Each window keeps its own `@refs`.
- **Mac apps are read from Accessibility**: exact text in tens of milliseconds, controls tagged with their role, and the visible lines of code editors tagged `<line N>` (the real source line). Add `--ocr` (`ocr: true`) to also run text recognition, for canvases and previews Accessibility can't see.
- **Menu commands**: `mirror-use --app xcode --window MyApp menu "View > Navigators > Find"` presses a menu item for that window, not whichever is active; an unknown path lists the available items. A key that is a menu shortcut (`cmd+a`) presses its menu item the same way.
- **Limits.** If the person is using the app in front with another of its windows, menu commands and keys are refused rather than switching their window. Some commands only run while the app is really in front, such as Xcode's Build, Run and Test: add `--foreground` (`foreground: true`) to bring the app forward for a moment after a pause in the person's typing; focus goes back to their app. Without it such commands do nothing and `--settle` reports `WARNING:`. While another window of the app shows a modal dialog (Xcode's "file changed on disk"), commands are refused with the dialog's text; `status` marks it `isModal`. `xcodebuild` remains the most reliable way to build.

## Safety: Every Action Is Visible, Recorded and Stoppable

A tool that can read and operate any app on your Mac needs limits that live in the tool, not in agent instructions. The goal: for an agent that plays by the rules, every step is **visible, stoppable and traceable**. MirrorUse is not built to stop an agent that is set on getting around it (one with a shell can work outside MirrorUse altogether); see [Known limits](#known-limits). These are built into MirrorUse.app rather than left to agents:

- **One place runs actions.** Agents (MCP or CLI) only send requests; every action runs inside MirrorUse.app. There is no in-process mode (`--direct` was removed), so nothing skips the glow or the log.
- **Every action is shown.** The glow around the operated window can't be switched off. While anything runs, a list floats above everything on every screen: which apps are being operated, by which agent (model and effort), for how long, with a red **Stop all agents** button. It never takes focus, and it stays out of screenshots.
- **Stop is final until you say so.** Stop (or `mirror-use pause`, or the menu bar) blocks new actions and ends running batches, packs and waits at their next step. Only you can resume: from the menu bar or the MirrorUse window, confirmed with Touch ID or your password. `mirror-use resume` and the socket refuse it. The pause survives quitting or killing MirrorUse. How hard it is to clear in other ways depends on the install; see [What the guarantees depend on](#what-the-guarantees-depend-on).
- **Every request is recorded, by the app, not by the agent.** Who asked is worked out from the process connected to the socket, traced up to the agent that started it. The log records the agent (Claude Code, Codex, Gemini, …), its code signature, its model, reasoning effort and session ID (best effort, from process names and launch arguments; see [Known limits](#known-limits)), the host app, the project folder, the time, the request and the result. Typed text is kept in full (long text shortened) so you can read what was entered, except into a Mac password field (`AXSecureTextField`), where the log says only how many characters were typed. Each request is written before it runs and again when it finishes. If the entry can't be written, the request is refused, MirrorUse pauses and the floating list says why.
- **The log shows tampering.** Entries live in `~/Library/Application Support/MirrorUse/audit/` (append-only files). Each line is hash-chained to the one before and signed with a key kept in your Keychain; the newest entry is also noted in the Keychain. Changed, inserted, reordered or deleted lines are detected, and so are deleted log files when the key is still there. MirrorUse then starts paused and tells you on the floating list. A copy of each entry also goes to the macOS unified log, which only an administrator can erase: `log show --predicate 'subsystem == "io.github.leizikang.iphonemirroruse"'`. When the files and the Keychain items are both gone, MirrorUse looks there (and in the admin copy) for earlier entries before treating it as a first install.
- **A new build needs your OK.** When the installed MirrorUse is replaced (a rebuild, an update, or anything else), the running app doesn't switch to it: agents pause and the floating list and menu bar say "MirrorUse was replaced (old build → new build)". Resume (Touch ID or password) to accept it; MirrorUse then restarts into the new build. A replaced copy started some other way also starts paused, because the log records which executable last ran. The event is in the audit log with both build numbers.
- **Some apps are off limits.** Agents can't read, operate or register MirrorUse itself, System Settings, Keychain Access, Passwords, password managers, Terminal and other terminals, Script Editor, Automator, Shortcuts, Activity Monitor, agent apps (Claude, Codex/ChatGPT, Antigravity, Cursor, VS Code, Windsurf) or Surge. These are where an agent could approve its own permissions, run shell commands, read secrets or change network protection. App discovery and `status` leave them out, window titles included. The list is built in; there is no setting an agent could change. It is a block list, so apps it doesn't name are not covered (see [Known limits](#known-limits)).
- **Paused means hands off.** While paused, everything that reads or operates apps is refused, including `status` and app discovery. `mirror-use doctor` still shows permissions, the install and the log's state.

- **An admin copy and an admin-held pause (root-owned install only).** When MirrorUse is installed root-owned (`./scripts/build-app.sh --system`), it registers a small helper that runs as root (approve it once: System Settings › General › Login Items & Extensions › Allow in the Background, administrator password). It keeps its own chain in `/Library/Application Support/MirrorUse/audit`: the folder belongs to root, the files are system append-only (they can't be deleted, cut or renamed, even with `rm`), and the folder, files and signing key are readable by root only (the log holds the full text agents typed): read it with `sudo mirror-use audit --admin`. It also decides whether MirrorUse is paused: at start, MirrorUse asks it, and starts paused if it says so, doesn't answer, or holds entries your user log no longer has. From a user-writable location (such as `~/Applications`) MirrorUse never registers the helper, removes a registration an older version made there, and the helper refuses to run; `mirror-use doctor`, `mirror-use audit` and the floating list say the admin copy is off and why.

Check the logs with `mirror-use audit [--tail N]`: it checks both chains and prints your log's latest entries. The everyday check reads only the newest day file and takes finished days from signed checkpoints, so it stays fast as the log grows; `mirror-use audit --verify` re-reads every line (only that finds an older day file edited in place without changing its size). `mirror-use doctor` shows the install location and how MirrorUse is signed.

### What the guarantees depend on

The default install (`~/Applications`, no helper) is the weaker column. The root-owned install is an optional upgrade. Both columns assume an agent that isn't trying to get around MirrorUse on purpose in ways the table doesn't list; see [Known limits](#known-limits).

| A program running as you… | Default: `~/Applications` (no helper) | Optional: root-owned install, helper approved, signing key needs your OK |
|---|---|---|
| …replaces MirrorUse | Can; agents pause until you accept the new build, unless that build was changed to skip the check (see the signing key) | Can't (root-owned files) |
| …starts an older signed copy of MirrorUse | Can; macOS still trusts it (delete old copies after a security update) | Can; macOS still trusts it, and a copy older than the helper doesn't ask the helper about the pause |
| …deletes or edits the user log | Detected while the key or unified-log entries remain; if the files, both Keychain items and the unified-log retention (days to weeks) are all gone, it looks like a first install | Detected; the admin copy still has every entry; MirrorUse starts paused |
| …clears a pause | Can, by deleting the log files and both Keychain items once the unified log no longer has MirrorUse entries | Can't through MirrorUse's log: the admin helper holds it (an older signed copy, row 2, ignores it) |
| …reads the log | Can read your user copy (it's your file), typed text included | Can read your user copy; the admin copy needs `sudo` |
| …reads the log's key or forges entries | Only with your signing key | Only with your signing key |

**The signing key is the root of trust.** Permissions, the Keychain item and the admin helper all recognise MirrorUse by its signature. If your certificate's private key can be used without asking you (the default for a certificate in the login keychain), any agent with a shell can sign its own program as MirrorUse: read the log's key, write fake entries, and, with a root-owned install, still not replace the installed app but send the admin helper fake entries, including a resume. Set the key to ask on every use (see [Install](#2-grant-permissions-once)).

**What this does not cover.** Anything running as root (or an administrator who chooses to) can still change the admin copy. The admin copy starts when you approve the helper; earlier entries exist only in your user copy and the unified log. MirrorUse also can't stop an agent whose own host app (a terminal, an IDE) has Accessibility permission from operating apps directly, without MirrorUse: grant Accessibility and Screen Recording only to MirrorUse.app.

## Known limits

- **The protected-apps list is a block list.** It names the apps above. Terminals, IDEs, browsers and system dialog processes it doesn't name (WezTerm, Zed, JetBrains IDEs, Xcode, Safari, Chrome, password prompts drawn by other processes, …) can be operated. Register only the apps you want agents to use, and don't register those.
- **Caller identity is best effort.** The agent, model and effort in the log come from process names and launch arguments. A program can pass itself off as another agent (an executable named `codex`, any `--model` flag) or detach from its parent so no agent shows up. Treat these fields as what the caller appears to be, not proof.
- **No per-app limits on the iPhone.** Through iPhone Mirroring an agent sees and taps whatever the phone shows, including Messages with one-time codes, Settings and banking apps. Consider turning off password-free payments (for example Apple Pay express modes or small-amount password-free payment in payment apps) on a phone you let agents operate. MirrorUse can't tell a password field on the iPhone (it sees a video of the screen), so text typed there is logged in full.
- **Apps with their own permissions bypass MirrorUse.** If a terminal, an IDE or an agent's desktop app has Accessibility or Screen Recording permission, an agent running inside it can operate or read apps directly, without the glow, the log or Stop. That's decided by which apps you grant those permissions; grant them only to MirrorUse.app.
- **Older signed copies stay trusted.** macOS recognises MirrorUse by its signature, so a copy from before a security fix (an old `MirrorUse.app`, or a copy of it anywhere) still gets MirrorUse's permissions and Keychain access, without the fix. After updating, delete old copies; if you suspect one was used, remove MirrorUse from Accessibility and Screen Recording and grant them again.
- **The log contains what agents typed.** Your user copy keeps typed text in full (except Mac password fields) and is readable by any program running as you. The admin copy is readable by root only.

## Reading Results

- **Snapshots** list text with refs (`@5`) and positions. In Mac apps they also list Accessibility controls tagged `<button>`, `<tab>` or `<input>`, including icon buttons and faint placeholders text recognition misses; an icon button with no name shows as `"icon" <button>` (a back arrow, for example). Lines cut in half by a list edge or a bar are left out, and dark screens are read too.
- **Taps** on Mac apps press the control through Accessibility (`deliveryMethod: AXPress`), so they work on any display and while other windows cover the app. When you target text (`@ref` or `text=`), only a control whose name matches it is pressed, never a hidden one behind a pinned header. Long presses, double taps and iPhone Mirroring use mouse events.
- **`--settle`** waits for the screen to stop changing, and when the new screen is still blank or loading it waits up to 1.5 s more, so `--observe snapshot` returns the page you went to.
- **`text=` targets** prefer an exact match, then a control, then text that contains it. Use `text="exact"` or `occurrence` to pick between matches. If the screen changed since the snapshot, an `@ref` is found again by its text, or the command fails and asks for a new snapshot.
- **`WARNING:`** in a receipt means the action may not have worked: the screen didn't change after `--settle`, or typed text isn't visible afterwards. Check the screen before going on.
- `focusStolen` and `cursorMoved` should stay `false`. On iPhone Mirroring, `scroll` briefly brings the window forward (Apple ignores background scrolling) and restores everything. If it can't (another app holds focus), it sends nothing and returns an error instead of a false `ok`.
- **`--clear`** on iPhone deletes the field's text character by character wherever the tap left the cursor.
- **`batch`** needs only `actions`; a malformed request names the missing or wrong field.
- CLI output is a one-line receipt (plus the screen text with `--observe snapshot`). Add `--json` for the full structure.

## Updating

```bash
git pull
./scripts/build-app.sh            # or --system, then run the printed sudo commands
```

Agents pause until you accept the new build: resume from the menu bar or the MirrorUse window (Touch ID or password), and MirrorUse restarts into it. Connected MCP servers (which only pass requests to the app) switch to the new build on their own. After an update that fixes a security issue, delete any other copy of `MirrorUse.app` you have (see [Known limits](#known-limits)). `mirror-use --version`, `mirror-use doctor` and the `build` field of `mirror_status` show which build is running.

## Troubleshooting

| Symptom | Fix |
|---|---|
| A permission shows as missing | Open the MirrorUse window and use **Open Settings**; after granting Screen Recording, click **Restart MirrorUse**. |
| `state=in_use` on iPhone Mirroring | Lock the iPhone; mirroring pauses while the phone is in use. |
| `App '<id>' is not running` | Open the app (it can stay in the background), or check its id with `mirror-use app list`. |
| Can't see MirrorUse in the menu bar | macOS hides menu bar icons that don't fit. Switch to **Dock** in the MirrorUse window. |
| iPhone `scroll` fails with "could not be brought to the front" | Another app (often a full-screen game) kept focus. Tap visible items instead, or leave full screen and retry. |
| A menu command or key fails with "is in front and another of its windows is active" | The person is using that app with another window; wait, or use a button in the agent's window. |
| Xcode Build / Run does nothing (`WARNING:` after `--settle`) | Xcode runs those only when it is in front: add `--foreground`. If a command fails with "is showing a dialog", someone has to answer that dialog first. |
| `mirror-use audit --admin` says to use sudo | The admin copy is readable by root only: `sudo mirror-use audit --admin`. |
| MirrorUse is paused and an agent can't resume it | By design: resume from the menu bar or the MirrorUse window (Touch ID or password). |
| `<App> is protected` | Agents can't operate that app through MirrorUse; do that step yourself. |
| The floating list says "MirrorUse was replaced" | A new build was installed. If you installed it, resume (Touch ID or password); if you didn't, find out what replaced it first. |
| `doctor` says the admin audit log is OFF (install location is user-writable) | Install with `./scripts/build-app.sh --system` and run the printed commands, then approve MirrorUse in Login Items. |
| The floating list says the audit log check failed | Run `mirror-use audit` to see which entries failed, then resume from the menu bar once you've looked. |
| An agent seems to run old code | Compare `mirror-use --version` with `git log -1`; rerun `./scripts/build-app.sh`. |

---

## MCP Tools (19 Tools)

| Category | Tools |
|---|---|
| **App Registry** | `mirror_apps` (`list` / `discover` / `add` / `remove` in `~/.config/iphone-mirror-use/apps.json`); every tool below also accepts optional `app` and `window` |
| **Observe** | `mirror_status`, `mirror_snapshot` (fast `@1..@N` text map + optional Set-of-Mark image), `mirror_screenshot` (`crop` Retina zoom / `grid` / `annotate`), `mirror_ocr` |
| **Act (Background)** | `mirror_click` (`@ref` / `text=...` / `x,y`), `mirror_fill` (click + clear + Unicode input + Enter + observe; supports `inputMode: auto\|keys\|paste`), `mirror_type` (ASCII/Chinese/Emoji), `mirror_clipboard` (private staging slots + guarded atomic paste with `changeCount` conflict check, Undo/retry, and clipboard restore), `mirror_key` (`home`/`app_switcher`/`spotlight`/`control_center`/`return`/`delete`/`escape`/`cmd+a..z`), `mirror_swipe`, `mirror_scroll`, `mirror_menu` (Mac apps: `Product > Build`-style menu paths for one window) |
| **Flow & Speed** | `mirror_wait` (wait for text or visual settle), `mirror_batch` (multi-step macro in 1 turn) |
| **Experience Packs** | `mirror_pack_list` (auto-match current app), `mirror_pack_get`, `mirror_pack_run` (`{{param}}` recipes), `mirror_pack_save` (agent self-learning) |

---

## CLI Examples

```bash
# Text-first snapshot (~0.3-0.8 s): refs, positions, controls
mirror-use snapshot
mirror-use --app notes snapshot

# Snapshot plus an annotated screenshot
mirror-use snapshot --with-screenshot /tmp/snap.jpg --annotate

# Tap by ref, visible text or coordinates; wait for the screen to settle and read it again
mirror-use click @4 --settle --observe snapshot
mirror-use click "text=Messages" --settle --observe snapshot
mirror-use click --x 120 --y 300

# Tap a field, clear it, input Chinese or English, press Return
# (short text uses zero-clipboard key events; long/mixed/multiline iPhone text uses MirrorUse's guarded paste + restore)
mirror-use fill --target @2 --text "全栈工程师" --clear --enter --settle --observe snapshot

# Stage text in MirrorUse's private clipboard (does not touch macOS clipboard) and paste atomically
mirror-use clipboard set "Hello，这是一段较长的中英混排消息" --slot draft
mirror-use clipboard paste --slot draft --target @2 --settle --observe snapshot

# Several steps in one call
mirror-use batch --json '{
  "actions": [
    {"op": "click", "target": "text=Search"},
    {"op": "type", "text": "Notes", "pressEnter": true}
  ],
  "observe": "snapshot"
}'

# Mac apps with several windows: list them, read one, use its menus
mirror-use --app xcode status
mirror-use --app xcode --window MyApp snapshot
mirror-use --app xcode --window MyApp menu "View > Navigators > Find"

# Full JSON instead of the short receipt
mirror-use click @4 --observe snapshot --json

# Experience Packs (app know-how agents share)
mirror-use pack list --match
mirror-use pack get ios-system
mirror-use pack run ios-system open_app_via_spotlight --param app_name=Notes
mirror-use pack learn my-app "Results take ~2 s to appear after typing" --hint "Search"

# The MirrorUse window, permissions and build
mirror-use window
mirror-use permissions
mirror-use --version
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

## Changelog & Update Cadence

![Update Cadence](./assets/changelog-activity.svg)

Full release history lives in [`CHANGELOG.md`](./CHANGELOG.md) (generated from `git log` via `node scripts/update-changelog-chart.mjs`).

---

## License

MIT — see [`LICENSE`](./LICENSE).
