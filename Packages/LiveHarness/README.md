# LiveHarness

Swift 包，支持 macOS 14、iOS 17 及以上。宿主应用可以有更高的系统要求。该包只依赖 Swift 标准库和 Foundation。Mac 主工程直接使用它。iOS 目前通过独立的联合测试验证接口，正式应用尚未接入。

## 责任划分

- 任务由 `TaskPolicy` 表示。每次观察后，结合静态的 `DeviceProfile` 和当次的 `ObservationEvidence` 重新计算 `StepCapabilities`。看不到任何有效内容时暂停。只读指引不发输入。只有画面或仅可使用外设时，一次观察最多安排一个输入，调用方应在下一步重新采集。
- `DeviceActionExecuting` 的上下文由宿主定义。原生窗口、AX 对象、蓝牙特征值不要放进动作模型。宿主必须拒绝不支持的动作，在输入前检查权限、目标、用户接管和风险确认。模式判断本身不授予权限。每次下发都要准确提供 chained 标记。
- `MultiTurnSession` 管理指令代次，`DualLoopState` 管理异步复核。新任务要取消旧推理，并拒绝旧代次写回。进度板只接收确实执行过的动作。缺少控件时为 `ProgressObservation.controlFingerprint` 传 nil，仍需用画面、里程碑和失败次数判定停滞。
- 当前 Mac 模型提示词、脚本策略、快捷键、截图选择和安全拦截留在宿主。共享动作枚举可以表达桌面专有动作，手机端不能据此推断自己支持这些动作。示例移动适配器只接受虚拟设备的坐标点击。

## 本地验证

在 SkyDive 根目录执行以下命令。主工程测试不会自动运行依赖包的测试。

```sh
swift test
swift test --package-path Packages/LiveHarness
swift test --package-path Tests/AppleInterop
swift build -c release
```

AppleInterop 使用 Swift 6、macOS 15 及以上，默认查找同级仓库 `../OhMyDive-iOS/Packages/OhMyDiveCore`。路径不同可用 `OHMYDIVE_IOS_CORE_PATH` 指向该包的绝对路径。这个测试使用现有的 `OperatingMode`、`HardwareAction` 和 `MockHardwareActuator`，不连接外设、不打开屏幕共享、不启动模型。它验证 0…1000 到 0…1 的坐标换算、指引不执行、急停拒绝输入。真机需另测旋转、撤销共享和断连。

## 下一步接入 iOS

先把本目录作为本地包加入 iOS 工程，链接 LiveHarness 产品。由宿主把 copilot 映射为无输入，demo 绑定独立模拟器，hardware 仅在配对、校准及用户授权有效时启用。将一轮执行限制在同一画面与同一设备上，断连、旋转或改口时丢弃未执行动作。图像处理、系统权限和外设回执仍在 iOS 端处理。
