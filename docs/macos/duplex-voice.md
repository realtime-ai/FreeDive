# 双工语音与屏幕停流排查

在悬浮面板点「双工语音」，等本地模型就绪，再点「开始通话」。打开窗口本身不会启用麦克风。首次使用请允许麦克风权限。测试自动执行时，先选择执行模式，说「帮我打开计算器」，核对识别文字和前台应用。

- 说「执行任务，……」发起任务。中途可说「进度怎么样」「停止操作」或「不对，改成……」。涉及确认的操作仍需在界面确认。
- 说「引导我……」启动指引，完成当前步骤后说「下一步」。静音暂停输入，「结束通话」关闭采集。结果只显示文字。
- 麦克风音频在本机处理。正常使用时，转写文本及任务所需的截图、无障碍信息可能按现有配置发往云端决策服务。下列自检不需要调用付费决策接口。

## 本机依赖

Swift 使用系统语音处理，转换为 16 kHz 单声道 PCM。应用通过子进程调用从 Qwen-Audio-Jev 移植的 [运行时](../../apps/macos/VoiceRuntime/LICENSE)，本地 VAD、流式 ASR 和话轮判断（有本地 Jev 权重时用 Jev，否则按尾部静音估计句尾）。只有确认的完整指令才可交给桌面执行器。桌面决策、权限、确认和循环保护沿用原有实现。

应用包包含 Python 源码，模型和环境需另行准备。默认使用以下路径。

- `~/Code/Qwen-Audio-Jev` 可用 `SKYDIVE_VOICE_ROOT` 覆盖。复用其中 `.runtime/qwen3-tts/venv/bin/python` 的解释器，不加载 TTS。
- 同级目录 `asr-streaming/models/qwen3-asr-mlx-4bit-mixed` 存放 ASR 权重。
- `~/jev-bench/venv-mlx/bin/python` 和 `~/jev-bench/tiny-mlx-4bit` 可分别用 `VOICE_JEV_PYTHON` 和 `VOICE_JEV` 覆盖。

## 复测

在 `apps/macos/` 目录运行。语音样本来自 `fixtures/voice`，指引和打断测试使用模拟桌面回执。签名应用的计算器测试会实际打开计算器。设备检查仅在麦克风已有授权时运行，保持输入静音，只计数。

```sh
scripts/check-release.sh
scripts/check-voice.sh --models
.build/voice/check-audio --check-device
app=dist/SkyDive.app/Contents/MacOS/SkyDive
"$app" --voice-check "$PWD/fixtures/voice/calculator.wav"
"$app" --check-stream
swiftc scripts/check-panel.swift -o .build/voice/panel-check
.build/voice/panel-check --voice
```

核对输出中的 PASS（本机历史验证摘录保存在本地 `reports/duplex/checks.txt`）。静音设备检查和音频文件回放不能验证真人在噪声下的打断体验。

## 屏幕采集中断

若提示系统停止采集，先在下一次任务之前查看日志。新版本在收到停止回调后拒绝沿用缓存帧，不会自动恢复点击。

```sh
grep -E 'CAPTURE_STOP|画面采集已中断' "$HOME/Library/Application Support/SkyDive/last-run.log"
df -h /System/Volumes/Data
```

记录时间、错误域和代码、已收帧数、最后一帧距停流的毫秒数和可用磁盘字节数。-3821 表示系统停止，-3817 表示用户停止。若磁盘紧张，可先释放空间，再保持同一显示器和同一任务复测。若仍复现，按时间核对锁屏、睡眠唤醒和显示器切换。单凭错误文案不能确定触发原因。

屏幕自检只采集自建窗口，随后注入 -3821 以测试停流保护。它不会复现系统主动终止的具体条件。

## 半句话停顿

本地判停沿用 Qwen-Audio-Jev 的未完句等待策略，并补充桌面指令的缺失参数判断。例如“帮我打开。”或“把文件移到。”即使带句号也先保留，不因静音变长而自动执行。继续说出目标后按合并转写重新判断，也可以手动发送。连续静音约 15 秒后丢弃未完成输入。完整指令没有新增固定等待。该判断基于中文句式，不能覆盖所有语义歧义。

运行 `scripts/check-voice.sh --models` 检查两秒停顿后续说的模拟用例及普通录音回放。输出 `loaded acoustic` 表示尾静音估计，要求真实模型时运行 `REQUIRE_JEV=1 scripts/check-voice.sh --models`。
