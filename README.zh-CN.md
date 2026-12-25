# iphone-mirror-use

[English](README.md) | **简体中文** · [项目主页](https://leizikang.github.io/iphone-mirror-use/) · [更新日志](CHANGELOG.md)

**面向 AI Agent 的后台无打扰 macOS iPhone Mirroring 与 Mac / iOS-on-Mac 自动化工具。**

基于原生 Swift（macOS 14+：`ScreenCaptureKit` + Apple `Vision` + `Accessibility` + `CGEvent.postToPid`）构建，让 Antigravity、Claude Code、Codex、Cursor 在后台高速操作 iPhone 与 Mac 应用——不抢鼠标、不抢键盘焦点，也不会被多 Agent 并发写剪贴板污染。

> **交互式官网与更新日志：** https://leizikang.github.io/iphone-mirror-use/

![MirrorUse 概览](assets/readme-hero.svg)

## 核心特性

- **零抢焦点、零动鼠标**：缓存 `ScreenCaptureKit` 后台截屏（约 30–60 ms）、定向 `NSEvent`/`CGEvent.postToPid` 点击与输入、`AXMenuBar` 系统快捷键（`home`、`app_switcher`、`spotlight`、`control_center`），你继续写代码，Agent 在后台安静干活。
- **文本优先 `@ref` 读屏**：原生 Apple Vision OCR（Apple Silicon 神经网络引擎热态约 350 ms）返回按 `top_bar` / `content` / `bottom_bar` 分区的 `@1..@N` 精简布局，Mac 与 iOS-on-Mac App 额外合并辅助功能控件；需要画面时可加 `withScreenshot: true`（Set-of-Mark）、`grid: true` 或 2× Retina `crop`。
- **专属暂存剪贴板与受保护原子粘贴**：Agent 通过 `mirror_clipboard` 把文本存在 MirrorUse 私有槽位里（暂存期 0 触碰 Mac 剪贴板）；粘贴时持全局剪贴板锁短暂借道，附带 `TransientType` 标记、跨语言快捷键触发 `Cmd+V`、轮询 `changeCount` 检测外部抢写（冲突自动 Undo 并重试最多 3 次），结束后完整还原你的多格式原剪贴板。短文本仍保持 100% 零剪贴板直输。
- **多 Agent 与多窗口并行**：`LaneGate` 按窗口排队、跨 App 并行（多窗口 Mac App 支持 `--window`），Mac / iOS-on-Mac App 走纯后台 `AXPress`、`AXScroll`、防闪退 `AXValue` 输入、`mirror_menu` 与模态弹窗拦截。
- **可扩展应用白名单与经验包**：通过 `~/.config/iphone-mirror-use/apps.json` 动态登记任意 Mac 或 Mac 上运行的 iOS App（`mirror-use app discover` / `add`），并用 `~/.config/iphone-mirror-use/packs/` 沉淀可复用的 `{{param}}` 经验配方。
- **不可关闭的 Metal 光效与浮动急停**：被操作窗口边缘始终环绕贴合圆角的 GPU 光效（Violet、Sapphire、Frost、Mint；暂停为琥珀色），单个可拖动的浮动胶囊内含红色 Stop 按钮，只有你本人用 Touch ID 或密码才能恢复。点击胶囊或警告卡片打开设置，红色 ■ 可立即急停且不抢焦点。暂停四秒后，琥珀色小球会停在屏幕边缘，悬停展开，点击打开设置。
- **防篡改审计链**：所有操作统一在 `MirrorUse.app` 守护进程内执行（已移除 `--direct`），写入内核识别调用者的钥匙串签名 SHA-256 哈希链与 macOS 统一日志，并支持可选 root 管理员日志助手（`./scripts/build-app.sh --system`）。

| 托管专属剪贴板流水线 | 看得见、查得到、一键停得住 |
| --- | --- |
| ![托管专属剪贴板](assets/readme-clipboard.svg) | ![安全与可见性](assets/readme-safety.svg) |

## 架构与工作原理

```mermaid
flowchart LR
    AGENT["AI Agent<br/>Antigravity · Claude Code · Codex · Cursor"] -->|"stdio MCP（19 个工具）/ CLI"| CLI["mirror-use 二进制"]
    CLI -->|"Unix Socket（0600）"| APP["MirrorUse.app 守护进程<br/>LaneGate · Metal 光效 · Stop · 审计链"]
    APP --> CAP["ScreenCaptureKit + Vision OCR<br/>@1..@N SnapshotStore"]
    APP --> INP["BackgroundInput + Accessibility<br/>postToPid · AXPress · AXValue · AXScroll"]
    APP --> PB["ManagedPasteboard<br/>私有槽位 · 全局锁 · 防污染还原"]
    CAP & INP & PB --> TARGET["iPhone Mirroring<br/>及已登记 Mac / iOS-on-Mac App"]
```

- **单一执行入口**：MCP 与 CLI 仅通过用户独占 Unix Socket 转发请求，所有操作都在 `MirrorUse.app` 内执行，不会跳过光效、急停和审计日志。
- **间隙感知 iPhone 滚动**：苹果 `iPhone Mirroring` 会丢弃后台滚轮事件，因此 `scroll` 会等用户打字/鼠标短暂停顿后在约 180 ms 内完成滚动并原子还原鼠标与前台窗口（加 `--no-focus-fallback` 可强制纯后台）；Mac / iOS-on-Mac App 走 100% 后台 `AXScroll`。

## 环境要求

- macOS 14 Sonoma 及以上（Apple Silicon）
- Xcode 命令行工具（`swift` 5.10+）
- 操作 iPhone App：已与 iPhone 配对好的 macOS **iPhone 镜像**

## 快速上手

### 1. 构建并安装

```bash
git clone https://github.com/LeiZiKang/iphone-mirror-use.git
cd iphone-mirror-use
./scripts/build-app.sh            # 安装 ~/Applications/MirrorUse.app 并软链 ~/.local/bin/mirror-use
```

如需管理员只读审计日志与 root 持有的暂停状态，使用可选系统安装并自行在终端执行打印出的 `sudo` 命令：

```bash
./scripts/build-app.sh --system
```

### 2. 一次性授权与自检

打开 MirrorUse 窗口（运行 `mirror-use window` 或点击 Dock 图标），通过 **Open Settings** 授予「辅助功能」与「录屏与系统录音」权限，随后检查：

```bash
mirror-use doctor
```

> **保护好签名私钥**：权限、钥匙串条目和管理员助手都凭代码签名识别 MirrorUse。优先使用 `Developer ID Application` 证书，并在「钥匙串访问」里把私钥访问控制设为每次使用都确认（或放进平时锁着的独立钥匙串）。

### 3. 登记应用与接入 MCP

iPhone 镜像默认已登记。按需将 Mac 或 iOS-on-Mac App 加入 `~/.config/iphone-mirror-use/apps.json`：

```bash
mirror-use app discover
mirror-use app add notes --name "Notes" --bundle com.apple.Notes --kind macos_app
mirror-use app list
```

通过 stdio MCP 接入你的 Agent：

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

让 Agent 开始前先读 `mirror-use skill`（同 [`skills/iphone-mirror-use/SKILL.md`](skills/iphone-mirror-use/SKILL.md)）。

## MCP 工具（19 个）

| 分类 | 工具 |
| --- | --- |
| **应用注册表** | `mirror_apps`（`list` / `discover` / `add` / `remove`；以下工具均支持可选 `app` 和 `window`） |
| **观察读屏** | `mirror_status`、`mirror_snapshot`、`mirror_screenshot`、`mirror_ocr` |
| **后台操作** | `mirror_click`、`mirror_fill`、`mirror_type`、`mirror_clipboard`、`mirror_key`、`mirror_menu`、`mirror_swipe`、`mirror_scroll` |
| **编排与经验包** | `mirror_wait`、`mirror_batch`、`mirror_pack_list`、`mirror_pack_get`、`mirror_pack_run`、`mirror_pack_save` |

### 常用 CLI 示例

```bash
# 文本优先读屏（热态约 350 ms）与可选标注截图
mirror-use snapshot
mirror-use snapshot --with-screenshot /tmp/snap.jpg --annotate

# 点输入框、清空、智能输入（短文本 0 剪贴板；iPhone 长中文/混排/多行自动走受保护原子粘贴）
mirror-use fill --target @2 --text "全栈工程师" --clear --enter --settle --observe snapshot

# 先写入 MirrorUse 私有剪贴板（不碰 Mac 全局剪贴板），再原子粘贴并还原
mirror-use clipboard set "Hello，这是一段较长的中英混排消息" --slot draft
mirror-use clipboard paste --slot draft --target @2 --settle --observe snapshot

# 多窗口 Mac App 定向操作
mirror-use --app xcode status
mirror-use --app xcode --window MyApp menu "View > Navigators > Find"
```

## 安全与已知限制

目标：让守规矩的 Agent 每一步都**看得见、停得住、查得到**。MirrorUse 不是为了拦住本就拥有终端 shell 权限、存心绕过工具的恶意程序。

- **外观**：默认仅 Dock，也可同时显示 Dock 和菜单栏或仅菜单栏。拖动胶囊到任一屏幕的左右边缘即可吸附。1.8 秒后收起，悬停展开。通过外观设置或菜单栏的 **Reset Floating Pill Position** 恢复右下角位置。安全警报保留到恢复操作。
- **急停与 Touch ID**：点击浮动红色 **Stop**（或 `mirror-use pause`）会立即拦截读屏、`status`、发现、剪贴板和所有操作，直到你用 Touch ID 或密码恢复；替换新版二进制同样会自动暂停等你确认。
- **受保护 App 自动拒绝**：系统设置、钥匙串访问、密码 App、密码管理器、终端类、脚本编辑器、自动操作、快捷指令、活动监视器、Agent 宿主 App（Claude、Codex/ChatGPT、Antigravity、Cursor、VS Code、Windsurf）、Surge 与 MirrorUse 自身均拒绝操作且不出现在发现列表中。
- **审计日志**：`~/Library/Application Support/MirrorUse/audit/` 下的哈希链 + 钥匙串签名按天日志文件，同步一份至 macOS 统一日志（`mirror-use audit [--tail N] [--verify]`；root 管理员副本用 `sudo /Library/Application\ Support/MirrorUse/MirrorUse.app/Contents/MacOS/MirrorUse audit --admin`）。Mac 密码框（`AXSecureTextField`）只记字符数。

<details>
<summary><strong>安全保证前提与已知限制（默认安装 vs. root <code>--system</code> 安装）</strong></summary>

默认安装（`~/Applications`，无助手）是较弱一列；属于 root 的安装（`--system`）是可选加强。

| 以你身份运行的程序…… | 默认：`~/Applications`（无助手） | 可选：root 安装 + 已批准助手 + 私钥每次确认 |
| --- | --- | --- |
| ……替换 MirrorUse | 做得到；Agent 暂停等你确认，除非签名私钥无保护 | 做不到（文件属于 root） |
| ……启动旧的已签名副本 | 做得到；macOS 仍信任它（安全更新后请删旧副本） | 做得到；旧副本不会向助手询问暂停状态 |
| ……删除或修改用户日志 | 密钥或统一日志仍有记录时会被发现 | 会被发现；管理员副本留有全部记录并暂停启动 |
| ……清掉暂停 | 统一日志过期且删掉日志与钥匙串条目后可做到 | 无法通过 MirrorUse 日志清掉（助手持有暂停） |
| ……读日志 | 可读用户副本（含打字全文） | 用户副本可读；管理员副本需 `sudo` |
| ……伪造记录 / 读密钥 | 仅在拿到签名私钥时 | 仅在拿到签名私钥时 |

**已知限制：**
- **黑名单而非完整沙箱**：未列出的终端、IDE、浏览器或外部密码框如果被手动登记仍可操作，只登记你想授权的 App。
- **调用者身份为尽力识别**：日志里的 Agent、模型和 effort 取自进程名与启动参数，不是密码学证明。
- **iPhone 无按 App 限制**：MirrorUse 看到的是整屏视频流（含验证码短信、设置、支付 App），且无法识别 iPhone 密码框；建议关闭免密支付。
- **宿主 App 自带权限会绕过 MirrorUse**：请只给 `MirrorUse.app` 授辅助功能和录屏权限，不要给终端或 IDE。
- **清理旧签名副本**：macOS 按签名授权，安全更新后删除旧版 `MirrorUse.app` 副本。
- **用户日志保留打字全文**：除已识别的 Mac 密码框及可能切换焦点的 Mac fill、batch、pack 请求外，你的用户副本可读且含输入原文。

</details>

<details>
<summary><strong>多窗口说明、回执解读、升级与经验包</strong></summary>

- **回执解读**：`WARNING:` 表示画面未变化或文字未上屏；`focusStolen` 和 `cursorMoved` 应为 `false`；加 `--json` 看完整 JSON。
- **多窗口 Mac App**：用 `--window` 指定窗口；Xcode Build/Run/Test 等需前台的命令可加 `--foreground`，模态弹窗会自动拦截防止误点。
- **升级**：执行 `git pull && ./scripts/build-app.sh`（或 `--system`），用 Touch ID 恢复即可，已连接的 MCP 会自动热重载。
- **经验包**：放于 `~/.config/iphone-mirror-use/packs/<id>.json`，保存 `appHints`、`tips`、`dangerZones` 与参数化 `{{param}}` `recipes`（示例见 [`packs/template-app.json`](packs/template-app.json) 与 [`packs/ios-system.json`](packs/ios-system.json)）。

</details>

<details>
<summary><strong>常见问题</strong></summary>

| 现象 | 处理 |
| --- | --- |
| 某项权限未授权 | 打开 `mirror-use window` → **Open Settings**；录屏授权后点 **Restart MirrorUse**。 |
| iPhone 镜像 `state=in_use` | 锁屏 iPhone，手机亮屏使用时镜像会暂停。 |
| 暂停后 Agent 恢复不了 | 设计如此：在菜单栏或 MirrorUse 窗口用 Touch ID / 密码恢复。 |
| `<App> is protected` | 受保护 App 不允许 Agent 操作，这一步请自己完成。 |
| `mirror-use audit --admin` 提示 sudo | 管理员副本仅 root 可读，请运行 `sudo /Library/Application\ Support/MirrorUse/MirrorUse.app/Contents/MacOS/MirrorUse audit --admin`。 |
| Xcode Build/Run 没反应 | 加 `--foreground`（或改用 `xcodebuild`）；若有模态弹窗需先处理。 |
| Agent 好像在跑旧代码 | 对比 `mirror-use --version` 和 `git log -1`，重跑 `./scripts/build-app.sh`。 |

</details>

## 更新日志与更新频率

![更新频率](assets/changelog-activity.svg)

完整变更记录见 [`CHANGELOG.md`](CHANGELOG.md)（由 `node scripts/update-changelog-chart.mjs` 基于 `git log` 自动生成）。

## 开源协议

[MITNC-1.1](LICENSE)
