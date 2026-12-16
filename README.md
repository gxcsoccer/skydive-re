# SkyDive Clone

一个用 Swift 编写的 macOS 原生 Skydive 能力复刻：浮窗输入文字或语音，实时看屏幕、批量执行鼠标/键盘动作、在屏幕上画圈标注，并在模型需要确认时暂停询问。

它基于公开的 OpenAI Responses API（`gpt-6.1-terra` + `computer` tool）实现，不调用 ChatGPT/Codex 的私有 `/realtime/sd` 接口。

![GUI 端到端演示：任务完成后浮窗显示答案，Overlay 在 Fixture 窗口上画圈并写字](docs/assets/gui-overlay-demo.jpg)

## 已实现能力

- **浮窗 Composer**：屏幕顶部居中悬浮，支持文字输入、`⌃Space` 全局唤起、隐藏/显示、复制、选择等标准编辑快捷键。
- **实时语音输入**：默认走公开 Realtime API 的流式转写——麦克风音频持续重采样为 24 kHz PCM16、经 WebSocket 送到 `/v1/realtime`（`gpt-realtime-mini`），服务器 VAD 切句，转写增量实时显示、整句完成即提交；连接失败自动回退本地 VAD 分段 + `gpt-4o-transcribe`（或 `SKYDIVE_VOICE_MODE=segment` 直接用分段）。回复时可用系统 TTS 朗读（麦克风开启且 `SKYDIVE_SPEAK=1`）。
- **连续视频管线**：ScreenCaptureKit 的 `SCStream` 以 30 fps 持续捕获到 ring buffer，每轮直接取最新鲜帧（重复截图 p50 约 36 ms，一次性截图约 76 ms），并统计收到/取用/像素变化帧数（`--bench-capture` 输出）；15 秒空闲自动停流，异常时回退一次性截图。
- **多显示器**：多屏时合成一张图给模型——活动屏大图在上、全部屏幕缩略图条在下（活动屏红框、缩略图按上到下左到右排序）；点缩略图即 peek 切换活动屏，动作只作用于大图区域；单屏仍走连续视频管线。
- **看屏幕**：ScreenCaptureKit 抓取显示器，按 1440px 宽、JPEG 质量 0.72 压缩；自动排除自身窗口。
- **操作电脑**：批量执行 `screenshot / click / double_click / drag / scroll / move / keypress / type / wait`，坐标自动从截图像素映射到桌面点。
- **模型光标**：执行动作时在 Overlay 上绘制蓝色模型光标与光晕。
- **屏幕标注**：自定义 `skydive_overlay` function tool，语法沿用逆向得到的 Skydive 绘图命令：`circle / line / arrow / rect / arc / polyline / label / platter / remove / clear`，支持颜色、样式、ID 更新。
- **打断与接管**：`Esc Esc`（1 秒内）停止；任务中用户移动鼠标、滚动或按键会暂停并释放已按下的键/鼠标；`⌃Space` 可重新唤起浮窗；`Stop` 按钮随时中止。
- **安全确认**：遇到模型返回的 `pending_safety_checks` 时弹窗询问 Continue / Stop。
- **会话上下文**：保留最近 3 轮文本上下文；会话日志写入 `~/.skydive-clone/sessions/*.jsonl`，默认不落盘截图和音频。
- **测试友好**：离线 `--selftest`、真实 API 的 `--mock-e2e`、真实桌面的 `--task`、原始动作 `--exec-actions`、语音转写 `--transcribe`。

## 快速开始

环境要求：macOS 14+、Swift 6 工具链（Xcode Command Line Tools 即可）、一个有 `gpt-6.1-terra` 权限的 OpenAI API Key。

```bash
cp .env.example .env
# 编辑 .env，填入 OPENAI_API_KEY
./run.sh
```

首次运行：

1. 在 `System Settings → Privacy & Security → Screen & System Audio Recording` 打开 **SkyDive Clone**（系统可能要求退出并重新打开 App）。
2. 在 `System Settings → Privacy & Security → Accessibility` 打开 **SkyDive Clone**。
3. 需要语音时，在 `Microphone` 打开权限。

如果通过命令行直接运行二进制测试（如 `./.build/release/skydive --task ...`），TCC 权限可能归属于当前终端/Harness，而不是 App Bundle；通过 `./run.sh` 用 `open` 启动时，权限归属于 `SkyDiveClone.app` 自身。

## 使用

- 顶部浮窗输入指令，回车提交；任务运行时浮窗收起，屏幕顶部显示状态 pill。
- `⌃Space`：显示/隐藏浮窗（Carbon 全局热键）。
- `Esc Esc`：停止当前任务或朗读。
- 浮窗按钮：麦克风开关、动作速度 `D/B/F`（Deliberate / Balanced / Fast）、Stop、关闭。
- 菜单栏飞机图标与 `Skydive` 菜单提供：Stop、Toggle Microphone、Cycle Action Speed、Clear Annotations、New Session、Permissions…。

## CLI 命令

```bash
swift build -c release
./.build/release/skydive --help

./.build/release/skydive --doctor --online          # 检查 Key、权限、显示器、API 模型
./.build/release/skydive --selftest                # 30 项离线单测
./.build/release/skydive --mock-e2e                # 真实 API + 合成桌面，成本约一次短任务
./.build/release/skydive --capture /tmp/screen.jpg # 抓主屏
./.build/release/skydive --bench-capture 12        # 进程内连续截图延迟基准
./.build/release/skydive --task "打开 'Show pickup details' 并读出取件码" --max-steps 8 --speed fast
./.build/release/skydive --exec-actions '[{"type":"scroll","x":594,"y":570,"scroll_y":180}]'
./.build/release/skydive --transcribe /tmp/voice.wav
```

`--task` 可带 `--save-frames DIR` 保存调试截图；`--mock-e2e` 使用 `Tests/Fixtures/mock-closed.jpg` 与 `mock-open.jpg`。

## 配置

从 `.env` 或进程环境读取，环境变量优先：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `OPENAI_API_KEY` | 无 | 必填 |
| `SKYDIVE_MODEL` | `gpt-6.1-terra` | 使用的模型 |
| `SKYDIVE_REASONING` | `low` | reasoning effort |
| `SKYDIVE_MAX_STEPS` | `40` | 单次预算的模型轮数；GUI 中耗尽时会弹窗询问是否再续一个额度，CLI 中直接结束 |
| `SKYDIVE_IMAGE_MAX_WIDTH` | `1440` | 截图最大宽度 |
| `SKYDIVE_JPEG_QUALITY` | `0.72` | 截图 JPEG 质量 |
| `SKYDIVE_ACTION_SPEED` | `balanced` | `deliberate` / `balanced` / `fast` |
| `SKYDIVE_TRANSCRIBE_MODEL` | `gpt-4o-transcribe` | 语音转写模型（分段模式与 Realtime 内嵌转写共用） |
| `SKYDIVE_VOICE_MODE` | `realtime` | `realtime` 流式转写（失败自动回退）；`segment` 本地 VAD 分段转写 |
| `SKYDIVE_REALTIME_MODEL` | `gpt-realtime-mini` | Realtime WebSocket 模型（主模型不可用于 Realtime） |
| `SKYDIVE_MULTI_DISPLAY` | `1` | `1` 时截图包含全部连接的显示器（首次使用会在界面上提示）；`0` 只捕获主屏 |
| `SKYDIVE_SPEAK` | `1` | 麦克风开启时是否朗读最终答复 |
| `SKYDIVE_STREAM_CAPTURE` | `1` | `0` 时关闭 SCStream 持续捕获、回退一次性截图（A/B 对比用） |
| `HTTPS_PROXY` / `SKYDIVE_PROXY` | 系统代理 | 显式代理覆盖；URLSession 默认会读取 macOS 系统代理 |
| `SKYDIVE_ENV_FILE` | 自动查找 `.env` | `.env` 路径 |
| `SKYDIVE_DEBUG` | 未开启 | `1` 时输出抓屏/请求阶段调试日志到 stderr |

## 目录

```
Sources/SkyDiveClone/
  main.swift / AppMain.swift / AppDelegate.swift / ComposerView.swift   浮窗与 App 生命周期
  SkydiveController.swift                                              状态机、会话、语音、接管
  AgentRunner.swift / Tools.swift                                      Responses computer tool 循环
  OpenAIClient.swift / Config.swift / SessionLogger.swift              API、配置、日志
  ScreenCaptureService.swift / RealDesktopDriver.swift                 ScreenCaptureKit 与驱动
  ActionExecutor.swift / KeyboardMap.swift                             鼠标键盘事件
  Overlay.swift / SpeechService.swift / VoiceInputService.swift        标注、TTS、VAD 与录音
  RealtimeVoiceService.swift                                           Realtime WebSocket 流式转写（重采样/事件解析/回退）
  MockDesktopDriver.swift / CLI.swift                                  Mock E2E 与命令行
Tests/FixtureApp.swift                                                 端到端测试目标 App
Tests/Fixtures/                                                        Mock 桌面图片
scripts/build-app.sh / run.sh / Makefile                               打包、启动、构建入口
SKYDIVE-REPORT.md                                                      完整逆向、设计、验证与经验总结
```

## 逆向与设计文档

完整的本机 Codex/ChatGPT App 逆向证据、Skydive 协议推断、官方资料对照、复刻架构、测试记录与经验教训见 [SKYDIVE-REPORT.md](SKYDIVE-REPORT.md)。

本项目与 OpenAI 无关联，仅用于本地技术研究与学习；使用 API Key 产生的费用由 API 账户承担。
