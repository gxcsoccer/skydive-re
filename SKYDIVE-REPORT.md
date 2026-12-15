# Skydive 逆向分析与能力复刻报告

- 分析日期：2026-12-15（Asia/Shanghai）
- 本机目标：`/Applications/ChatGPT.app/Contents/Resources/Skydive.app`
- 复刻实现：[SkyDiveClone](Sources/SkyDiveClone/)（Swift 5.9+ / AppKit + SwiftUI，macOS 14+）
- 公开模型：`gpt-6.1-terra`（Responses API，`computer` tool）

## 0. 结论摘要

1. **Skydive 不是 Electron 页面，而是嵌套在 ChatGPT.app 里的独立原生 macOS App**。它位于 `Contents/Resources/Skydive.app`，Bundle ID 为 `com.openai.sky.dive`，还有一个兼容软链 `Hyperdrive.app -> Skydive.app`。ChatGPT 的 Electron 外壳（`app.asar` / `webview.asar`）负责启动、更新、设置、快捷键与设置 socket 管理。
2. **原生 Skydive 的架构核心是“Codex app-server + LiveKit WebRTC + 桌面捕获/控制 + 命令式模型交互”**。二进制字符串给出了 `app-server --listen stdio://`、`https+skydive-v1://chatgpt.com/realtime/sd`、`/realtime/sd`、`/v1/connect`、`Skydive RemoteScreen v2`、`Skydive WebRTC reservation v1`、`Skydive v1` 事件协议等强证据。
3. **Skydive 的模型输出是“按行命令”，不是直接返回 JSON action**。二进制里固化了完整的 `move / scroll / click / drag / text / drawing / pointerAngle / confirm / press / hold / symbolicHotKey / task / sleep / wait / release / clearAnnotations` 动作词表，以及 `line / rect / circle / arc / polyline / label / platter` 绘图语法和 `Start each command on its own line.` 等提示片段。
4. **官方公开 API 已经提供了复刻核心能力的等价件**：`gpt-6.1-terra` 支持 Responses API 的 `computer` tool，单次 `computer_call` 可以携带有序的 `actions` 数组；`computer_call_output` 回传最新截图即可继续下一轮。语音用 `gpt-4o-transcribe` 做分段转写，Overlay 则复刻 Skydive 的命令语法。
5. **本仓库交付了一套可运行的原生复刻**：[SkyDiveClone](Sources/SkyDiveClone/) 完成了浮窗、文字/语音输入、主屏捕获、批量动作、模型光标、屏幕标注、打断接管、安全确认、TTS、会话日志、离线单测、真实 API Mock E2E、真实桌面端到端测试和 App Bundle 打包。核心链路已用真实桌面的 Fixture App 验证；GUI 实测 4 次模型请求、点击 + 两次 Overlay 命令、14 秒完成任务并显示答案。
6. **与原生 1:1 的差异集中在“私有实时传输与周边产品化能力”**：ChatGPT 后端私有的 `/realtime/sd` 连续音视频 token 流、多显示器缩略图、任务笔记/永久记忆、用量额度、远程桌面与完整设置 UI 没有照搬。本复刻使用公开 API 的“批次动作 + 每批新截图”链路；它是能力复刻，不是对私有协议或二进制的替换补丁。

## 1. 目标对象与证据边界

### 1.1 本机对象

| 项目 | 观测值 |
| --- | --- |
| App 路径 | `/Applications/ChatGPT.app/Contents/Resources/Skydive.app` |
| 兼容别名 | `Contents/Resources/Hyperdrive.app -> Skydive.app` |
| CFBundleIdentifier | `com.openai.sky.dive` |
| 版本 / Build | `26.1213.1002518` / `1002518` |
| `SkydiveCommitSHA` | `8669f6d18f21afd95f8c96c3555a3cce6f89c687` |
| 主二进制 | `Contents/MacOS/Skydive`，arm64，约 17 MB |
| 主二进制 SHA-256 | `c6dfa0abf5501b8c53484a120be7c5f487249180c50e381c9316dc7205dcf172` |
| Helper | `Contents/SharedSupport/SkydiveHelper.app/Contents/MacOS/SkydiveHelper`，arm64，约 249 KB |
| Helper SHA-256 | `49b0bf9cd43968827a6a3bc9f030485003a3d24f0cd6f8b191e1b7e51535a83a` |
| 主 App 权限 | Application Group `2DC432GLL2.com.openai.sky.Skydive`、Apple Events、Audio Input |
| Helper 权限 | App Sandbox；Bundle ID `com.openai.sky.dive.agent` |
| LaunchAgent 标签 / MachService | `com.openai.sky.dive.agent` |
| 签名 | Developer ID Application: OpenAI OpCo, LLC (`2DC432GLL2`) |
| 主要链接 | `LiveKitWebRTC.framework`、`ScreenCaptureKit`、`AVFoundation`、`VideoToolbox`、`CoreMedia`、`Metal`、`SwiftUI`、`AppKit`、`Carbon`、`ApplicationServices`、`Network`、`WebKit` |
| 宿主壳 | ChatGPT.app 为 Electron 应用，含 `Contents/Resources/app.asar` 与 `webview.asar` |

主 App 的 `Info.plist` 还给出了四项能力开关：`SkydiveSupportsBackgroundLaunch`、`SkydiveSupportsHostReturn`、`SkydiveSupportsSettingsHelper`、`SkydiveSupportsWorkspaceLaunch`。这解释了它为什么能独立启动、后台常驻、保留全局启动快捷键，并在更新前与 ChatGPT 宿主交接运行状态。

### 1.2 使用了哪些 REA 证据

本次使用本机 `rea` 6.8.0 与已连接的 REA MCP：

- `open_binary` 打开主二进制与 Helper，确认目标格式、架构与 SHA-256。
- `mcp__rea__inspect_macho`（`detail: summary`）返回主二进制 Mach-O 摘要：5 个 segment、99 条 load command、80 个依赖、1 个 entrypoint、5556 条返回的 import 等；Evidence：
  - parent `ev_08c8fd7f...` → summary `ev_c48de0c98555db3faded1e1316430d6b5adf2fb1ad9419d5e99dc0ad80977cb9`
- Helper 上执行 `binary_overview`、`list_procedures`、`search_strings`：
  - overview `ev_c9d9a5ce67b3d837ba52a499e6eaed7b8122aae91f89951d597692aab4284e70`
  - string search `ev_b3e6af779991a2140192b8a30af83bc5c7224458542ac4dd0d50540b7221f6eb`
  - 证明 Helper 是 Swift 写的 `ShortcutAgent / ShortcutClient`，使用 Carbon `RegisterEventHotKey`、`CopySymbolicHotKeys`、XPC `NSXPCConnection(machServiceName:)`，并带有 `SkydiveShortcutAgent`、`SkydiveShortcutClient`、`skydive.borrowedSpotlightShortcut` 等字符串。
- 主二进制 17 MB 且为 stripped Swift；Ghidra 全量 `binary_overview / search_strings` 调用在 MCP 请求时限内超时。因此主 App 的后续分析采用 **Mach-O 摘要 + 符号/类型名 + 字符串常量 + 官方资料与开源对照**，没有把未看过的反编译结果写成结论。

证据分级约定：

- **观测**：直接来自本机文件、Mach-O 摘要、`strings` 或本机运行的 App/日志。
- **推断**：由多个字符串、类型名、官方文档交叉得到，但没有抓到完整私有报文。
- **未知**：未验证的私有 API 字段、鉴权 header、完整 system prompt、所有事件 JSON 细节。

### 1.3 关键字符串与类型证据

主二进制 `strings -a` 共约 5.97 万行。关键证据如下（均为观测）：

**协议与连接**

| 字符串 / 类型 | 含义 |
| --- | --- |
| `app-server`、`--listen`、`stdio://` | 与 Codex app-server 的 stdio 连接 |
| `https+skydive-v1://chatgpt.com/realtime/sd` | Skydive 专用实时信令 URL scheme |
| `/realtime/sd`、`/v1/connect` | 实时会话 / 连接路径 |
| `Skydive RemoteScreen v2` | 远程屏幕协议标识 |
| `Skydive WebRTC reservation v1` | WebRTC 预约标识 |
| `Skydive v1`、`skydive_v1_event` | 事件通道协议版本 |
| `Skydive session.created did not match the WebRTC answer.` | 会话握手校验 |
| `Reserved WebRTC channel did not open. Trying a regular offer.` | 先尝试预约通道，失败回退普通 offer |
| `Missing the local WebRTC offer.`、`Invalid WebRTC answer.` | SDP 交换错误 |
| `Timed out waiting for Skydive session.created.` | 握手超时 |
| `SkydiveProtocol`、`SkydiveTransceiver`、`TransceiverPeer`、`RemoteDesktopPeer`、`RemoteDesktopConnection`、`WebRTCReservation`、`SkydiveDataChannel` | 协议类型名 |

**事件与命令**

| 字符串 / 类型 | 含义 |
| --- | --- |
| `computer.commands`、`computer.command.results`、`computer.input.nack` | 命令下发、结果回报、Nack |
| `computer.label.updated`、`computer.safety.started`、`computer.safety.finished` | 标签更新、安全检查生命周期 |
| `input.text.append` | 文本输入追加 |
| `computer.inspect.started`、`tool.result.submit` | 检查、工具结果提交 |
| `telemetry.report`、`frame_token_totals`、`input_video_capture_ntp_ms`、`capture_to_first_accepted_token_ms` | 遥测指标 |
| `session.created`、`session.history`、`session.state_snapshot`、`session.answer` | 会话与历史/状态快照事件 |
| `Expected Skydive command batch`、`Invalid Skydive command.`、`Skipped Skydive command: stale input context.` | 命令解析与陈旧输入上下文丢弃 |
| `Start each command on its own line. release takes no arguments and clears all holds.` | 系统提示片段，说明模型输出按行命令 |
| `Earlier commands may already have taken effect. Use this picture to decide what to do next. Do not repeat those actions blindly.` | 每帧反馈提示 |

**模型动作词表（来自 `SkydiveProtocol` / `DesktopControl` 附近字符串）**

`move`、`scroll`、`click`、`drag`、`text`、`drawing`、`pointerAngle`、`confirm`、`press`、`hold`、`symbolicHotKey`、`task`、`legacyTask`、`sleep`、`wait`、`cancelConfirmation`、`release`、`clearAnnotations`；鼠标按键 `left / right / middle`；键名 `command / shift / option / ctrl / enter / return / backspace / escape / pageup / pagedown / home / delete / left / right / down / equal / minus / left_bracket / right_bracket / apostrophe / semicolon / backslash / comma / slash / period / grave` 等；姿态 `press / hold / release / cancelConfirmation / clearAnnotations`。

**坐标与步速**

- `The Cursor speed preset at session start is …`、`deliberate`、`balanced`、`fast`。
- `Ordinary moves on a local capture target use logarithmic timing calibrated to those rates at 600 points.`
- `Skydive pointer quiet period milliseconds`、`keyboardQuietPeriodMilliseconds`、`clickQuietPeriodMilliseconds` 等偏好项。
- `Use confirm MILLISECONDS X,Y with a positive duration.`、`Use scrollDY or scrollDY,DX with integer pixels.`、`Use sleep or sleepMILLISECONDS.`、`Use wait TIMESTAMP ...`、`Use moveX,Y ...`、`Use move X,Y [SPEED].`

**屏幕捕获、音频与编码**

- `ScreenCaptureKit`、`DesktopCapture`、`ScreenCaptureSettings`、`LocalDisplayCapture`、`PaddedScreenCapture`、`RemoteCaptureFeed`。
- 视频编码候选 `avc1 / avc3 / hvc1 / hev1`。
- `Skydive audio requires 48 kHz stereo PCM.`、`skydive.opusPacketMilliseconds`、`skydive.audioSampleRate`、`skydive.audioWindowSeconds`。
- 多显示器：`Display IDs in thumbnail order ...`、`The large view follows the mouse by default.`、`Thumbnails may be stale or gray. Click a thumbnail (moveX,Y then click) to peek.`。

**控制与安全**

- 类型：`DesktopControl`、`DesktopInput`、`DesktopDrawingOverlay`、`AccessibilitySupport`、`RemoteInputExecutor`、`VirtualInputRouter`、`VirtualCursor`、`PointerController`、`UserInputInterruption`、`PhysicalInputMonitor`、`SyntheticAppFocusEnforcer`、`SystemFocusStealPreventer`、`AXEnablementAssertion`。
- `macOS is blocking keyboard and mouse events. Allow Skydive in System Settings … Accessibility, then reconnect.`
- `A review is pending. Click or press a key when ready, or use confirm cancel to dismiss it.`
- `Blocked or interrupted by user input.`、`The rest of the affected reply was skipped. All held keys, modifiers, and mouse buttons were released.`
- `IOHIDPostEvent + HID Manager`、`CGEvent (Pointer Lock)`、`IOHID relative move is too large`。

**Overlay 绘图语法（观测到原文）**

```text
line X1,Y1,X2,Y2 [COLOR] [stroke COLOR] [width N] [id NAME]
rect X1,Y1,X2,Y2 [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]
circle CX,CY,R [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]
arc CX,CY,R,START,END [COLOR] [stroke COLOR] [width N] [id NAME]
polyline X1,Y1 X2,Y2 ... [COLOR] [stroke COLOR] [width N] [id NAME]
label X,Y [COLOR] [style STYLE | size N] [font "NAME"] [emphasized] [id NAME] : TEXT
platter X1,Y1,X2,Y2 [tint COLOR] [radius N] [id NAME]
```

配套文案还给出 `COLOR` 支持颜色名、`#RRGGBB`、`#RRGGBBAA`，`STYLE` 支持 `largeTitle / title1 / title2 / title3 / headline / body / callout / subheadline / footnote / caption1 / caption2`，以及“A label with a colon only accepts text after the colon”等规则。复刻实现沿用了这套语法，并额外加了便于模型使用的 `arrow` 命令。

**任务、历史与记忆（数据库 schema 字符串）**

- `context_inputs`、`context_input_media`、`context_windows`、`context_items`、`history_sessions`、`history_entries`、`history_assistant_chunks`、`tasks`、`task_notes`、`note_files`、`task_meta`、`rtc_reservation` 等 SQLite 表名。
- 相关文案：`Permanent memory`、`Reset Skydive's memory`、`Task notes`、`<task_notes task_id=...>`、`skydive.permanentMemoryWords`。
- 说明原生 Skydive 有任务笔记、永久记忆、历史回放、任务队列与状态快照；本复刻只实现了“会话文本上下文 + JSONL 日志”的轻量版本。

### 1.4 ChatGPT Electron 外壳中的集成证据

对 `Contents/Resources/app.asar` 做字符串检索，可看到：

- 常量 `"Skydive"` 与 `gate:"codex-app-skydive"`；
- 功能开关 `SkydiveSupportsBackgroundLaunch / SkydiveSupportsHostReturn / SkydiveSupportsSettingsHelper / SkydiveSupportsWorkspaceLaunch` 的检查；
- 启动辅助进程时设置环境变量 `SKYDIVE_HELPER`、`SKYDIVE_SETTINGS_SOCKET`、`SKYDIVE_SETTINGS_TOKEN`、`SKYDIVE_BACKGROUND_LAUNCH`；
- 在 `/tmp/codex-skydive-*` 下创建 `settings.sock` 并生成 32 字节随机 token；
- 兼容旧名 `Hyperdrive`：把 `Open Hyperdrive` 文案改为 `Open Skydive`、`Stop Hyperdrive` 改为 `Stop Skydive`；
- `Skydive setup confirmed removing Mini's matching shortcut`、`expectedAgentBuild`、更新时检查正在运行的 Skydive / Helper 等逻辑。

`webview.asar` 中可见设置页路由 `/settings/native-companion` 与 `settings.skydive.core.title = "Skydive settings"`、debug 项 `Skydive composer`。

### 1.5 官方资料对照

**OpenAI 发布页：Meet Skydive（2026-12-14）**

- 定位：通过说话或打字告诉模型要做什么，实时看它操作屏幕；声称比现有 ChatGPT computer use 快 10 倍以上。
- 机制：实时把整个桌面的视频流送给模型，而不是旧 computer use 的“请求截图 → 等模型 → 再请求截图”循环；语音作为音频 token 直接进入模型。
- 速度：同一模型 `GPT-6.1 Terra` 下，Default 档位响应速度约 17×，Fastest 约 26×；OSWorld 2.1 任务约 2 分钟，旧 computer use 约 11 分钟。
- 交互：可在同一会话内切换文字/语音；可流式覆盖图形、绘图、标注；可中途打断或改变方向；说话未结束就可能开始执行第一步。
- 可用性：先向 EEA/UK/CH 之外的 Pro 与全球 Business Premium 推出；有 Default 与 Fastest（Pro 500）两档模型速度，以及可调的鼠标速度/动作速度。
- 隐藏状态：`hyperdrive` 兼容名与原生 App 功能开关说明了从 Hyperdrive 到 Skydive 的改名轨迹。

**OpenAI Help Center：Using Skydive on your Mac**

- 需要 Screen Recording 与 Accessibility（或 Device Control and Data Access）；语音另需 Microphone。
- 默认快捷键 `Control + Space`；`Command + D` 在 Voice / Typing 间切换；1 秒内按两次 `Esc` 结束任务。
- 移动鼠标或打字可暂停 Skydive；可拖拽浮窗到上方角落。
- 用量与 ChatGPT Work、Codex 共享；后台监听也计费；5 小时或每周额度到 50% 会暂停询问，之后 60%–90% 提示。
- 隐私：不保留 Skydive App 的屏幕视频或麦克风音频，不用于训练；遇到安全关注时才保留提示文本、屏幕文本摘要或动作记录。

**OpenAI 开发者文档（GPT-6.1 Terra / Computer use / Realtime）**

- `gpt-6.1-terra`：文本/图像输入、文本输出；支持 Responses、Realtime、Live 等 endpoint；reasoning effort 有 `none / low / medium / high / xhigh / max`；工具调用要求 Responses API；Computer use 标注为 Supported。
- Computer tool 已从旧预览版 `tools: [{type: "computer_use_preview"}]` 迁移为通用 `tools: [{type: "computer"}]`（旧预览模型 `computer-use-preview` 文档对照 GA 模型示例为 `gpt-6.1-sol` / `gpt-6.2-sol`，Terra 同样支持）。
- `computer_call` 返回按序的 `actions` 数组；模型可一次请求 `click / double_click / scroll / type / wait / keypress / drag / move / screenshot` 的组合；应用执行后回传 `computer_call_output`，其 `output` 是 `computer_screenshot`，带 `image_url` 和 `detail: "original"`。
- `detail: "original"` 保留分辨率；如自行缩放截图，需要把模型坐标映射回环境坐标。
- Realtime API 当前 GA 流程使用 `/v1/realtime/client_secrets` 与 `/v1/realtime/calls`，浏览器/移动端以 WebRTC 传输音频与 `oai-events` data channel；Realtime 支持 image input 与 function/MCP tools，但公开文档里的 Realtime 计算机工具仍是 function/MCP 方式，不等价于私有 Skydive 的连续视频推理通道。

**OpenAI Codex 开源仓库的 app-server README（对照协议背景）**

`openai/codex` 的 `codex-rs/app-server/README.md` 记录了 `thread/realtime/start` 实验接口：支持 text/audio 输出、WebSocket 或 WebRTC SDP offer、`thread/realtime/sdp` 通知、v1/v2/v3 协议版本等。这证明 “app-server 作为实时会话控制器” 的设计与 Codex 公开实现同源；但 README 没有 Skydive `/realtime/sd` 与 `Skydive v1` 命令协议的实现，属于私有扩展。

参考链接：

- [Meet Skydive](https://openai.com/index/meet-skydive/)
- [Using Skydive on your Mac](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac)
- [GPT-6.1 Terra model docs](https://developers.openai.com/api/docs/models/gpt-6.1-terra)
- [Computer use](https://developers.openai.com/api/docs/guides/tools-computer-use)
- [Computer use integration recipes](https://developers.openai.com/api/docs/guides/tools-computer-use-integration)
- [Realtime API](https://developers.openai.com/api/docs/guides/realtime)
- [Realtime API with WebRTC](https://developers.openai.com/api/docs/guides/voice-webrtc)
- [codex app-server README (rust-v0.152.0)](https://raw.githubusercontent.com/openai/codex/rust-v0.152.0/codex-rs/app-server/README.md)

## 2. 原生 Skydive 架构还原

### 2.1 组件图

```mermaid
flowchart TD
    Host["ChatGPT.app Electron 壳<br/>app.asar / webview.asar"] -->|spawn + settings.sock/token| Sky["Skydive.app<br/>Swift / AppKit + SwiftUI"]
    Host --> Helper["SkydiveHelper.app<br/>com.openai.sky.dive.agent<br/>快捷键借用 / XPC"]
    Sky -->|app-server --listen stdio://| AS["codex app-server<br/>ChatGPT 登录态 / 线程与额度"]
    AS -->|凭据 / 会话信息| Sky
    Sky -->|HTTPS + WebRTC SDP| RT["ChatGPT backend /realtime/sd<br/>Skydive RemoteScreen v2"]
    Sky <-->|H.264/H.265 视频轨 + 48kHz PCM 音频轨 + Skydive v1 data channel| RT
    Sky --> SCK["ScreenCaptureKit<br/>DesktopCapture"]
    Sky --> DC["DesktopControl / AccessibilitySupport<br/>CGEvent / AX / 虚拟光标"]
    DC --> Apps["本机 App 与窗口"]
    SCK --> Screen["桌面画面"]
    Sky --> Overlay["Overlay：模型光标 / 标注 / 浮窗"]
    Sky --> Store["SQLite 历史 / 任务 / 笔记 / 记忆"]
```

### 2.2 会话时序（推断，结合观测字符串）

```mermaid
sequenceDiagram
    participant U as 用户
    participant App as Skydive.app
    participant S as codex app-server
    participant T as Skydive Transceiver (/realtime/sd)
    participant M as GPT-6.1 Terra (私有实时推理)
    participant D as 桌面/App
    U->>App: 输入文字或说话
    App->>S: 确认登录 / 获取会话凭据
    App->>App: 请求 Screen Recording / Accessibility / Mic
    App->>T: WebRTC offer（或 reservation）
    T-->>App: SDP answer + call/session id
    App->>T: data channel session.created 握手
    loop 连续双工
        App->>T: 视频帧（H.264/HEVC）+ 48kHz PCM + 输入文本
        T->>M: 实时音视频/文本 token
        M-->>T: 模型文本 / 按行命令 / 安全检查状态
        T-->>App: computer.commands / computer.label.updated / computer.safety.*
        App->>D: move/click/type/scroll/draw/confirm...
        D-->>App: 焦点、窗口、辅助功能树、输入结果
        App->>T: computer.command.results + 下一帧
    end
    App->>S: 归档 history/task state（按需）
```

关键流程说明（均标注证据性质）：

1. **宿主启动**（观测 + 推断）：ChatGPT Electron 侧生成 `/tmp/codex-skydive-*/settings.sock` 与随机 token，通过 `SKYDIVE_SETTINGS_SOCKET / SKYDIVE_SETTINGS_TOKEN` 启动原生 App。Electron 代码检查 `SkydiveSupportsWorkspaceLaunch`、`SkydiveSupportsHostReturn` 等开关；更新前等 Skydive 退出。
2. **快捷键 Helper**（观测）：`SkydiveHelper` 是 sandboxed XPC agent，注册 `com.openai.sky.dive.agent` MachService，可在主 App 不运行时保留全局快捷键（`SkydiveSupportsBackgroundLaunch`）。字符串显示它会对 macOS 的 Spotlight / 输入法快捷键做“借用”和冲突回退，并支持 `SKYDIVE` 自己的 `launcherShortcut` / `stopShortcut`。
3. **凭据与 app-server**（观测 + 推断）：主二进制包含 `app-server --listen stdio://`、`Skydive app server confirmed session.created`、`codex app-server exited before returning auth status`、`ChatGPTLoginSession`、`SkydiveAccount`、`SkydiveUsageMonitor`。推断它通过 Codex app-server 获取登录态、会话/模型配置与额度校验，而不是把 API Key 写进 App。
4. **实时传输**（观测 + 推断）：原生用 `LiveKitWebRTC.framework` 建立 peer connection。字符串中有“预约通道失败则普通 offer”、`Missing the local WebRTC offer`、`Invalid WebRTC answer`、`Timed out waiting for Skydive session.created` 等完整错误树。视频轨道会进行 H.264/HEVC 编码，音频要求 48 kHz stereo PCM；数据通道使用 `Skydive v1` 事件。
5. **屏幕捕获与多显示器**（观测）：`DesktopCapture` / `ScreenCaptureKit` 负责采集；提示模板提到“thumbnail order”的多个显示器、缩略图点击 peek、活动大图、坐标使用图片像素。当前 `ScreenCaptureService` 只抓主显示器。
6. **动作与控制**（观测）：`DesktopControl` 与 `AccessibilitySupport` 负责生成点击/拖拽/键盘事件、查询与断言辅助功能状态、维护虚拟光标、事件节流和用户输入监听。动作词表包含 `hold/release` 与 `key_hold/key_release/mouse_button_hold/mouse_button_release`，说明模型可执行按下保持和释放。
7. **安全与确认**（观测）：`computer.safety.started/finished`、`confirm MILLISECONDS X,Y`、`A review is pending`、`Cancel confirmation` 等字符串表明，模型可在敏感动作前要求本地用户确认或等待一段时间；安全问题被拦截时响应可能被跳过。
8. **打断接管**（观测）：`UserInputInterruption`、`PhysicalInputMonitor`、`PointerController`、`SyntheticAppFocusEnforcer`、`SystemFocusStealPreventer`；用户物理输入优先于合成输入，打断时会释放全部 held keys/modifiers/mouse buttons。
9. **状态与记忆**（观测）：SQLite schema 包含任务、笔记、历史条目、输入媒体切片、窗口等表，支持历史回放、任务状态快照与永久记忆；主二进制还出现 `Skydive memory update`、`Reset Skydive's memory` 等文案。

### 2.3 仍属未知的部分

- `/realtime/sd` 的鉴权 header、JSON 字段全集与服务器校验逻辑；
- `session.created / computer.commands / computer.command.results` 每个字段的精确 schema；
- 系统 prompt 全文（二进制里只能看到 template SHA 与若干本地提示片段）；
- 完整函数级数据流（本次未用 Ghidra 完成 17MB stripped Swift 的完整反编译）；
- 实时推理服务背后的模型推理拓扑与安全性实现细节。

这也是为什么复刻选择公开 API，而不是尝试调用私有接口。

## 3. 复刻方案

### 3.1 设计取舍

公开 API 中与 Skydive 最接近的是 `gpt-6.1-terra` 的 **Responses `computer` tool**：

- 同一个模型家族与同一套视觉/计算机操作能力；
- 一次 `computer_call` 可返回多个有序动作（相当于把 Skydive 的“按行命令”变成结构化 action batch）；
- 截图以 `input_image` / `computer_screenshot` 显式传入，不需要私有 WebRTC 推理通道；
- 与自定义 function tool 共存，可实现 Skydive 特有的 `skydive_overlay` 绘图能力。

语音部分使用两条公开端点：

- 输入：本地 AVAudioEngine + RMS VAD 检测说话段，输出 16-bit mono WAV，调用 `/v1/audio/transcriptions`（默认 `gpt-4o-transcribe`）转写为文字，再作为用户指令提交；
- 输出：macOS `AVSpeechSynthesizer` 朗读最终答复（仅在麦克风开启且 `SKYDIVE_SPEAK=1` 时）。

这套方案牺牲了原生 `/realtime/sd` 的连续视频、音频 token 流和极低首 token 时延，但保留了用户可见的完整工作流：**说话/打字 → 看当前屏幕 → 批量点击输入 → 看新截图纠错 → 继续直到完成 → 画圈讲解 → 暂停/接管**。

### 3.2 数据流

```mermaid
flowchart LR
    U["文字输入 / 语音 VAD"] --> C["SkydiveController"]
    C -->|1. 主屏 JPEG| SC["ScreenCaptureService"]
    SC --> C
    C -->|2. input_text + input_image + 历史| API["OpenAIClient /v1/responses"]
    API -->|computer_call / function_call / message| R["AgentRunner"]
    R -->|actions| D["RealDesktopDriver: ActionExecutor"]
    D -->|CGEvent/AX| Desk["真实桌面"]
    D -->|光标/标注| O["Overlay"]
    R -->|3. 执行后新截图| SC
    R -->|4. computer_call_output| API
    R -->|5. 最终文本| C
    C -->|日志(纯文本)| L["~/.skydive-clone/sessions/*.jsonl"]
    C -->|TTS| S["AVSpeechSynthesizer"]
```

### 3.3 Responses 请求形状

```json
{
  "model": "gpt-6.1-terra",
  "store": false,
  "reasoning": { "effort": "low" },
  "max_output_tokens": 8192,
  "instructions": "You are Skydive Clone, a fast computer-use agent ...",
  "tools": [
    { "type": "computer" },
    {
      "type": "function",
      "name": "skydive_overlay",
      "parameters": {
        "type": "object",
        "properties": { "commands": { "type": "array", "items": { "type": "string" } } },
        "required": ["commands"]
      }
    }
  ],
  "input": [
    {
      "role": "user",
      "content": [
        { "type": "input_text", "text": "……用户指令……" },
        { "type": "input_image", "image_url": "data:image/jpeg;base64,...", "detail": "original" }
      ]
    }
  ]
}
```

关键实测结论：

- `store: false` 时，`previous_response_id` 会返回 `previous_response_not_found`。因此本地 `AgentRunner` 携带完整 `input` 历史：把响应里的 output items 原样追加，再追加 `computer_call_output` / `function_call_output`。
- 模型首次通常只返回 `{"type":"screenshot"}`；应用回传当前截图后，它才会在下一轮返回实际操作。
- 模型会把多个步骤合并到一个 `computer_call.actions`，例如一次 `[click, type, click]`；这与 Skydive 降低往返延迟的思路一致。
- 对于 `pending_safety_checks`，复刻在 `AgentRunner` 中暂停并调用 UI 的确认闭包；CLI 模式读取 stdin（或 `SKYDIVE_AUTO_CONFIRM=1`），确认后在 `computer_call_output` 中带回 `acknowledged_safety_checks`。

### 3.4 自定义 Overlay 工具

`skydive_overlay` 的 `commands` 数组直接复用原生语法，示例来自实际模型调用：

```json
{
  "commands": [
    "circle 560,408,105 blue width 4",
    "label 470,365 blue : Click here"
  ]
}
```

OverlayController 的行为：

- 解析 `clear / remove / line / arrow / rect / circle / arc / polyline / label / platter`；
- 颜色支持 `red/orange/yellow/green/blue/purple/pink/...` 与 `#RRGGBB` / `#RRGGBBAA`；
- 支持 `width / radius / size / style / font / emphasized / id`；
- 同 `id` 的图形会原地更新，便于模型修正标注；
- 窗口是 click-through、全屏透明、`CGWindowLevelForKey(.overlayWindow)` 层级；
- 捕获截图时用 `SCContentFilter(display:excludingWindows: ownWindows)` 排除自身浮窗和 Overlay，因此模型不会被自己画的标注干扰；
- 真实坐标变换：标注与动作坐标都按“当前截图图片像素”解释，再映射到显示器点坐标；OverlayView 把图片坐标乘以 `displayWidth / imageWidth` 绘制。

### 3.5 复刻实现文件

| 文件 | 作用 |
| --- | --- |
| [main.swift](Sources/SkyDiveClone/main.swift)、[AppMain.swift](Sources/SkyDiveClone/AppMain.swift) | 入口；在主线程上 `MainActor.assumeIsolated` 启动 AppKit |
| [AppDelegate.swift](Sources/SkyDiveClone/AppDelegate.swift) | 浮窗、状态栏、菜单、热键、全局监听、权限引导 |
| [ComposerView.swift](Sources/SkyDiveClone/ComposerView.swift) | SwiftUI 浮窗视图（输入、麦克风、速度、Stop、消息气泡、权限提示） |
| [SkydiveController.swift](Sources/SkyDiveClone/SkydiveController.swift) | 状态机、任务取消、语音/TTS 协调、用户接管、会话上下文 |
| [AgentRunner.swift](Sources/SkyDiveClone/AgentRunner.swift)、[Tools.swift](Sources/SkyDiveClone/Tools.swift) | Responses computer tool 循环、工具 schema、system instructions |
| [OpenAIClient.swift](Sources/SkyDiveClone/OpenAIClient.swift) | `/v1/responses`、`/v1/models`、`/v1/audio/transcriptions` |
| [ScreenCaptureService.swift](Sources/SkyDiveClone/ScreenCaptureService.swift) | ScreenCaptureKit 抓主屏、JPEG 编码、自身窗口排除 |
| [RealDesktopDriver.swift](Sources/SkyDiveClone/RealDesktopDriver.swift) | 捕获、动作执行、Overlay 绑定、调试帧保存 |
| [ActionExecutor.swift](Sources/SkyDiveClone/ActionExecutor.swift)、[KeyboardMap.swift](Sources/SkyDiveClone/KeyboardMap.swift) | CGEvent 鼠标/键盘/滚动/拖拽/Unicode 输入、按键码表、释放全部输入 |
| [Overlay.swift](Sources/SkyDiveClone/Overlay.swift) | 标注解析、Overlay 窗口、模型光标、状态 pill |
| [VoiceInputService.swift](Sources/SkyDiveClone/VoiceInputService.swift) | AVAudioEngine 麦克风采样、RMS VAD、PCM16 WAV、权限请求 |
| [SpeechService.swift](Sources/SkyDiveClone/SpeechService.swift) | AVSpeechSynthesizer TTS 与取消 |
| [SessionLogger.swift](Sources/SkyDiveClone/SessionLogger.swift) | 纯文本 JSONL 会话日志（不含帧/音频） |
| [Config.swift](Sources/SkyDiveClone/Config.swift)、[Utilities.swift](Sources/SkyDiveClone/Utilities.swift) | `.env` 解析、环境变量、取消令牌、日志辅助 |
| [MockDesktopDriver.swift](Sources/SkyDiveClone/MockDesktopDriver.swift) | 合成桌面（用于 `--mock-e2e`） |
| [CLI.swift](Sources/SkyDiveClone/CLI.swift) | `--doctor / --selftest / --mock-e2e / --task / --capture / --exec-actions / --transcribe` |
| [Tests/FixtureApp.swift](Tests/FixtureApp.swift) | 本地 AppKit 测试目标：按钮、文本框、Cmd+A 全选、滚动区、拖拽区、状态 JSON |
| [Tests/Fixtures](Tests/Fixtures) | Mock 桌面图片（闭/开两种状态） |
| [scripts/build-app.sh](scripts/build-app.sh)、[run.sh](run.sh)、[Makefile](Makefile) | Release 构建、`.app` 打包、ad-hoc 签名、`.env` 注入启动 |

### 3.6 权限与隐私设计

- `.env` 被 [.gitignore](.gitignore) 忽略；代码和文档不包含真实 Key。
- 日志只写文字、动作摘要、token 统计和错误；调用 `--save-frames` 或 `--mock-e2e` 时才保存图片。
- 发送给 OpenAI 的截图以 base64 内嵌在请求中，不会保存到磁盘（调试除外）。
- Overlay 与浮窗被排除在模型截图之外，避免“模型看见自己的 UI”导致误判。
- App 不调用任何私有 OpenAI 端点或逆向得到的私有证书/凭据；仅使用用户提供的 API Key 调公开 API。

## 4. 功能对照

| 能力 | 原生 Skydive | 本复刻 | 说明 |
| --- | --- | --- | --- |
| 顶部居中浮窗、可拖动/收起 | 有 | 有（顶部居中，隐藏/唤起，不支持拖拽改位置） | — |
| 默认 `Control + Space` 唤起 | 有（可由 Helper 借快捷键） | 有（Carbon 全局热键） | 固定键，UI 未提供改键 |
| `Esc Esc` 停止 | 有 | 有（全局 + 本地监听，1 秒内两次） | 逻辑完成，自动化未覆盖 |
| 文字输入 | 有 | 有 | — |
| 语音指令 | 连续音频 token、边说边执行 | VAD 分段 → `gpt-4o-transcribe` → 提交 | 延迟略高；麦克风实机录音未在沙箱中授权测试，WAV/VAD 单测与转写端点已验证 |
| 朗读回复 | 模型语音输出 | 系统 TTS，仅麦克风开启时 | 可关闭 |
| 主屏捕获 | ScreenCaptureKit，多显示器缩略图/peek | ScreenCaptureKit，主显示器 | 多显示器是下一步 |
| 连续视频流 | H.264/HEVC 实时视频轨 | 模型请求批次间的新截图 | 公开 API 不等同于私有连续视频推理 |
| 模型 | GPT-6.1 Terra（ChatGPT 私有推理栈） | `gpt-6.1-terra` Responses API | 同一模型家族；时延不同 |
| 批量动作 | 按行命令流 | `computer_call.actions` 批量 | 等价能力 |
| 鼠标/键盘动作 | move/click/drag/scroll/text/press/hold/key_hold… | move/click/double_click/drag/scroll/keypress/type/wait/screenshot | 基本动作齐全；hold/symbolic hotkey 未实现 |
| 模型虚拟光标 | 有 | 有（Overlay 蓝色光标 + 光晕，2.6 秒淡出） | — |
| 屏幕标注/教学 | 完整绘图语法、platter、字体样式 | 同一语法 + arrow，id 更新、remove、clear | 未做 platter 交互式关闭按钮与墨迹编辑 |
| 安全确认 | 敏感动作前 review/confirm | `pending_safety_checks` 弹窗确认 | 无额外的本地危险动作启发式 |
| 用户接管暂停 | 物理输入优先，释放 held input | 全局监听，取消任务并 `releaseAll` | — |
| 动作速度 | Deliberate / Balanced / Fast | 有（`D/B/F` 按钮或菜单循环） | 速度参数分别为 650/1500/3600 pt/s |
| 任务笔记/永久记忆 | SQLite + 笔记窗口 + 永久记忆 | 仅会话最近 3 轮文本上下文 + JSONL 日志 | 未做持久记忆/笔记窗口 |
| 历史与状态快照 | SQLite 多表 | JSONL 日志 + 内存上下文 | 没有逐帧回放 |
| 用量监控/付费墙 | ChatGPT 账号额度/积分 | API Key 计费，无额度 UI | — |
| 远程桌面/RemoteScreen v2 | 有 | 无 | 不在核心能力范围 |
| Feedback/遥测/Statsig | 有 | 无 | — |
| 多 App/安装更新/快捷键借用 Helper | 有 | 无 | 复刻未做独立 Helper |
| App Bundle + 图标 + 权限引导 | 有 | 有 | 图标为复刻自绘 |

## 5. 构建、运行与配置

### 5.1 环境

- 本机实测：macOS 27.3 (Darwin 27.3.0, arm64)，Swift 6.4.2 工具链，openai Python SDK 2.29.0（仅用于首轮探测，复刻本身零第三方依赖）。
- 复刻无 Package 依赖；仅系统框架：AppKit、SwiftUI、Combine、AVFoundation、AVFAudio、ScreenCaptureKit、CoreGraphics、ImageIO、ApplicationServices、Carbon。

### 5.2 运行

```bash
cp .env.example .env
# 填入 OPENAI_API_KEY
./run.sh
```

`run.sh` 会在需要时调用 `scripts/build-app.sh`：

1. `swift build -c release`；
2. 生成 `dist/SkyDiveClone.app/Contents/{MacOS/SkyDiveClone, Resources/AppIcon.icns, Info.plist}`；
3. `codesign --force --deep --sign -` 做 ad-hoc 签名并 `codesign --verify --deep --strict`；
4. 把 `.env` 中变量通过 `open -n --env ... --args` 注入 App。

### 5.3 TCC 权限

- `open` 启动的 `SkyDiveClone.app` 拥有独立 TCC 身份，须在 System Settings 中授予 Screen Recording 与 Accessibility；授权后通常需要退出再重开 App 才能让 ScreenCaptureKit 生效。
- 直接从终端运行 `.build/release/skydive` 时，权限可能继承当前终端/Harness。本机实测：直接运行 CLI 时 `CGPreflightScreenCaptureAccess() == true`、`AXIsProcessTrusted() == true`；Bundle 通过 `open` 启动时则出现缺少权限提示，符合 macOS 预期。
- 应用内“权限提示条 / Permissions…”对话框可一键打开 Screen Recording、Accessibility、Microphone 系统设置页。

### 5.4 配置项与默认值

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `OPENAI_API_KEY` | 无 | 必填；也支持 `.env` |
| `OPENAI_BASE_URL` / `SKYDIVE_BASE_URL` | `https://api.openai.com/v1` | API base |
| `SKYDIVE_MODEL` | `gpt-6.1-terra` | 模型 |
| `SKYDIVE_REASONING` | `low` | reasoning effort |
| `SKYDIVE_MAX_STEPS` | `24` | 模型往返上限 |
| `SKYDIVE_IMAGE_MAX_WIDTH` | `1440` | 截图缩放宽度 |
| `SKYDIVE_JPEG_QUALITY` | `0.72` | JPEG 质量 |
| `SKYDIVE_ACTION_SPEED` | `balanced` | 动作速度 |
| `SKYDIVE_TRANSCRIBE_MODEL` | `gpt-4o-transcribe` | 语音转写模型 |
| `SKYDIVE_SPEAK` | `1` | 麦克风开启时是否朗读答复 |
| `SKYDIVE_PROXY` / `HTTPS_PROXY` | 系统代理 | 显式代理覆盖 |
| `SKYDIVE_DEBUG` | 关 | 输出阶段调试日志 |
| `SKYDIVE_AUTO_CONFIRM` | 未设 | CLI 非交互模式下自动接受 safety check |

### 5.5 安全/无障碍注意

- `--exec-actions` 会直接在当前真实桌面执行原始动作，属于开发调试入口；默认文档只用于 Fixture 测试。
- 当前实现只抓主显示器，模型坐标只对主屏有效。
- 进度条/HUD/Overlay 为 click-through，不会拦截模型点击；任务期间启动器浮窗默认隐藏，避免覆盖目标控件。

## 6. 验证记录

以下验证都在本机 2026-12-15 完成；原始日志位于被 git 忽略的 `analysis/` 目录，关键输出摘录如下。

### 6.1 离线自测（Release）

```text
$ ./.build/release/skydive --selftest
  ok  env file parser
  ok  picture-to-screen coordinate mapping
  ok  keyboard shortcut normalization
  ok  enter key mapping
  ok  joined shortcut string parsing
  ok  action summary
  ok  drawing circle parser
  ok  drawing label parser
  ok  drawing clear parser
  ok  drawing remove parser
  ok  invalid drawing command rejected
  ok  drawing color parser
  ok  PCM16 WAV encoding
  ok  voice activity detector emits a WAV segment
SELFTEST PASS (14 checks)
```

### 6.2 Doctor（含在线模型检查）

```text
$ ./.build/release/skydive --doctor --online
  .env file:            /Users/lang/workspace/skydive-re/.env
  API key configured:   yes
  model:                gpt-6.1-terra
  screen permission:    yes
  accessibility:        yes
  microphone:           not requested yet
  main display:         1920x1280 pt
  capture smoke test:   ok (1440x960, 241990 bytes JPEG)
  online API check:     ok (94 models; gpt-6.1-terra available)
```

### 6.3 真实 API Mock E2E

Fixture 是 1200×800 的合成“Parcel pickup”界面：初始显示 `Show pickup details` 按钮，点击后驱动切换到显示 `Locker 18. Pickup code: 6249.` 的图片。模型只看得到截图，看不到内部状态。

```text
$ ./.build/release/skydive --mock-e2e
status: Looking at the screen…
status: Thinking…
usage: in=2848 out=19
status: Acting: screenshot
  action: screenshot
status: Thinking…
usage: in=4005 out=31
status: Acting: click left at (278, 320)
  action: click left at (278, 320)
status: Thinking…
usage: in=5201 out=17
message: Locker **18**. Pickup code: **6249**.
--- result ---
requests=3 actions=2 opened=true
final=Locker **18**. Pickup code: **6249**.
MOCK E2E PASS
```

验证了：多轮 `store:false` 全历史衔接、`computer` tool、`computer_call_output` 截图回传、动作解析、最终文本抽取和断言。

### 6.4 真实桌面 Fixture E2E

Fixture App 是独立的 AppKit 窗口（`Tests/FixtureApp.swift`），会把状态写入 `/tmp/skydive-fixture-state.json`。测试中 Skydive 通过真实 ScreenCaptureKit 截图、真实 CGEvent 点击/输入，模型输出由真实 API 产生。

#### 任务 A：点击按钮并读出取件码

```text
$ ./.build/release/skydive --task "In the Skydive Fixture window, click the 'Reveal pickup code' button and report the code. Do not interact with any other app." --max-steps 6 --speed fast
status: Acting: click left at (560, 407)
message: The pickup code is **7319**.
--- result ---
requests=3 actions=2 overlay=0 input_tokens=14949 output_tokens=60 stopped=false
final=The pickup code is **7319**.
--- fixture state ---
{ "revealed": true, "saveCount": 0, "savedText": "" }
```

#### 任务 B：点击输入框、输入文字、点击保存

```text
status: Acting: click left at (619, 473), type "hello skydive"…
  [1/3] click left at (619, 473)
  [2/3] type "hello skydive"
  [3/3] click left at (870, 475)
message: Saved note: **hello skydive**
requests=3 actions=4 input_tokens=15027 output_tokens=86
fixture state: { "savedText": "hello skydive", "saveCount": 1 }
```

#### 任务 C：组合快捷键 `CMD+A` 全选后覆盖输入

```text
status: Acting: click left at (638, 474), type "hello skydive"…
  [1/5] click left at (638, 474)
  [2/5] type "hello skydive"
  [3/5] key CMD+A
  [4/5] type "skydive final"
  [5/5] click left at (864, 475)
message: Saved text: **skydive final**
requests=3 actions=6 input_tokens=15102 output_tokens=108
fixture state: { "savedText": "skydive final" }
```

#### 任务 D：模型调用 Overlay 画圈和写标签（Headless 校验命令）

```text
overlay: circle 560,408,104 blue width 4 | arrow 720,515,650,435 blue width 4 | label 725,515 blue size 20 : Click here
overlay: arrow 720,515 650,435 blue width 4
message: The button is circled in blue.
requests=4 actions=1 overlay=3 input_tokens=18740 output_tokens=153
```

第二次调用用相同坐标更新箭头，验证了命令解析、id 更新与多次 function call 衔接。

#### 任务 E：GUI 全链路（浮窗输入 → 点击 → Overlay → 答案）

通过 CGEvent 在浮窗输入任务并回车，调试二进制直接启动 GUI（TCC 继承自终端）：

```text
session log:
  action: [1/1] screenshot
  action: [1/1] click left at (561, 407)
  action: overlay: circle 560,408,105 blue width 4 | label 470,365 blue : Click here
  assistant_text: { requests: 4, actions: 2, overlay_commands: 2,
                    input_tokens: 21759, output_tokens: 99,
                    text: "Pickup code: **7319**." }
```

屏幕实测截图（上为任务完成后的浮窗与答案，下为 Overlay 在 Fixture 上画出的蓝色圆圈和 `Click here` 标签）：

![GUI Overlay 实测](docs/assets/gui-overlay-demo.jpg)

#### 任务 F：原始动作验证（滚动 / 拖拽）

直接用 `--exec-actions` 对 Fixture 的滚动区与拖拽区执行动作：

```text
scroll_x=0, scroll_y=180  → fixture state scrollY = 180
drag path (836,570)→(926,570) → fixture state dragTotalX = 120, padEvents = down,up,down,drag,drag,drag,drag,up
```

说明：拖拽在非激活窗口首次命中时依赖目标视图的 `acceptsFirstMouse`；测试 Fixture 补上该行为后验证通过；真实任务中模型通常会先点击激活窗口。

### 6.5 语音转写端点

```text
$ say -v Samantha -o /tmp/skydive-voice.aiff "Please click reveal pickup code in the Skydive fixture"
$ afconvert -f WAVE -d LEI16@16000 -c 1 /tmp/skydive-voice.aiff /tmp/skydive-voice.wav
$ ./.build/release/skydive --transcribe /tmp/skydive-voice.wav
Please click Reveal Pickup Code in the skydiv fixture.
```

本地 VAD 与 WAV 编码通过单测，真实转写通过；麦克风录音权限在沙箱内未向 GUI 授予，因此端到端“说话 → 自动提交”没有在本机实际按麦克风验证，这是唯一未实机覆盖的输入路径。

### 6.6 App Bundle 打包验证

```text
$ ./scripts/build-app.sh
swift build -c release  → Build complete!
Bundling /Users/lang/workspace/skydive-re/dist/SkyDiveClone.app
codesign --verify --deep --strict → 通过
$ codesign -dv --verbose=2 dist/SkyDiveClone.app
Identifier=com.skydiveclone.app
CodeDirectory v=20400 flags=0x2(adhoc)
```

`./run.sh --skip-permission-guide` 可以启动 Bundle UI；屏幕截图中菜单栏标题为 `SkyDive Clone`，Dock 显示自绘图标，浮窗正确显示。Bundle 通过 LaunchServices 启动时 TCC 归属于 `com.skydiveclone.app`，首次运行会显示权限缺失提示条，符合预期。

### 6.7 代理与网络实测

- 本机系统代理：`HTTPProxy 127.0.0.1:6152` / `HTTPSProxy 127.0.0.1:6152` / SOCKS 6153（`scutil --proxy`）。
- 裸 `curl https://api.openai.com/v1/models` 时 DNS 得到异常地址（`162.125.18.133`）并 TLS 失败；通过 `curl --proxy http://127.0.0.1:6152` 返回 HTTP 200、94 个模型。
- Swift `URLSession.shared` 自动读取系统代理，`/v1/models` 与 `/v1/responses` 均返回 200，因此复刻默认不硬编码代理；仅当环境给出 `HTTPS_PROXY` / `SKYDIVE_PROXY` 时才显式设置 `connectionProxyDictionary`。

### 6.8 第二轮逆向：连续视频 / 实时语音 / 多显示器（等价复刻）

本机 REA（`rea` CLI / MCP）不可用，改用与 REA 摘要同一证据层的本机工具链（`strings`）对原生 `Skydive` 二进制（17 MB）做增量挖掘，新增证据：

- **视频**：`displayFrameRate`、`fpsCap`、`_configuredFPSCap`、`Capture Frame Rate`、LiveKit `setBitrate:framerate:` / `setMaxFramerate:`、"Local video encoding cannot keep up. Choose a lower FPS."——原生按质量档位联动分辨率/FPS/编码，帧率可配且有过载降级提示。
- **音频**：`Skydive audio requires 48 kHz stereo PCM.`、Opus 编码（`opusPacketMilliseconds`、`Cannot create the Opus audio encoder.`）、`skydive.audioSampleRate`、`skydive.audioWindowSeconds`、`bufferedModelPCM` / `PendingPCM`——原生 48 kHz PCM 入、出经 Opus 打包成音频 token 流。
- **多显示器**（模板原文）："Display IDs in thumbnail order (left,top,right,bottom in desktop points): … Coordinates are pixels in the image."、"Active view at top left ("、"Thumbnails may be stale or gray. Click a thumbnail (moveX,Y then click) to peek. Wait for a fresh picture… The large view follows the mouse by default. The red thumbnail outline marks the mouse['s display]"、"Drawings persist per display."，类型 `MultiDisplayComposition` / `MultiDisplayLayout` / `DisplayThumbnailSource`、`isPeekingDisplay`、`thumbnailCaptureEpoch`。
- **默认键**：`skydive.displayFrameRate`、`skydive.clickQuietPeriodMilliseconds`、`skydive.keyboardQuietPeriodMilliseconds`、`skydive.modelSpeed` 等。

在此之上按「公开 API 等价件」落地（私有 `/realtime/sd` 仍不仿造）：

- **连续视频**：`SCStream` 30 fps 持续捕获 ring buffer（见 6.x 提速记录），新增帧级遥测——收到/取用/像素变化（采样哈希）三计数，`--bench-capture` 实测流开启 p50 36.5 ms vs 一次性截图 75.9 ms，且 12 次取用中 11 帧像素确有变化，证明取到的是新鲜帧而非缓存。
- **多显示器**：`captureAllDisplays` 全屏合成——活动屏大图在上、全部屏幕缩略图条在下（上到下、左到右，活动屏 5 px 红框，对应原生 red outline 与模板文案）；`CompositeDisplayLayout.hitTest` 把模型坐标分发为活动屏动作或缩略图 peek（切换活动屏并丢弃该批剩余动作，对应原生 stale-context 语义）；纯布局与合成构建均有离线单测。本机只有一块显示器，真实多屏硬件未覆盖。
- **实时语音**：公开 Realtime GA API（先用探针脚本实测：Beta 形状已被官方禁用返回 `beta_api_shape_disabled`；GA 形状 `session.type=realtime` + `audio.input.format=audio/pcm@24000` + `turn_detection.create_response=false` 握手成功；喂入 `say` 合成语音后收到 `conversation.item.input_audio_transcription.delta/completed`，全文正确）。主模型 `gpt-6.1-terra` 在 Realtime 返回 `invalid_model`，故默认 `gpt-realtime-mini`（`SKYDIVE_REALTIME_MODEL` 可覆盖）。实现：麦克风原始样本一路重采样 48k→24k PCM16 流入 WebSocket，服务器 VAD（阈值 0.5 / 前垫 300 ms / 静音 500 ms）切句，partial 实时显示在状态区（`AgentStatus.hearing`），completed 即提交；失败自动解开本地 VAD 抑制、回退分段转写并在 UI 提示。重采样与事件解析有 9 项新增离线单测（总 30 项）。麦克风实机说话路径仍需人工在 GUI 授予麦克风权限后 dogfood 复验。

回归（本轮）：`--selftest` 30 项 PASS；`--mock-e2e` PASS（取件码 6249）；Fixture 任务 A（读码 7319）/ B（输入保存 `hello skydive`，空格完整）/ C（CMD+A 覆盖存 `skydive final`）全部以状态文件 `repr` 级核对通过；新包 Bundle 身份 `--capture` 抓屏成功（稳定签名未丢 TCC）。

## 7. 经验总结

1. **先定位“真正的目标进程”，再选 REA 路线**。`/Applications` 里没有 `Codex.app`，但 ChatGPT.app 的 Resources 里藏着 `Skydive.app` 与 `Hyperdrive.app` 软链。通过 `ps`、`Contents/Resources` 清单和 Bundle ID 确认它是独立原生 App，避免把整个 Electron 壳当成逆向对象。
2. **大 Swift 二进制不要被“反编译超时”卡住**。REA 的 `inspect_macho` 摘要 + Mach-O 依赖 + Swift 类型名 + 字符串常量足以还原协议骨架；Ghidra 全量分析超时后应切换证据来源，并在报告里明确未验证的边界。
3. **字符串里的类型名和错误文案是架构地图**。`SkydiveProtocol`、`SkydiveTransceiver`、`RemoteDesktopPeer`、`DesktopControl`、`AccessibilitySupport`、`UserInputInterruption`、`history_entries` 这些名字直接给出了系统分层。
4. **官方公告/帮助文档与二进制互证**。官方说“连续视频 + 音频 token + Overlay 标注”，二进制里对应 `LiveKitWebRTC`、48kHz PCM、H.264/HEVC、`Skydive v1`、`computer.label.updated`、绘图命令语法；这比单看新闻或单看字符串都可靠。
5. **私有协议和公开 API 要分层处理**。`https+skydive-v1://chatgpt.com/realtime/sd` 是私有协议的强证据，但复刻成产品应使用公开 `gpt-6.1-terra` Responses `computer` tool，而不是仿造私有鉴权。这样可以合法、可维护地交付完整用户能力。
6. **`store:false` 与 `previous_response_id` 互相冲突**。实测 `previous_response_id` 返回 `previous_response_not_found`；关闭存储就必须在本地维护完整 `input` 历史，并把模型返回的 output items 原样带回。
7. **模型的第一轮往往只要求截图，随后才给动作**。驱动要统一处理 `[{"type":"screenshot"}]`，把它当作正常工具调用，回传当前帧继续。
8. **computer tool 的批量动作是降低时延的关键**。模型愿意把 `click → type → click` 放在一个 `computer_call.actions` 里；复刻在每一批之后才重新截图，显著减少请求数。
9. **坐标系统要固定一条不变量**：所有模型输入和输出都按“当前截图图片像素”解释，驱动负责映射到桌面点；Overlay 同样以图片像素存储再缩放绘制。这样分辨率/Retina 缩放变化时不会出现两套坐标。
10. **AppKit 的 run loop 必须拥有主线程**。最初为了绕开 `@MainActor` 编译错误，在 `Task { @MainActor in ... }` 里调用 `NSApplication.run()`，结果主 actor 被永久占用，`Task { @MainActor in ... }` 全部得不到调度：浮窗不隐藏、日志不出现、状态卡在 `Looking at the screen…`。改为顶层 `MainActor.assumeIsolated { runGUIApplication(...) }` 立即恢复。
11. **Overlay 窗口层级会带来真实副作用**。全屏透明窗口放到 `.screenSaver` 级别时，空闲 CPU 升高，而且另一个进程调用 ScreenCaptureKit `SCScreenshotManager` 抓屏会卡在 ReplayKit 相关栈；降到 `CGWindowLevelForKey(.overlayWindow)` 后，空闲 CPU 降为 0%，空闲时跨进程抓屏恢复正常。但要注意：当 GUI 的 Overlay 已经画着标注时，另一个 `skydive --capture` 进程仍可能卡住，而系统 `/usr/sbin/screencapture` 正常；本报告的演示截图最终用系统 `screencapture` 获取。GUI 自身的抓屏因为排除本进程全部窗口，不受这个跨进程问题影响。层级只要“高于普通窗口”即可，不要盲目用最高级。
12. **键盘快捷键测试要找“正常目标”**。最初 Fixture 窗口没有 Edit 菜单，`CMD+A` 在字段里没有任何效果；分别测试 `nil`/`hidSystemState`/`combinedSessionState`/flagsChanged 事件乃至 System Events 都失败，容易误判为 CGEvent 合成键盘 flags 有问题。给 Fixture 加上包含 `Select All`（`selectAll:`）的 Edit 菜单后，`CMD+A` 立刻工作；真实 mac App 都有 Edit 菜单。`ActionExecutor` 因此保留“显式按 modifiers + flagsChanged + 主键 flags”的实现。
13. **拖拽在非激活窗口可能只被当作激活点击**。AppKit 自定义视图默认 `acceptsFirstMouse == false`，第一次点击用于激活窗口不会进入 `mouseDragged`；测试目标加上 `acceptsFirstMouse` 后拖拽通过。自动化应预期这种目标差异，必要时先点击激活再拖拽。
14. **模型运行状态需要静默期过滤**。全局用户输入监听器会看到我们自己合成的鼠标/键盘事件；用 `isInjecting + lastInjectionAt` 的 180ms 静默窗口区分物理输入与合成输入，才能做到“用户接管就暂停”而不会自我打断。
15. **权限归属取决于启动方式**。从终端/Harness 直接运行二进制时，TCC 可能归属于父进程；通过 `open` 启动 `.app` 时归属于 Bundle。验证 CLI 全流程可行不代表 Bundle 已获授权；文档必须分别说明。
16. **调试日志放 stderr、状态放 UI**。GUI 卡住时看不到任何结果；加 `SKYDIVE_DEBUG=1` 的阶段日志（capture → request → response → actions）后，问题一眼可见。生产默认关闭，不污染用户体验。
17. **不要把测试凭据或截图写进仓库**。`.env` 忽略；会话日志只记文本；真实桌面测试使用自建 Fixture，避免操作或记录用户现有窗口内容；报告截图裁剪到仅包含 Fixture、Overlay 与浮窗答案。

## 8. 局限与下一步

### 8.1 已确认的局限

- **私有实时通道未复刻**：没有调用 `/realtime/sd`；模型侧仍是「每轮一张最新帧」的 Responses 循环，没有把连续 H.264/HEVC 视频轨直接喂给模型的公开通道。本地已做到等价上限：SCStream 30 fps 持续管线 + 新鲜帧取用 + 变化检测遥测（6.8）。
- **多显示器已实现但未实机验**：全屏合成 + 缩略图 peek 已落地并有离线单测（6.8）；本机只有一块显示器，真实多屏的 Retina 混合缩放、排列方向需在双屏机器上复验。
- **动作词表不完整**：`hold / key_hold / release` 与 `symbolicHotKey` 没有接入 computer tool；键码表基于 US 布局，非 US 布局字符输入需使用 `type` 的 Unicode 路径。
- **语音已流式化，实机待验**：Realtime 流式转写为默认路径（6.8，协议层已用合成语音实测全链路）；麦克风实机说话路径未在本机授权验证，需人工 dogfood；尚无语音打断正在执行的任务（final 在 busy 时按既有语义丢弃）。
- **记忆与任务系统简化**：没有原生 SQLite 任务状态快照、笔记窗口、永久记忆与跨重启恢复；只有最近 3 轮文本上下文和 JSONL 日志。
- **没有额度/计费 UI**：使用 API Key 计费；原生与 ChatGPT/Codex 共享额度、暂停确认、积分逻辑未实现。
- **没有远程桌面、Feedback、Statsig、更新/快捷键 Helper、完整 onboarding 动画**。
- **App Bundle 为 ad-hoc 签名**：每次重编译 CDHash 变化后，TCC 可能要求重新勾选权限；分发应使用稳定 Developer ID 并 notarize。
- **安全确认依赖服务端返回**：没有对“发送消息/删除文件”等语义做本地高风险动作识别；只有 `pending_safety_checks` 会弹窗。

### 8.2 可以继续做的事

1. ~~用 ScreenCaptureKit `SCStream` 做连续预览/ring buffer~~（已完成，30 fps + 帧遥测，见 6.8）；
2. ~~多显示器支持~~（已完成合成图 + peek，见 6.8；待双屏实机复验）；
3. ~~接入 Realtime API 做流式语音~~（已完成流式转写 + 自动回退，见 6.8；待麦克风实机复验与语音打断任务）；
4. 将原生 `hold / symbolicHotKey` 与 modifier 动作补进 computer tool 适配层，增加非 US 布局的键位表；
5. 增加任务笔记/记忆（基于本地 SQLite 或 Markdown notes）以及任务列表/历史回放 UI；
6. 对 `skydive_overlay` 增加交互式关闭手柄、拖拽、墨迹式标注，接近原生 Ink/Platter；
7. 增加更细粒度的安全策略（发送/删除/支付前等待或确认），并记录确认审计；
8. 写 GitHub Actions：macOS runner 上跑 `--selftest` 与离线语法/构建验证；真实 API 测试通过 secret 触发、避免 fork PR 泄密。

## 9. 关键代码与命令速查

### 9.1 复现本次验证的命令

```bash
# 1. 离线测试
swift build -c release
./.build/release/skydive --selftest
./.build/release/skydive --doctor --online

# 2. 真实 API 合成桌面 E2E
./.build/release/skydive --mock-e2e

# 3. 构建 Fixture 并做真实桌面任务
swiftc -O Tests/FixtureApp.swift -o build/SkydiveFixture
SKYDIVE_FIXTURE_STATE=/tmp/skydive-fixture-state.json ./build/SkydiveFixture &
./.build/release/skydive --task "In the Skydive Fixture window, click the 'Reveal pickup code' button and report the code." --max-steps 6 --speed fast
cat /tmp/skydive-fixture-state.json

# 4. 原始滚动/拖拽动作（Fixture 启动后）
./.build/release/skydive --exec-actions '[{"type":"scroll","x":594,"y":570,"scroll_x":0,"scroll_y":180}]'
./.build/release/skydive --exec-actions '[{"type":"click","x":836,"y":570}]'
./.build/release/skydive --exec-actions '[{"type":"drag","button":"left","path":[[836,570],[926,570]]}]'

# 5. 构建 App 并启动
./scripts/build-app.sh
./run.sh
```

### 9.2 关键配置与边界

- 模型访问：`gpt-6.1-terra` 需要 API 项目可用；`--doctor --online` 会检查 `/v1/models` 中是否存在。
- 网络：本机若直连失败，给 curl 或环境设置 `HTTPS_PROXY=http://127.0.0.1:6152`；App 的 URLSession 默认跟随 macOS 系统代理。
- 截图隐私：默认不落盘；`--save-frames DIR` 仅用于调试；`--mock-e2e` 的图片是合成夹具。
- 任务日志：`~/.skydive-clone/sessions/session-*.jsonl`，每行一个事件：`user_text / action / assistant_text / error / stop / voice_transcript`。

### 9.3 参考来源

1. [OpenAI — Meet Skydive](https://openai.com/index/meet-skydive/)
2. [OpenAI Help Center — Using Skydive on your Mac](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac)
3. [OpenAI API Docs — GPT-6.1 Terra](https://developers.openai.com/api/docs/models/gpt-6.1-terra)
4. [OpenAI API Docs — Computer use](https://developers.openai.com/api/docs/guides/tools-computer-use)
5. [OpenAI API Docs — Computer use integration recipes](https://developers.openai.com/api/docs/guides/tools-computer-use-integration)
6. [OpenAI API Docs — Realtime API](https://developers.openai.com/api/docs/guides/realtime)
7. [OpenAI API Docs — Realtime API with WebRTC](https://developers.openai.com/api/docs/guides/voice-webrtc)
8. [openai/codex app-server README（rust-v0.152.0）](https://raw.githubusercontent.com/openai/codex/rust-v0.152.0/codex-rs/app-server/README.md)

---

本次逆向得到的最大认知是：Skydive 的速度不只来自模型，而来自“连续媒体流 + 批量命令 + 本地低延迟执行 + 可随时打断”的系统设计。公开 API 复刻能完整覆盖任务闭环，但若想逼近原生的实时体感，下一步应投入流式媒体验证与多显示器/延迟优化，而不是继续仿造私有 HTTP 接口。
