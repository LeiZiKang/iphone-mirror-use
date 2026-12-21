import Foundation
import MirrorUseCore

/// Printed by `mirror-use skill`. Keep in sync with skills/iphone-mirror-use/SKILL.md (same body).
enum SkillGuide {
    static let text = """
    [iphone-mirror-use:skill] usage guide v\(MirrorUseVersion.current), build \(MirrorUseVersion.buildStamp)

    # iphone-mirror-use

    Operate iPhone apps (through macOS iPhone Mirroring) and Mac apps (including iOS apps running on the Mac) in the background: read the screen, tap, type Chinese or English, scroll. It never moves the person's mouse or steals keyboard focus, and keeps short typing off the clipboard while guarding longer iPhone pastes with an atomic restore-and-conflict-check lease.

    ## Before you start

    1. `mirror_status` (CLI: `mirror-use status --app <id>`): permissions should all be `true`; `build` shows which build is running. If a permission is false, ask the person to open the MirrorUse window (`mirror-use window`) and grant it; don't try to work around it.
    2. `mirror_apps` lists the apps you may operate. Only registered apps can be targeted. If the app you need is missing, `mirror_apps(action: "discover")` shows running windows; add one with `mirror_apps(action: "add", id, name, bundleId, kind: "ios_on_mac" | "macos_app")`, after the person agrees.
    3. `mirror_pack_list(matchCurrentScreen: true)`: an Experience Pack may already hold tips, `dangerZones` and recipes for this app. Read it before acting.
    4. If `screenState` is `locked` or `in_use` (the iPhone is being used), or a call is refused because MirrorUse is paused (while paused even `mirror_status` and app discovery are refused), stop and tell the person.
    5. A Mac app with several windows (Xcode projects): `mirror_status` lists `windows`; pass `window` (part of the title, or the id) on every call so you work in your own window. Other agents may be working in the other windows at the same time.

    ## Working loop

    1. **Read with `mirror_snapshot`** (about 0.3-0.8 s): text with refs `@1..@N`, positions and zones (`top_bar` / `content` / `bottom_bar`). In Mac apps it also lists Accessibility controls tagged `<button>`, `<tab>`, `<input>` (icon buttons, faint placeholders); a nameless icon button shows as `"icon" <button>` (often a back arrow). Lines cut in half by a list edge or bar are left out; dark screens are read too.
    2. **Act and observe in one call**: `click(target: "@6", settle: true, observe: "snapshot")`, `fill(target: "@2", text: "...", pressEnter: true, settle: true, observe: "snapshot")`, or several known steps in one `batch`.
    3. **Look at an image only when you need to**: `snapshot(withScreenshot: true, annotate: true)` for icons, `screenshot(crop: [x1, y1, x2, y2])` to zoom, `screenshot(grid: true)` for icon-only buttons.
    4. **Wait adaptively**: `settle: true` (it also waits out a blank or loading screen, up to 1.5 s more), or `mirror_wait(query: "...")`, instead of fixed sleeps.
    5. **Save what you learn**: a repeatable flow or an app quirk goes into a pack with `mirror_pack_save`.

    ## How actions behave

    - **Tap**: in Mac apps a plain tap presses the control through Accessibility (`deliveryMethod: AXPress`); it works on any display and while other windows cover the app. With an `@ref` or `text=` target only a control whose name matches is pressed. Long press, double tap and iPhone Mirroring use mouse events.
    - **Targets**: `@ref` from the latest snapshot; `text=Label` prefers an exact match, then a control, then text containing it (`text="Exact"` or `occurrence` to choose); or `x`/`y` in window points. If the screen changed since the snapshot, an `@ref` is found again by its text, or the call fails asking for a new snapshot: take one, don't retry blindly. An out-of-range `occurrence` is an error.
    - **Type / fill / clipboard**: Mac apps receive text through Accessibility and read it back to confirm. On iPhone Mirroring, `inputMode: "auto"` (default) sends zero-clipboard key events for short ASCII or single ≤16-char Chinese text, and automatically switches to MirrorUse's guarded managed paste for long (>16 UTF-16 non-ASCII or >48 chars), mixed Chinese+ASCII, or multiline text. **Never run shell `pbcopy` + `cmd+v`**: use `mirror_fill` / `mirror_type` (`inputMode: "paste"` if you need to force paste) or `mirror_clipboard` (`set` stages into a private MirrorUse slot without touching macOS clipboard; `paste` borrows `NSPasteboard.general` under a global lock, checks `changeCount` for external writes, undoes/retries on conflict, and restores the person's clipboard). `clearFirst` deletes old text character by character on iPhone, wherever the cursor landed.
    - **Scroll**: Mac apps scroll fully in the background, about a page per call. On iPhone Mirroring a scroll briefly brings the window forward (Apple ignores background scrolling) and restores everything; one call with a direction moves about a screen, so don't spam small scrolls. If another app (e.g. a full-screen game) keeps focus, the scroll fails with an error and sends nothing: tap what is visible or ask the person.
    - **Mac apps**: read from Accessibility (exact, fast); code editors list visible lines as `<line N>` with the real line number. `snapshot(ocr: true)` adds text recognition for canvases and previews. `mirror_menu(path: "View > Navigators > Find")` presses a menu item for your window; a menu shortcut sent with `key` does the same. While the person uses the app in front with another window, menus and keys are refused: wait or use a button. Xcode's Build / Run / Test do nothing in the background (`settle` warns): pass `foreground: true` to bring Xcode forward for a moment, or use `xcodebuild`. A command refused because the app "is showing a dialog" needs the person: don't answer someone else's dialog.
    - **Safety limits (built into MirrorUse, not negotiable)**: every request is recorded with your agent, model, effort and session, read from your process, and every action glows on its window and appears in one draggable edge pill with a Stop button (hover for details, reset under Appearance). If MirrorUse is paused (`paused` / "paused by user"), the person pressed Stop, MirrorUse was replaced by a new build, or its audit log couldn't be written or failed its check: stop and tell them; only they can resume, and you can't. A request MirrorUse can't record is refused. Don't rebuild, reinstall or replace MirrorUse, and don't touch its audit log, its Keychain items or the signing certificate to get going again: each of those pauses it, and getting around the pause is exactly what it exists to prevent. Some apps are protected (MirrorUse itself, System Settings, Keychain Access, Passwords, password managers, terminals, agent apps, Surge) and don't appear in discovery: an error saying an app "is protected" means ask the person to do that step; don't look for another way in. The list can't name every sensitive app: don't operate browsers, IDEs, terminals or system dialogs that aren't registered for you, and on the iPhone stay out of Messages codes, Settings and payment apps unless the person asked. Everything you type is logged in full (except detected Mac password fields and Mac fill, batch and pack requests with changing focus).
    - **Several agents**: requests for the same window queue; different windows and apps run in parallel. Don't touch windows another agent is using.
    - **iPhone keys**: `key("home")`, `key("app_switcher")`, `key("spotlight")`, `return`, `delete`, `escape`. Keep taps above `safeMaxY` (bottom ~34 pt triggers the Home gesture) and below the status bar (tapping it scrolls to top).

    ## Reading receipts

    - `ok: true` means the input was delivered. It does not prove the app reacted: use `settle` and `observe`.
    - `WARNING:` means it may not have worked: the screen didn't change after `settle`, or typed text isn't visible on iPhone afterwards (unfocused or password field). Look at the screen before going on.
    - `focusStolen` and `cursorMoved` should be `false`.
    - CLI output is a one-line receipt plus the screen text (with `--observe snapshot`); add `--json` for the full structure.
    - `batch` needs only `actions` (`settleAfter` defaults to true, `observe` to `snapshot`); an invalid request names the missing or wrong field.

    ## Safety

    - Never tap anything that acts for the person (apply, send, chat, add friend, purchase, delete) unless they asked for exactly that. Check the pack's `dangerZones` first.
    - Never solve CAPTCHAs or get past sign-in, lock screens or payment prompts: stop and ask.
    - Only operate the registered app the task is about.

    ## CLI quick reference

    ```bash
    mirror-use doctor                       # build, daemon, permissions, install, audit log
    mirror-use --version
    mirror-use app list | discover | add <id> --name "<Name>" --bundle <bundleId> --kind ios_on_mac|macos_app
    mirror-use --app <id> status                          # Mac apps: also lists windows
    mirror-use --app <id> --window "<title part>" snapshot [--ocr]
    mirror-use --app <id> --window "<title part>" menu "Product > Build"
    mirror-use --app <id> snapshot [--with-screenshot /tmp/s.jpg --annotate]
    mirror-use --app <id> screenshot --out /tmp/s.jpg [--crop x1,y1,x2,y2] [--grid]
    mirror-use --app <id> click @6 | "text=Label" | <x> <y> | --x <x> --y <y>   [--settle] [--observe snapshot] [--json]
    mirror-use --app <id> click @6 --hold-ms 600          # long press
    mirror-use --app <id> fill --target @2 --text "你好" [--clear] [--enter] [--paste|--keys] [--settle] [--observe snapshot]
    mirror-use --app <id> type "Hello 世界" [--enter] [--clear] [--paste|--keys]
    mirror-use --app <id> clipboard set "长文本" [--slot s1] | get | clear | list | paste [--target @2] [--enter]
    mirror-use --app <id> key home | app_switcher | spotlight | return | delete | escape | cmd+a
    mirror-use --app <id> scroll down [--steps 8]
    mirror-use --app <id> swipe 200 650 200 220 [--duration-ms 320]
    mirror-use --app <id> ocr [--query "..."]
    mirror-use --app <id> wait-text "..." [--timeout-ms 8000]
    mirror-use --app <id> batch --json '{"actions":[{"op":"click","target":"@2"},{"op":"type","text":"hi","pressEnter":true}],"observe":"snapshot"}'
    mirror-use pack list --match | get <id> | run <id> <recipe> --param k=v | learn <id> "<tip>"
    mirror-use window | permissions | pause | audit
    ```

    [iphone-mirror-use:skill] end of guide
    """
}
