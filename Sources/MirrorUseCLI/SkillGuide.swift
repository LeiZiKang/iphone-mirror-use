import Foundation
import MirrorUseCore

enum SkillGuide {
    static let text = """
    [iphone-mirror-use:skill] usage guide v\(MirrorUseVersion.current) (macOS)

    # iphone-mirror-use

    Non-intrusive, background macOS iPhone Mirroring automation for AI agents (Antigravity, Claude Code, Claude Desktop, MCP & CLI).
    - Zero mouse hijacking: never moves the physical cursor.
    - Zero focus stealing: never activates iPhone Mirroring; the user can keep typing in another app simultaneously.
    - Text-first speed (inspired by ego-lite): use `snapshot` (`@1..@N` refs) for fast ~120ms loops instead of slow full-image turns.

    ## Fast Agent Loop (Recommended)

    1. **Start with `snapshot`** (text-only, ~120ms, ~250 tokens):
       Returns structured layout zones (`top_bar`, `content`, `bottom_bar`) with clickable `@1`, `@2`, ... refs and logical `(x, y)` centers.
    2. **Act using `@ref` or `text=...` + `observe: "snapshot"`**:
       - `click(target: "@6", settle: true, observe: "snapshot")`
       - `fill(target: "@2", text: "搜索关键词", pressEnter: true, settle: true, observe: "snapshot")`
       - `batch(actions: [...], settleAfter: true, observe: "snapshot")` — group multiple known steps into ONE tool call!
    3. **Use `screenshot` only when visuals/icons matter**:
       - `snapshot(withScreenshot: true, annotate: true)` draws Set-of-Mark `@1..@N` pills over the screen in one call.
       - `screenshot(crop: [x1, y1, x2, y2])` zooms in at native 2x Retina resolution for tiny details.
       - `screenshot(grid: true)` overlays logical coordinate gridlines for icon-only buttons with no text.
    4. **Avoid blind sleeps**:
       - Set `settle: true` on `click`/`fill`/`key`/`scroll`/`swipe`, or call `wait(waitChange: true)` / `wait(query: "Expected Label")`.
    5. **Respect iPhone Home Indicator safe area**:
       - Keep taps/swipes above `safe_y` (typically `windowHeight - 34`, e.g. `y <= 850` on a `401x884` window). Taps near the very bottom edge trigger the iOS Home gesture.
    6. **Navigation shortcuts (background, zero focus steal)**:
       - `key("home")` (`⌘1`), `key("app_switcher")` (`⌘2`), `key("spotlight")` (`⌘3`), `key("return")`, `key("delete")`, `key("escape")`.

    ## CLI Quick Reference

    ```bash
    mirror-use doctor
    mirror-use app list | discover | add <id> --name "<Name>" --bundle "<bundleId>"
    mirror-use status [--app <id>]
    mirror-use snapshot [--app <id>] [--with-screenshot /tmp/snap.jpg] [--annotate]
    mirror-use screenshot --out /tmp/screen.jpg [--scale 1.0] [--grid] [--crop x1,y1,x2,y2]
    mirror-use click --target @6 [--settle] [--observe snapshot]
    mirror-use click 200 420 [--clicks 2] [--hold-ms 600]
    mirror-use fill --target @2 --text "你好世界" [--clear] [--enter] [--settle] [--observe snapshot]
    mirror-use type "Hello 世界" [--enter] [--clear]
    mirror-use key home | app_switcher | spotlight | return | delete | cmd+a
    mirror-use scroll down --steps 6 --delta 40 [--observe snapshot]
    mirror-use swipe 200 650 200 220 [--duration-ms 320] [--observe snapshot]
    mirror-use ocr [--query "搜索"]
    mirror-use wait-text "结果" [--timeout-ms 8000]
    mirror-use wait-change [--timeout-ms 4000]
    mirror-use batch --json '{"actions":[{"op":"click","target":"@2"},{"op":"type","text":"hi","pressEnter":true}],"observe":"snapshot"}'
    mirror-use pack list --match
    mirror-use pack get ios-system
    mirror-use pack run ios-system open_app_via_spotlight --param app_name=Notes
    mirror-use pack learn my-app "Wait 2s after clicking search before reading autocomplete"
    ```

    ## Experience Packs (Playbooks / Plugins)

    - Before operating an unfamiliar app, run `mirror_pack_list(matchCurrentScreen: true)` to check if a pack already exists with proven recipes and danger zones.
    - When you discover a repeatable workflow or UI quirk, persist it with `mirror_pack_save` (`~/.config/iphone-mirror-use/packs/<id>.json`) so future runs are faster and safer.

    ## Reading Results Correctly

    - iOS-on-Mac snapshots include Accessibility controls tagged `<button>` / `<tab>` / `<input>`; prefer them as targets.
    - `text=` prefers an exact match, then a control; an out-of-range `occurrence` is an error.
    - A changed screen re-locates `@ref`s by text or fails with "no longer on screen": snapshot again instead of retrying.
    - `WARNING:` after `type`/`fill` = text not visible (unfocused field, password field, or iPhone pinyin keyboard holding letters in a `× …` chip). Press `escape`, tap the field, retype.
    - iPhone `scroll` briefly brings the window forward; one call with a direction moves about a screen.

    ## Safety Rules

    - Never attempt to solve CAPTCHAs or bypass authentication / lock screens; if `screenState` is `locked`, `in_use`, or `paused`, stop and ask the user.
    - Always check `focusStolen` and `cursorMoved` in receipts (both should remain `false`; iPhone `scroll` restores both itself).
    - Never tap buttons that act for the user (apply, chat with a recruiter, add friend, purchase) unless asked; check pack `dangerZones` first.

    [iphone-mirror-use:skill] end of guide
    """
}
