# 实验功能：PocketJS 表盘 UI

用 [PocketJS](https://github.com/pocket-nexus/pocketjs) 重画 M5Stack StopWatch 的表盘。这是一个**独立的实验固件**，不改动标准固件；不刷它就不受影响，重新安装标准固件即可退回。

![六种状态：等待配对、就绪、执行中、待确认、急停、清除配对](docs/preview.png)

上图由 PocketJS 模拟器渲染，不是真机照片。

## 状态

- 已验证：UI 编译、固件完整编译（ESP-IDF release/v6.2）、镜像能放进 OTA1、模拟器渲染、`tools/dial_text_test.cpp`。
- **尚未在真机上验证**：启动、帧率、BLE 配对与 HID、按键、震动、内存余量。

## 结构

| 路径 | 内容 |
| --- | --- |
| `app/` | 界面（Solid TSX）和状态模型。MicroTS 把它编译成 Rust，设备上没有 JavaScript 引擎 |
| `native/ohmydive_dial/` | 按键、指令执行、电量，并把状态发给界面 |
| `../../firmware/overlay/.../ble_hid_service.cpp`、`action_protocol.h` | 与标准固件共用同一份源码，协议一致 |

界面只负责显示。放行高危操作和急停只由实体按键在原生代码里处理；触屏只能在就绪时发一次中心测试点击。

## 与标准固件的行为差异

- 蓝色 B 键**按下即急停**（标准固件是松开后），并且能打断正在发送的滑动或输入。
- 黄色 A 键只有在确认弹窗出现**之后**才按下的短按才算放行；急停会同时撤销待确认的请求。急停期间收到的确认请求会被拒绝（`emergency_stopped`）。
- 按住 A + B 时显示 3 秒清除配对的进度。
- **没有 Wi-Fi**：`wifi_config` 返回 `wifi_unsupported`，不保存任何内容。
- `status` 回执多出 `"ui":"pocketjs"`、`psram`（外接内存剩余字节）和 `psram_total`。
- 动态文字使用内置字库（约 2,700 个常用汉字）。生僻字显示为方框，emoji 会被去掉，过长的文字以 `…` 结尾。

## 编译

需要 ESP-IDF 6.x（标准固件用的是 5.5，两者要分开安装）、[Bun](https://bun.sh)、Rust 1.98.1（含 `wasm32-unknown-unknown`、`riscv32imafc-unknown-none-elf`），以及 Xtensa Rust：

```sh
rustup toolchain install 1.98.1 --target wasm32-unknown-unknown --target riscv32imafc-unknown-none-elf
espup install --toolchain-version 1.97.0.0 --targets esp32s3
export IDF_PATH=/path/to/esp-idf   # release/v6.2，已执行 install.sh esp32s3
./build.sh                         # 生成 .build/ohmydive-dial-ota.bin
```

首次编译会下载思源黑体（8 MB，校验 SHA-256，不进仓库）。

## 安装到真机

在 `firmware/esp32-stopwatch/` 下执行。它和标准固件一样只写 OTA1，保留 OTA0 里的原厂固件：

```sh
python3 scripts/device.py install --port /dev/cu.usbmodemXXXX \
  --image experimental/pocketjs/.build/ohmydive-dial-ota.bin
```

退回标准固件：再执行一次不带 `--image` 的 `install`。

> 不要使用 `.build/firmware/ohmydive-dial.bin` 或 `pocket build --deploy`：它们会从 0x0 或 OTA0 开始写，覆盖原厂固件。

## 预览和资源

```sh
./build.sh --assets-only && bun install
bun run preview                                        # .build/preview/*.png
python3 tools/render_assets.py NotoSansSC-Bold.otf     # 重新生成 app/images 全部图片（需要 Pillow、NumPy）
python3 tools/make_charset.py dict.txt                 # 重新生成字库字表
```

字体：Noto Sans SC，SIL OFL 1.1（`app/fonts/NotoSansSC-OFL.txt`）。
