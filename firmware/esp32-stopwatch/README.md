# OhMyDive ESP32 Companion Firmware (M5Stack StopWatch)

为 **M5Stack StopWatch（ESP32-S3R8 · 466×466 圆形 AMOLED 触摸屏 · 实体 A/B 键 · 线性马达震动 · 磁吸背壳）** 打造的伴侣硬件固件，作为 `OhMyDive Mobile (apps/ios)` 的免 MFi 蓝牙 HID 执行外设（蓝牙名：`OhMyDive Click`）。

## 核心能力

1. **标准复合 BLE HID（免 MFi，iOS 原生识别）**：
   - `Report 1` — **Usage Page `0x0D` 多点触控数字化仪（Touch Screen）**：1:1 绝对坐标 `0..32767` 点击、长按与 16 步平滑滑动（iPhone 仅需开启 `设置 → 辅助功能 → 缩放（1× 不放大）`，无需 AssistiveTouch 小白点）。
   - `Report 2` — **Usage Page `0x07` 标准键盘**：支持 `Cmd + Space` 唤起 Spotlight 打开任意 App、`Cmd + V`、`Enter`、ASCII 输入。
   - `Report 3` — **Usage Page `0x0C` 系统控制**：`AC Home` 回桌面、音量与媒体键。
   - `Report 4` — **Usage Page `0x10` Unicode 直写**：将 UTF-8 中文与 Emoji 转为 UTF-16LE 码元直接注入。
   - `Report 5` — **Usage Page `0x01` 鼠标兜底**：兼容 AssistiveTouch 模式。
2. **双通道指令接收（与 `apps/ios` `ESP32BLEContract` & `ESP32WireProtocol` 字节级对齐）**：
   - **BLE GATT 自定义指令服务**（`6E400001-B5A3-F393-E0A9-E50E24DCCA9E`）：接收 iOS App 离线直连 JSON 动作并实时 Notify 回执与实体按键事件。
   - **USB Serial JTAG 调试通道**：插上电脑可直接发 JSON 命令做真机靶心与手势验收。
3. **M5Stack StopWatch 圆形深海玻璃表盘 + 物理安全护栏**：
   - 466×466 AMOLED 表盘实时展示 BLE HID / Wi-Fi / 电量、当前执行动作与高危确认弹窗。
   - **黄色 A 键**：待命短按发中心校准点击 `(0.50, 0.50)`；长按发 `Cmd+Space`；高危确认态短按**物理放行**并震动反馈。
   - **蓝色 B 键**：随时一按**物理急停**（长震 + 立即发全通道释放包 + 锁死一切 HID 输出 + 通知手机中止任务）；再次短按恢复待命。
   - **A + B 同时按住 3 秒**：清除全部蓝牙配对记录（切换手机或刷新 iOS HID 缓存用）。

## 构建、测试与安全刷机

以下命令均在 `firmware/esp32-stopwatch/` 目录下执行：

### 1. 运行纯 C++ 主机协议与 HID 打包单元测试

```sh
./scripts/test_host.sh
```

### 2. 编译真实 M5Stack StopWatch ESP32-S3 固件（ESP-IDF 5.5+）

```sh
export IDF_PATH=/path/to/esp-idf
# 可选：若本机已有 M5StopWatch-UserDemo 第三方组件缓存，可设置复用以省去约 480MB 下载
# export OHMYDIVE_STOPWATCH_CACHE=/path/to/M5StopWatch-UserDemo
# export STOPWATCH_IDF_PYTHON=/path/to/idf-python-env

zsh scripts/build_firmware.sh
```

### 3. 安全刷入 OTA1（保留原厂 OTA0 与出厂数据）

```sh
# 建议用 ESP-IDF Python 环境执行；可通过 --expected-mac 或 OHMYDIVE_ESP32_MAC 指定目标设备 MAC 防误刷
python3 scripts/device.py install --port /dev/cu.usbmodemXXXX --expected-mac AA:BB:CC:DD:EE:FF
```

### 4. USB 快捷发指令验证真机效果

```sh
python3 scripts/device.py send --port /dev/cu.usbmodemXXXX '{"t":"tap","x":0.5,"y":0.5,"label":"中心测试"}'
```

## 实验功能

- [PocketJS 表盘 UI](experimental/pocketjs/README.md)：独立的实验固件，用 PocketJS 渲染更精细的表盘；默认不编译，不影响以上流程。
