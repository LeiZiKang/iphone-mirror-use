<p align="right">
  <a href="./README.md">English</a> | <strong>简体中文</strong>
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
  - 既是插件式多应用路由（所有 17 个 MCP 工具与 CLI 命令均支持 `app` / `--app` 参数），也是一层显式安全白名单——Agent 只能操作你放进 `apps.json` 的 App。
  - 每个 App 拥有独立的 `@1..@N` 快照引用表；Mac 版 iOS App 自动走 **100% 后台 `AXScroll`**（`AXScrollDownByPage` / `AXScrollUpByPage`），连滚动都完全不抢焦点、不动鼠标。
- **Metal GPU 实时状态浮层 + 菜单栏急停开关（`MirrorUse.app`）**：
  - Agent 操作目标窗口时，**Metal 着色器**沿窗口真实轮廓（含 iPhone 镜像的圆角）画一圈柔和的光：动作进行中变亮，点击处出现涟漪，读屏时一道光带自上而下扫过；窗口上方的小胶囊显示当前动作（如 `51job  Tapping “搜索”`）。可在菜单栏 **Glow Style** 里切换 Violet / Sapphire / Frost / Mint，暂停时固定为琥珀色；用 `mirror-use hud-demo [--theme violet] [--screen 显示器名]` 预览。浮层紧贴在目标窗口之上（被其他窗口遮挡时同样被遮住），会跟随窗口移动，淡出后完全不再绘制。
  - 完全鼠标穿透（`ignoresMouseEvents = true`）、绝不抢焦点（`canBecomeKey = false`）、对截屏与 OCR 完全不可见（`sharingType = .none`），淡出空闲后渲染循环暂停，实测 **0.0% CPU 占用**。
  - 顶部 **菜单栏状态图标** 实时展示当前操作 App、最近操作记录，并提供一键 **暂停 / 急停开关**（也可命令行 `mirror-use pause` / `mirror-use resume`）。
- **可扩展的「经验包」体系（Experience Packs / Playbooks）**：
  - 类似插件/商店的 JSON 规范，存放在 `~/.config/iphone-mirror-use/packs/<app-id>.json`。
  - 支持**屏幕自动匹配**（`mirror_pack_list`）、**沉淀避坑提示与禁区**（`tips` / `dangerZones`）、**一键运行参数化配方**（`mirror_pack_run`，支持 `{{param}}` 模板变量），也支持 **Agent 在实操中自己总结并保存新经验**（`mirror_pack_save`）。

---

## 快速安装

```bash
git clone <repo-url> iphone-mirror-use
cd iphone-mirror-use

# 运行单元测试
swift test

# 编译 Release 版本、打包 ~/Applications/MirrorUse.app 并软链 ~/.local/bin/mirror-use
./scripts/build-app.sh

# 检查权限与 iPhone Mirroring 窗口状态
mirror-use doctor
```

> **权限提示**：如果 Antigravity / Claude Code / 终端本身已授予「辅助功能」和「录屏」权限，工具会通过自动直连模式开箱即用；也可以一次性给 `~/Applications/MirrorUse.app` 授权，让本机所有 Agent 共享持久守护进程。`build-app.sh` 会自动检测本机 `Apple Development` 证书签名，后续重新编译不会让 TCC 权限失效。

---

## 接入 Antigravity / Claude Code（MCP）

### Claude Code

```bash
claude mcp add iphone-mirror-use -- ~/.local/bin/mirror-use mcp
```

### Antigravity / Claude Desktop / Cursor (`mcp_config.json`)

```json
{
  "mcpServers": {
    "iphone-mirror-use": {
      "command": "/Users/<你的用户名>/.local/bin/mirror-use",
      "args": ["mcp"]
    }
  }
}
```

仓库同时内置了 Agent Skill（[`skills/iphone-mirror-use/SKILL.md`](./skills/iphone-mirror-use/SKILL.md)），并支持随时运行 `mirror-use skill` 打印与当前版本匹配的精简操作手册。

---

## 常用 CLI 示例

```bash
# 文本优先极速快照（约 350ms，返回 @1..@N 引用）
mirror-use snapshot

# 快照 + Set-of-Mark @ref 标注图
mirror-use snapshot --with-screenshot /tmp/snap.jpg --annotate

# 后台精准点击（支持 @ref、text=... 或坐标，零抢焦点、零动鼠标）
mirror-use click @4 --settle --observe snapshot
mirror-use click "text=消息" --observe snapshot

# 原子化点击输入框 + 清空 + 后台中英文打字 + 回车 + 返回新快照（不碰剪贴板）
mirror-use fill --target @2 --text "全栈工程师" --clear --enter --settle --observe snapshot

# 单次批量编排多步操作
mirror-use batch --json '{
  "actions": [
    {"op": "key", "key": "spotlight"},
    {"op": "wait", "ms": 450},
    {"op": "type", "text": "备忘录", "pressEnter": true}
  ],
  "observe": "snapshot"
}'

# 经验包（Playbooks）
mirror-use pack list --match
mirror-use pack get ios-system
mirror-use pack run ios-system open_app_via_spotlight --param app_name=备忘录
mirror-use pack learn my-job-app "点击搜索后等待约 3 秒再读联想列表" --hint "职位"
```

---

## 开源协议

MIT — 详见 [`LICENSE`](./LICENSE)。
