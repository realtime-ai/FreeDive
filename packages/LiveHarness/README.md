# LiveHarness

跨平台共享 Swift 核心包（支持 **macOS 14+ / iOS 17+**，仅依赖 Swift 标准库与 `Foundation`），由本仓库内的 [apps/macos](../../apps/macos) 与 [apps/ios](../../apps/ios) 共同直接依赖。

## 责任划分

- **能力与策略收敛**：任务由 `TaskPolicy` 表示。每次观察后，结合静态的 `DeviceProfile` 和当次的 `ObservationEvidence` 重新计算 `StepCapabilities`。看不到任何有效内容时暂停；只读指引不发输入；只有画面或仅可使用外设时，一次观察最多安排一个输入，调用方应在下一步重新采集。
- **执行器边界**：`DeviceActionExecuting` 的上下文由宿主定义。原生窗口、AX 对象、蓝牙特征值不放进共享动作模型。宿主必须拒绝不支持的动作，在输入前检查权限、目标、用户接管和风险确认。模式判断本身不授予权限。每次下发都要准确提供 `chained` 标记。
- **多轮、代次与长程监控**：`MultiTurnSession` 管理指令代次，`DualLoopState` 管理异步复核。新任务要取消旧推理，并拒绝旧代次写回。`ProgressBoard` 只接收确实执行过的动作；无控件树场景为 `ProgressObservation.controlFingerprint` 传 `nil`，`ProgressWatchdog` 仍按画面变化、里程碑和失败次数判定停滞与恢复。
- **平台适配分工**：
  - **macOS (`apps/macos`)**：本地 ScreenCaptureKit + AX 控件树 + 提示词/连发急停 + 本地语音与 MCP。
  - **iOS (`apps/ios`)**：`LiveHarnessMobileBridge` 将 `copilot` 映射为无输入、`demo` 绑定模拟器、`hardware` 仅在 ESP32 配对握手且授权有效时启用，断连或物理 B 键急停即锁死输入且零重放。

## 本地验证

在仓库根目录执行：

```sh
swift test --package-path packages/LiveHarness
swift test --package-path apps/macos
./apps/ios/scripts/check-all.sh
swift test --package-path tests/apple-interop
```

`tests/apple-interop` 默认链接同仓库的 `packages/LiveHarness` 与 `apps/ios/Packages/OhMyDiveCore`，验证 0…1000 到 0…1 的坐标换算、指引模式不发输入、急停后拒绝输入等跨端契约。
