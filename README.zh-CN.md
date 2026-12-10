<p align="right">
  <a href="./README.md">English</a> | <strong>简体中文</strong> · <a href="https://leizikang.github.io/iphone-mirror-use/">项目主页</a> · <a href="./CHANGELOG.md">更新日志</a>
</p>

<p align="center">
  <img src="./assets/icon.png" alt="MirrorUse App Icon" width="128" height="128" />
</p>

# iphone-mirror-use

**专为 AI Agent（Antigravity、Claude Code、Claude Desktop、Cursor 等 MCP / CLI 客户端）打造的 macOS iPhone Mirroring 后台高速自动化工具。**

基于原生 Swift（macOS 14+：`ScreenCaptureKit` + Apple `Vision` + `NSEvent`/`CGEvent.postToPid` + `AXMenuBar`）构建，目标是在保持 **Codex Computer Use** 级别准确度的同时，实现 **3–5 倍更快的速度**，并且 **不抢鼠标指针、不抢键盘焦点**——你可以正常在 Mac 上打字写代码，Agent 在后台同步操作 iPhone 镜像。

---

## 为什么做这个轮子？

国内大量高频场景（尤其是招聘、生活、垂直社区 App）的核心功能只存在于移动端 App，网页版根本没有。现有方案通常有两个痛点：

1. **纯截图循环太慢**：每步都要截大图、走多模态编码、靠肉眼估坐标、放大再确认、固定 `sleep 3-5 秒`，一个简单流程动辄几十秒。
2. **抢焦点、抢鼠标**：传统脚本每次操作都要把 `iPhone Mirroring` 切到最前台、移动真鼠标、甚至覆盖全局剪贴板，严重打断人在 Mac 上的正常输入。

### `iphone-mirror-use` 的核心解法

- **真正的不抢焦点、不抢鼠标**（覆盖 `snapshot`、`screenshot`、`click`、`long_press`、`swipe`、`type` 中英文/Emoji 输入、`key` 以及 `home`/`app_switcher`/`spotlight`/`control_center`）：
  - **后台无感截图**：使用缓存的 `ScreenCaptureKit` (`SCScreenshotManager`) 单窗口过滤，即使 `iPhone Mirroring` 被其他窗口完全遮挡也能 ~30–60ms 静默截图。
  - **后台精准点击与中英文打字**：通过 `NSEvent.mouseEvent` / `NSEvent.keyEvent` 桥接 `CGEvent.postToPid(pid)`，配合仅发往 `com.apple.ScreenContinuity` 进程的后台 `applicationActivated` + `AXWindow` 唤醒，**完全不改变 macOS 前台应用、不移动物理鼠标、不碰系统剪贴板**。你可以在 IDE 里正常打字，Agent 同时在 iPhone 里输入中文。
  - **系统快捷键走 `AXMenuBar`**：`home` (`⌘1`)、`app_switcher` (`⌘2`)、`spotlight` (`⌘3`)、`control_center`、`cmd+a/c/v/x/z` 均直接触发菜单项 `AXPress`，零焦点切换。
  - **Mac 上的 iOS App（BOSS直聘、猎聘、脉脉、智联招聘等）绝不接收 NSEvent 合成按键**：UIKit 的 Mac 按键桥接会因此抛出未捕获异常导致 App 闪退。文字改为通过辅助功能写入（`AXValue`，写完回读校验）；不认这种写法的 App（Flutter）改用带真实键盘数据的硬件式按键事件，回车等按键同理。
  - **智能滚轮（防打断微脉冲）**：由于苹果 `ScreenContinuity` 原生在非激活状态会丢弃滚轮事件，`scroll` 内置了**人类输入间隙检测**（`CGEventSource.secondsSinceLastEventType`）：如果你正在打字或移鼠标，会先避让几百毫秒等自然停顿，再在 ~180ms 内完成滚动并原子恢复鼠标与前台窗口，随后立即重新武装后台 `postToPid` 状态（也支持 `allowFocusFallback: false` / `--no-focus-fallback` 严格后台模式）。
- **借鉴 ego-lite 的文本优先高速闭环（`snapshot` + `@ref`）**：
  - `mirror_snapshot` 调用 Apple Silicon 神经网络引擎上的原生 `Vision` OCR（热态约 350ms），输出约 250 token 的结构化界面文本（按 `top_bar` / `content` / `bottom_bar` 分区）及可点击的 `@1`、`@2`… 引用编号，普通文字界面无需走慢速多模态看图。
  - 遇到纯图标/复杂排版时，可随时用 `withScreenshot: true` 叠加 **Set-of-Mark `@1..@N` 标签**、`grid: true` 坐标网格，或 `crop: [x1, y1, x2, y2]` 原生 2× Retina 局部放大。
  - 通过 `mirror_fill`、`mirror_batch` 和基于 32×64 帧差指纹的自适应动画等待（`settle: true` / `mirror_wait`），把多步操作合并进 **单次工具调用**。
- **可扩展多应用注册表（`~/.config/iphone-mirror-use/apps.json`）**：
  - 默认控制 **iPhone Mirroring**，同时支持用户在 `apps.json` 里自由添加任意 **Apple Silicon Mac 版 iOS App（如 BOSS直聘、猎聘、脉脉、智联招聘等）** 或其他 macOS App（参考 [`apps.example.json`](./apps.example.json)）。
  - 既是插件式多应用路由（所有 18 个 MCP 工具与 CLI 命令均支持 `app` / `--app` 参数（多窗口的 Mac App 还可加 `window` / `--window`）），也是一层显式安全白名单——Agent 只能操作你放进 `apps.json` 的 App。
  - 每个 App 拥有独立的 `@1..@N` 快照引用表；Mac 版 iOS App 自动走 **100% 后台 `AXScroll`**（`AXScrollDownByPage` / `AXScrollUpByPage`），连滚动都完全不抢焦点、不动鼠标。
- **新增 App 不用发版**：Agent 能操作哪些 App 是配置数据，不是代码。运行 `mirror-use app discover` 列出正在运行的窗口，再用 `mirror-use app add <id> --name "<名字>" --bundle <Bundle ID> --kind ios_on_mac|macos_app` 加入（Agent 也可以调用 `mirror_apps`）。点击、输入、滚动对任何 Mac 或 Mac 上的 iOS App 通用；某个 App 的经验写进经验包即可。
- **Metal GPU 实时状态浮层 + 菜单栏急停开关（`MirrorUse.app`）**：
  - Agent 操作目标窗口时，**Metal 着色器**沿窗口真实轮廓（含 iPhone 镜像的圆角）画一圈柔和的光：动作进行中变亮，点击处出现涟漪，读屏时一道光带自上而下扫过；窗口上方的小胶囊显示当前动作（如 `51job  Tapping “搜索”`）。可在菜单栏 **Glow Style** 里切换 Violet / Sapphire / Frost / Mint，暂停时固定为琥珀色；用 `mirror-use hud-demo [--theme violet] [--screen 显示器名]` 预览。浮层紧贴在目标窗口之上（被其他窗口遮挡时同样被遮住），会跟随窗口移动，淡出后完全不再绘制。
  - 完全鼠标穿透（`ignoresMouseEvents = true`）、绝不抢焦点（`canBecomeKey = false`）、对截屏与 OCR 完全不可见（`sharingType = .none`），淡出空闲后渲染循环暂停，实测 **0.0% CPU 占用**。
  - 顶部 **菜单栏状态图标** 实时展示当前操作 App、最近操作记录，并提供 **暂停 / 急停**。恢复需要你的 Touch ID 或密码，见下文「安全」。
- **可扩展的「经验包」体系（Experience Packs / Playbooks）**：
  - 类似插件/商店的 JSON 规范，存放在 `~/.config/iphone-mirror-use/packs/<app-id>.json`。
  - 支持**屏幕自动匹配**（`mirror_pack_list`）、**沉淀避坑提示与禁区**（`tips` / `dangerZones`）、**一键运行参数化配方**（`mirror_pack_run`，支持 `{{param}}` 模板变量），也支持 **Agent 在实操中自己总结并保存新经验**（`mirror_pack_save`）。

---

## 环境要求

- Apple Silicon 的 macOS 14.0 及以上（文字识别跑在神经网络引擎上）
- Xcode 命令行工具（`swift` 5.10+）
- 操作 iPhone App：已设置好 macOS 的 **iPhone 镜像**
- 操作 Mac App：App 已安装并在运行（"为 iPhone/iPad 设计"的 iOS App 也可以）

---

## 上手

### 1. 安装

```bash
git clone https://github.com/LeiZiKang/iphone-mirror-use.git
cd iphone-mirror-use
./scripts/build-app.sh
```

会编译工具、安装 `~/Applications/MirrorUse.app`，并链接命令 `~/.local/bin/mirror-use`（`~/.local/bin` 不在 `PATH` 里的话请加上）。装好后 MirrorUse 出现在 Dock 里。

`~/Applications` 你的账户可以写，所以任何以你身份运行的程序都能替换那里的 MirrorUse，这样装的副本没有管理员保护的审计日志（见[安全](#安全每个操作都看得见有记录能叫停)）。要完整的保护，改装一份属于 root 的副本：

```bash
./scripts/build-app.sh --system
```

它会编译并签名一份，然后打印出把它装到 `/Library/Application Support/MirrorUse/MirrorUse.app`（属于 root）的 `sudo` 命令。脚本自己不会运行 `sudo`：编译完马上在你自己的终端里运行这些命令。不用 `/Applications`，是因为在 macOS 上任何管理员账户都能给那里的东西改名。

### 2. 授权（只需一次）

打开 MirrorUse 窗口（点 Dock 图标，或运行 `mirror-use window`）。窗口里列出「辅助功能」和「录屏与系统录音」两项，哪项没授权就点旁边的 **Open Settings**，在打开的设置页里把 MirrorUse 打开。列表里没有 MirrorUse 的话，点 **+** 选中它，或点 **Show MirrorUse in Finder** 把它拖进去。录屏授权后仍显示未授权，点 **Restart MirrorUse**。

只要每次用同一个证书签名，重新编译不会丢权限。`build-app.sh` 优先使用 `Developer ID Application` 证书，没有就用你的 `Apple Development` 证书（也可以设置 `MIRROR_USE_SIGN_ID`）；临时签名（ad-hoc）每次编译都会丢权限。

**保护好签名私钥。** macOS（权限、存日志密钥的钥匙串条目、管理员助手）只凭签名认 MirrorUse。谁能用你的证书签名，谁就能做出一份被 macOS 当成 MirrorUse 的程序。如果私钥放在登录钥匙串里、使用时不询问，任何有 shell 的 Agent 都能做到。在「钥匙串访问」里打开这张证书的私钥 › 访问控制，改成每次使用都要确认（或者把私钥放进一个平时锁着的单独钥匙串），并使用 Developer ID 证书：这样管理员助手只接受你的团队用 Developer ID 签名的程序。

### 3. 检查

```bash
mirror-use doctor
```

应当看到构建戳（`build <提交号> <时间>`）、`Execution mode : daemon`，以及三项权限都是 `GRANTED`。

### 4. 设定 Agent 可以操作哪些 App

iPhone 镜像默认已登记。Agent 只能操作 `~/.config/iphone-mirror-use/apps.json` 里登记的 App，所以要自动化哪个 Mac App，就把它加进去：

```bash
mirror-use app discover                       # 列出可以添加的正在运行的窗口及其 Bundle ID
mirror-use app add notes --name "Notes" --bundle com.apple.Notes --kind macos_app
mirror-use app add myapp --name "我的 iOS App" --bundle com.example.myapp --kind ios_on_mac
mirror-use app list
```

不用改代码，也不用发新版本。每条命令都可以加 `--app <id>`（MCP 工具用 `app` 参数）。

### 5. 接入 Agent（MCP）

```bash
claude mcp add iphone-mirror-use -- ~/.local/bin/mirror-use mcp     # Claude Code
```

Codex（`~/.codex/config.toml`）：

```toml
[mcp_servers.iphone-mirror-use]
command = "/Users/<你的用户名>/.local/bin/mirror-use"
args = ["mcp"]
```

Gemini CLI（`~/.gemini/settings.json`）、Antigravity、Claude Desktop、Cursor（`mcp_config.json`）：

```json
{
  "mcpServers": {
    "iphone-mirror-use": { "command": "/Users/<你的用户名>/.local/bin/mirror-use", "args": ["mcp"] }
  }
}
```

不支持 MCP 的 Agent 可以直接在终端里跑同样的命令。无论哪种方式，都让 Agent 先运行 `mirror-use skill`：它会打印和当前安装版本一致的使用指南。同样的内容也作为 Agent Skill 放在 [`skills/iphone-mirror-use/SKILL.md`](./skills/iphone-mirror-use/SKILL.md)。

---

## 多个 Agent 同时操作，以及多窗口的 App

- **Agent 可以并行。** 每个 Agent 可以同时操作自己的 App 或窗口（一个在 BOSS直聘，一个在某个 Xcode 项目，一个在 iPhone 上）。同一个窗口的请求排队执行，不同窗口的读屏互不等待。同一个 Mac App 里的操作一次一个，因为操作时会短暂把目标窗口设为该 App 的活动窗口。
- **指定窗口**：Mac App 有多个窗口时（Xcode 项目、文档），命令行用 `--window <标题的一部分或窗口 id>`，MCP 工具用 `window` 参数。`mirror-use --app xcode status` 会列出所有窗口；不指定时用该 App 的主窗口。每个窗口有自己的 `@编号`。
- **Mac App 通过辅助功能读屏**：文字准确、几十毫秒完成，控件带角色标注，代码编辑器的可见行标为 `<line N>`（真实源码行号）。加 `--ocr`（MCP 用 `ocr: true`）会再跑文字识别，用来读辅助功能看不到的画布和预览。
- **菜单命令**：`mirror-use --app xcode --window MyApp menu "View > Navigators > Find"` 针对这个窗口按下菜单项，而不是当前活动的窗口；路径写错时会列出可选项。属于菜单快捷键的按键（如 `cmd+a`）也会这样按对应的菜单项。
- **限制。** 如果用户正在前台使用这个 App 的另一个窗口，菜单命令和按键会被拒绝，不会切走用户的窗口。有些命令只在 App 真正位于前台时执行，比如 Xcode 的 Build、Run、Test：加 `--foreground`（MCP 用 `foreground: true`），会等用户停手后把 App 短暂调到前台，再把焦点还给用户的 App。不加时这类命令不会执行，`--settle` 会给出 `WARNING:`。如果这个 App 的其他窗口正弹着模态对话框（如 Xcode 的“文件已在磁盘上被修改”），命令会被拒绝并附上对话框文字；`status` 会把它标为 `isModal`。构建最可靠的方式仍是 `xcodebuild`。

## 安全：每个操作都看得见、有记录、能叫停

一个能读、能操作 Mac 上任何 App 的工具，限制必须做在工具里，不能只写在给 Agent 的说明里。目标是：守规矩的 Agent 每一步都**看得见、停得住、查得到**。MirrorUse 不是为了拦住存心绕过它的 Agent（有 shell 的 Agent 完全可以不经过 MirrorUse 做事），见[已知限制](#已知限制)。这些限制做在 MirrorUse.app 里，不靠 Agent 自觉：

- **只有一个地方执行操作。** Agent（MCP 或命令行）只发请求，所有操作都在 MirrorUse.app 里执行。没有进程内模式（`--direct` 已移除），所以没有操作能跳过光效和日志。
- **每个操作都会显示。** 被操作窗口周围的光效不能关闭。只要有操作在进行，所有屏幕最上层都会浮出一个列表：正在操作哪些 App、由哪个 Agent（模型和 effort）操作、已经多久，还有红色的 **Stop all agents** 按钮。它不抢焦点，也不会出现在截图里。
- **停下后只有你能恢复。** Stop（或 `mirror-use pause`、菜单栏）会拦住所有新操作，正在跑的 batch、经验包和等待会在下一步结束。只有你能恢复：在菜单栏或 MirrorUse 窗口里点恢复，再用 Touch ID 或密码确认；`mirror-use resume` 和 socket 都会拒绝。退出或杀掉 MirrorUse 后，暂停状态依然保留。用别的办法能不能清掉暂停，取决于安装方式，见[这些保证的前提](#这些保证的前提)。
- **每个请求都有记录，由 App 记，不由 Agent 记。** 谁发的请求从连上 socket 的进程算起，一路追到启动它的 Agent。日志记录 Agent（Claude Code、Codex、Gemini……）、它的代码签名、模型、effort 和会话 ID（尽力识别，取自进程名和启动参数，见[已知限制](#已知限制)）、宿主 App、项目目录、时间、请求内容和结果。打字内容保留全文（长文本截断），方便你查看输入了什么；只有输入到 Mac 的密码框（`AXSecureTextField`）时，日志只记输入了几个字符。每个请求在执行前写一条，结束后再写一条。记录写不进去时，这个请求会被拒绝，MirrorUse 暂停，并在浮动列表里说明原因。
- **日志被改动会被发现。** 日志在 `~/Library/Application Support/MirrorUse/audit/`（只能追加的文件）。每行和上一行用哈希串起来，并用钥匙串里的密钥签名；最新一条也记在钥匙串里。改、插、调换或删除行都会被发现；密钥还在而日志文件被删，也会被发现。MirrorUse 随后以暂停状态启动，并在浮动列表里提示你。每条记录还会同步一份到 macOS 统一日志，只有管理员能清除：`log show --predicate 'subsystem == "io.github.leizikang.iphonemirroruse"'`。日志文件和钥匙串条目都没了时，MirrorUse 会先去统一日志（以及管理员副本）里找以前的记录，找到就不当作首次安装。
- **换新版要你点头。** 安装的 MirrorUse 被替换后（重新编译、升级或别的原因），正在运行的 App 不会自己切过去：Agent 全部暂停，浮动列表和菜单栏提示「MirrorUse was replaced（旧版本 → 新版本）」。你恢复（Touch ID 或密码）就是接受新版，MirrorUse 随后重启到新版本。用别的方式直接启动被替换的副本，也会以暂停状态启动，因为日志记着上次运行的是哪个可执行文件。审计日志会记下这件事和新旧版本号。
- **有些 App 不让 Agent 碰。** Agent 不能读取、操作或登记：MirrorUse 自己、系统设置、钥匙串访问、密码 App、密码管理器、终端类 App、脚本编辑器、自动操作、快捷指令、活动监视器、Agent 类 App（Claude、Codex/ChatGPT、Antigravity、Cursor、VS Code、Windsurf）和 Surge。这些地方能让 Agent 批准自己的权限、执行命令、读到密码或改网络保护。App 发现和 `status` 的结果里也不会出现它们（包括窗口标题）。名单写在代码里，没有 Agent 能改的设置。这是一份黑名单，没列到的 App 不受限（见[已知限制](#已知限制)）。
- **暂停就是全部停手。** 暂停时，所有读取或操作 App 的请求都会被拒绝，包括 `status` 和 App 发现。`mirror-use doctor` 仍会显示权限、安装位置和日志状态。

- **管理员副本和由管理员助手掌握的暂停（仅限属于 root 的安装）。** 用 `./scripts/build-app.sh --system` 装成属于 root 的副本后，MirrorUse 会登记一个以 root 运行的小助手（只需批准一次：系统设置 › 通用 › 登录项与扩展 › 允许在后台，输入管理员密码）。它在 `/Library/Application Support/MirrorUse/audit` 里单独记一条链：目录属于 root，文件带系统级只追加标志（用 `rm` 也删不掉、截不断、改不了名），目录、文件和签名密钥都只有 root 能读（日志里有 Agent 打字的全文），用 `sudo mirror-use audit --admin` 查看。暂停与否也由它说了算：MirrorUse 启动时会问它，它说暂停、不回答、或者它有而用户日志里没有的记录，MirrorUse 都以暂停状态启动。装在用户可写的位置（比如 `~/Applications`）时，MirrorUse 不会登记助手，会撤掉旧版本在那里登记的助手，助手自己也拒绝运行；`mirror-use doctor`、`mirror-use audit` 和浮动列表会提示管理员副本没开以及原因。

用 `mirror-use audit [--tail N]` 检查日志：它会校验两条链，并显示你那份日志最近的记录。日常校验只读最新一天的文件，之前已经结束的日子用签过名的检查点，所以日志变长也不会变慢；`mirror-use audit --verify` 会逐行重读所有文件（只有它能发现旧文件被原地改动且大小不变）。`mirror-use doctor` 会显示安装位置和签名方式。

### 这些保证的前提

默认装法（`~/Applications`，没有助手）就是保证弱一档的那一列；属于 root 的安装是可选的加强。两列都假设 Agent 没有用表里没列的办法存心绕过 MirrorUse，见[已知限制](#已知限制)。

| 以你身份运行的程序…… | 默认：`~/Applications`（没有助手） | 可选：属于 root 的安装 + 已批准助手 + 签名私钥使用时要你确认 |
|---|---|---|
| ……替换 MirrorUse | 做得到；Agent 会暂停，直到你接受新版，除非新版被改成跳过这项检查（见签名私钥） | 做不到（文件属于 root） |
| ……启动一份旧的已签名 MirrorUse | 做得到；macOS 仍然信任它（安全更新后请删除旧副本） | 做得到；macOS 仍然信任它，比助手更早的版本不会问助手暂停状态 |
| ……删除或修改用户日志 | 密钥或统一日志里的记录还在时会被发现；日志文件、两条钥匙串条目都删掉，且统一日志的保留期（几天到几周）也过了，就看起来像首次安装 | 会被发现；管理员副本里每条都在；MirrorUse 以暂停状态启动 |
| ……清掉暂停 | 做得到：统一日志里没有 MirrorUse 记录后，删掉日志文件和两条钥匙串条目即可 | 无法通过 MirrorUse 的日志清掉：暂停由管理员助手掌握（第 2 行的旧副本会无视它） |
| ……读日志 | 能读你那份（那是你的文件），包括打字内容 | 能读你那份；管理员副本要 `sudo` |
| ……读日志密钥或伪造记录 | 只有拿到你的签名私钥才行 | 只有拿到你的签名私钥才行 |

**签名私钥是信任的根。** 权限、钥匙串条目和管理员助手都凭签名认 MirrorUse。如果证书私钥使用时不询问你（登录钥匙串里的证书默认如此），任何有 shell 的 Agent 都能把自己的程序签成 MirrorUse：读到日志密钥、写假记录；在属于 root 的安装下，它仍然换不掉已安装的 App，但能给管理员助手发假记录，包括恢复。把私钥设成每次使用都询问（见[授权](#2-授权只需一次)）。

**还防不住的。** 以 root 运行的程序（或者管理员自己）仍然可以改这份副本。这份副本从你批准助手时开始记录，之前的记录只在用户副本和统一日志里。另外，如果某个 Agent 的宿主 App（终端、IDE）自己有辅助功能权限，它可以不经过 MirrorUse 直接操作 App：辅助功能和屏幕录制权限只给 MirrorUse.app。

## 已知限制

- **受保护名单是黑名单。** 只包括上面列出的 App。没列到的终端、IDE、浏览器和系统弹窗进程（WezTerm、Zed、JetBrains IDE、Xcode、Safari、Chrome、由其他进程弹出的密码框……）都可以被操作。只登记你想让 Agent 用的 App，不要登记这些。
- **调用者身份是尽力识别。** 日志里的 Agent、模型和 effort 取自进程名和启动参数。程序可以冒充别的 Agent（把可执行文件命名为 `codex`、随便带一个 `--model`），也可以脱离父进程，让链上看不到 Agent。把这些字段当作"调用者看起来是谁"，不是证明。
- **iPhone 上没有按 App 的限制。** 通过 iPhone 镜像，Agent 能看到、能点手机上显示的一切，包括带验证码的短信、设置和银行 App。让 Agent 操作的手机，建议关闭免密支付（例如 Apple Pay 快捷模式，或支付 App 里的小额免密）。MirrorUse 识别不出 iPhone 上的密码框（它看到的是屏幕画面），所以在 iPhone 上输入的文字会全文记录。
- **自己有权限的 App 可以绕过 MirrorUse。** 如果终端、IDE 或 Agent 桌面端自己有辅助功能或录屏权限，在里面运行的 Agent 可以直接操作或读取 App，没有光效、没有记录、Stop 也管不到。这取决于你把这些权限给了谁；只给 MirrorUse.app。
- **旧的已签名副本仍被信任。** macOS 凭签名认 MirrorUse，所以安全修复之前的副本（旧的 `MirrorUse.app`，或它在任何地方的拷贝）仍有 MirrorUse 的权限和钥匙串访问，却没有修复。升级后请删除旧副本；怀疑被用过的话，在辅助功能和录屏里移除 MirrorUse 再重新授权。
- **日志里有 Agent 打的字。** 你那份日志保留打字全文（Mac 密码框除外），任何以你身份运行的程序都能读。管理员副本只有 root 能读。

## 怎么看结果

- **读屏（snapshot）** 列出文字及其编号（`@5`）和位置。Mac App 里还会列出辅助功能控件，标为 `<button>`、`<tab>`、`<input>`，包括文字识别读不到的图标按钮和浅色占位文字；没有名字的图标按钮显示为 `"icon" <button>`（比如返回箭头）。被列表边缘或底栏挡掉一半的行会被去掉，深色页面也能读。
- **点击 Mac App** 时通过辅助功能直接按下控件（`deliveryMethod: AXPress`），在任何显示器上、被其他窗口挡住也有效。按文字点击（`@编号` 或 `text=`）时，只按名字和目标一致的控件，不会按到被固定顶栏盖住的隐藏元素。长按、双击和 iPhone 镜像用鼠标事件。
- **`--settle`** 等画面不再变化；如果新画面还是空白或在加载，最多再等 1.5 秒，所以 `--observe snapshot` 拿到的是跳转后的页面。
- **`text=` 目标** 优先完全一致的文字，其次是控件，再其次是包含它的文字；用 `text="精确文字"` 或 `occurrence` 在多个匹配中挑选。读屏之后画面变了，`@编号` 会按文字重新定位，找不到就报错并要求重新读屏。
- 回执里出现 **`WARNING:`**，说明操作可能没生效：`--settle` 之后画面没变，或打的字在屏幕上看不到。继续之前先看一下屏幕。
- `focusStolen` 和 `cursorMoved` 应该一直是 `false`。在 iPhone 镜像上，`scroll` 会让窗口短暂到前台（苹果不接受后台滚动），然后全部恢复原样；如果到不了前台（其他 App 占着焦点），就什么都不发，直接报错，不会假装成功。
- iPhone 上的 **`--clear`** 会逐字删掉输入框里的文字，不管点击后光标落在哪里。
- **`batch`** 只有 `actions` 是必填；请求写错时会指出缺了或写错的是哪个字段。
- 命令行默认输出一行回执（加 `--observe snapshot` 时附屏幕文字），加 `--json` 看完整结构。

## 升级

```bash
git pull
./scripts/build-app.sh            # 或 --system，然后运行打印出的 sudo 命令
```

Agent 会暂停，直到你接受新版：在菜单栏或 MirrorUse 窗口里恢复（Touch ID 或密码），MirrorUse 随后重启到新版本。已连接的 MCP 服务（只负责把请求转给 App）会自己切到新版本。如果这次升级修了安全问题，请删除你手上其他的 `MirrorUse.app` 副本（见[已知限制](#已知限制)）。`mirror-use --version`、`mirror-use doctor` 以及 `mirror_status` 的 `build` 字段会显示当前运行的是哪一版。

## 常见问题

| 现象 | 处理 |
|---|---|
| 某项权限显示未授权 | 打开 MirrorUse 窗口，用 **Open Settings** 授权；录屏授权后点 **Restart MirrorUse**。 |
| iPhone 镜像显示 `state=in_use` | 把 iPhone 锁屏；手机在使用时镜像会暂停。 |
| `App '<id>' is not running` | 打开那个 App（可以留在后台），或用 `mirror-use app list` 核对 id。 |
| iPhone `scroll` 报错 "could not be brought to the front" | 其他 App（常见是全屏游戏）占着焦点。改为点击屏幕上能看到的内容，或退出全屏后重试。 |
| 菜单命令或按键报错 "is in front and another of its windows is active" | 用户正在用这个 App 的另一个窗口；稍后再试，或点 Agent 自己窗口里的按钮。 |
| Xcode 的 Build / Run 没反应（`--settle` 后有 `WARNING:`） | Xcode 只在前台时执行这些命令：加 `--foreground`。如果报错 "is showing a dialog"，需要先有人处理那个对话框。 |
| 菜单栏里看不到 MirrorUse | 菜单栏放不下时 macOS 会隐藏图标。在 MirrorUse 窗口里改为显示在 **Dock**。 |
| `mirror-use audit --admin` 提示要用 sudo | 管理员副本只有 root 能读：`sudo mirror-use audit --admin`。 |
| MirrorUse 暂停了，Agent 恢复不了 | 设计如此：在菜单栏或 MirrorUse 窗口里恢复（Touch ID 或密码）。 |
| `<App> is protected` | Agent 不能通过 MirrorUse 操作这个 App，这一步请自己做。 |
| 浮动列表提示「MirrorUse was replaced」 | 装了新版。是你装的就恢复（Touch ID 或密码）；不是你装的，先查清是什么替换了它。 |
| `doctor` 显示管理员审计日志 OFF（安装位置用户可写） | 用 `./scripts/build-app.sh --system` 安装并运行打印出的命令，再到登录项里批准 MirrorUse。 |
| 浮动列表提示审计日志校验失败 | 运行 `mirror-use audit` 看哪些记录有问题，看过后在菜单栏恢复。 |
| Agent 好像在用旧代码 | 对比 `mirror-use --version` 和 `git log -1`，重新运行 `./scripts/build-app.sh`。 |

---

## 常用 CLI 示例

```bash
# 文字优先的读屏（约 0.3–0.8 秒）：编号、位置、控件
mirror-use snapshot
mirror-use --app notes snapshot

# 读屏并附带标注截图
mirror-use snapshot --with-screenshot /tmp/snap.jpg --annotate

# 按编号、文字或坐标点击；等画面稳定后重新读屏
mirror-use click @4 --settle --observe snapshot
mirror-use click "text=信息" --settle --observe snapshot
mirror-use click --x 120 --y 300

# 点输入框、清空、输入中英文、回车
# （短文本纯后台零剪贴板直输；iPhone 长中文/中英混排/多行自动走 MirrorUse 托管原子粘贴并还原原剪贴板）
mirror-use fill --target @2 --text "全栈工程师" --clear --enter --settle --observe snapshot

# 先写入 MirrorUse 私有剪贴板（不碰 Mac 全局剪贴板），再原子粘贴并防外部污染检测/还原
mirror-use clipboard set "Hello，这是一段较长的中英混排消息" --slot draft
mirror-use clipboard paste --slot draft --target @2 --settle --observe snapshot

# 一次调用执行多步
mirror-use batch --json '{
  "actions": [
    {"op": "click", "target": "text=搜索"},
    {"op": "type", "text": "备忘录", "pressEnter": true}
  ],
  "observe": "snapshot"
}'

# 多窗口的 Mac App：列出窗口、读其中一个、用它的菜单
mirror-use --app xcode status
mirror-use --app xcode --window MyApp snapshot
mirror-use --app xcode --window MyApp menu "View > Navigators > Find"

# 看完整 JSON 而不是精简回执
mirror-use click @4 --observe snapshot --json

# 经验包（Agent 之间共享的 App 经验）
mirror-use pack list --match
mirror-use pack get ios-system
mirror-use pack run ios-system open_app_via_spotlight --param app_name=备忘录
mirror-use pack learn my-app "输入后约 2 秒才出结果" --hint "搜索"

# MirrorUse 窗口、权限和版本
mirror-use window
mirror-use permissions
mirror-use --version
```

---

## 更新日志与更新频率

![更新频率](./assets/changelog-activity.svg)

完整变更记录见 [`CHANGELOG.md`](./CHANGELOG.md)（图表由 `node scripts/update-changelog-chart.mjs` 基于 `git log` 自动生成）。

---

## 开源协议

MIT — 详见 [`LICENSE`](./LICENSE)。
