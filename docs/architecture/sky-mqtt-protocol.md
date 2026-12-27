# 基于 MQTT v5.0 + Golang 的多模态实时传输与控制方案（`sky-mqtt`）

面向桌面/端侧 Agent（OhMyDive macOS / iOS / `sky-server`）的低延迟多模态上行与可靠控制协议规范，对应完整 Go 1.23 实现 [server/sky-mqtt/](../../server/sky-mqtt/) 与 Protobuf 契约 [protocol.proto](../../server/sky-mqtt/proto/protocol.proto)。

---

## 1. 核心设计结论（TL;DR）

直接将 50 Hz 音频小包、几十 KB 的屏幕截帧、结构化 AX 树和需要 ACK 的控制命令塞在同一条 TCP 连接里，会在弱网/波动下引发严重的 **TCP 队头阻塞（HoL Blocking）** 与重传雪崩。本协议以六项核心机制化解该问题：

1. **协议基线 MQTT v5.0**：用 `Topic Alias` 将 50 Hz 音频包的 Topic 字符串开销压到 0 字节；用 `Message Expiry Interval` 自动丢弃过期音视频；用 `Response Topic + Correlation Data` 承载标准控制应答。
2. **双连接双车道隔离**：同会话拆分为 **Fast Lane (`:rt`)**（20ms 音频 + 控制/ACK + LWT，`TCP_NODELAY` + 小发送缓冲）与 **Bulk Lane (`:media`)**（屏幕截帧 + AX 树 + 窗口状态），确保大图片绝不阻塞 20ms 语音和 `barge-in` 打断指令。
3. **事件驱动截帧 + Key/Delta 分层**：画面静止时 **0 fps**；变化即采（最小间隔 150–200ms + 80–120ms 尾帧收敛）。区分 `Keyframe`（全帧）与 `Deltaframe`（多脏区补丁），常规 UI 变动带宽直降 5–10×，丢包通过 PLI 1 个 RTT 自愈。
4. **二进制媒体 + Protobuf/Zstd**：严禁 Base64 封装音视频。`audio` / `screen` 使用固定 Big-Endian 二进制头（24B / 36B）+ 裸载荷零拷贝解析；AX 树经端侧裁剪 + 内容哈希去重 + Zstd 池化压缩（6–10×）。
5. **传输 QoS 与业务 ACK 分离**：区分 `Class 0 (NONE)`、`Class 1 (RECV)`、`Class 2 (EXEC)`，结合 `cmd_id` 60s LRU 去重、`deadline_ms` 与 `Precondition`（如 `expected_frame_id` / 窗口校验）防止错屏与双击。
6. **Golang 服务端内置 Broker 优先**：v1 内嵌 `mochi-mqtt/server/v2`（`OnPublish` 零跳直投内存队列），通过 `TransportAdapter` 抽象接口解耦，未来水平扩容可无痛切换到外置 EMQX + `paho.golang`。

### 目标指标

| 指标 | 目标 |
| --- | --- |
| 音频端到端抖动（含 40ms Jitter Buffer） | `< 60 ms` |
| 画面变化 → 服务端合成就绪 P95（良网） | `< 180 ms` |
| 屏幕静止时图像带宽占用 | `0 fps`（仅心跳） |
| 高优控制信令（Cancel / Barge-in）到达 P95 | `< 100 ms` |

---

## 2. 系统拓扑与抗 TCP 队头阻塞

- **双连接模式（公网 / Wi-Fi / 4G 推荐）**：同会话建立两条 MQTT ClientID：`{dev}:{sid}:rt` 与 `{dev}:{sid}:media`，均走 MQTT over TLS (`8883`) 或 WSS (`443`)，共享鉴权 Token。Go 服务端按 `session_id` 聚合到同一 `Session` 对象，单车道断线不误杀另一车道上下文。
- **单连接降级模式（本机 / 千兆内网 / 极简端）**：客户端在应用层实现严格优先级调度（`ctrl/ack > audio > ctrl > meta/state > screen > ax`），大载荷（`> 24 KB`）切分为 16 KB Slice 交错发送并收紧 `SO_SNDBUF` 至 64 KB。

---

## 3. Topic 体系、QoS 矩阵与 MQTT v5 属性

所有 Topic 以 `v1/s/{sid}/...` 为前缀，Go `AuthHook` 实施严格会话级 ACL（客户端仅能读写自身 `session_id`）。

| Topic | 方向 | 车道 | QoS | Alias | Expiry | 线格式与背压策略 |
| --- | --- | --- | --- | --- | --- | --- |
| `v1/s/{sid}/up/audio` | C → S | `:rt` | QoS 0 | 1 | 200 ms | 24B Binary Header + Opus/PCM16；满队列丢最旧帧 |
| `v1/s/{sid}/dn/audio` | S → C | `:rt` | QoS 0 | 11 | 300 ms | 24B Binary Header + TTS 20ms；收到 `barge_in` 即刻清空 |
| `v1/s/{sid}/up/screen` | C → S | `:media` | QoS 0 (Key 可选 1) | 2 | 1500 ms | 36B Binary Header + Keyframe / 多脏区 Deltaframe；1-Slot 最新覆盖（Keyframe 不可被 Delta 覆盖） |
| `v1/s/{sid}/up/meta/state` | C → S | `:media` | QoS 0 | 3 | 1500 ms | Protobuf/JSON（`< 1 KB`）；窗口/焦点/光标/URL 变更即发 |
| `v1/s/{sid}/up/meta/ax` | C → S | `:media` | QoS 0/1 | 4 | 3000 ms | Protobuf/JSON + Zstd；内容哈希不变则跳过，Patch 缺基线可请求 Full |
| `v1/s/{sid}/up/ctrl` | C → S | `:rt` | QoS 0/1 | 5 | 依 TTL | 控制信令；按 `ack_mode` 附带 `Response Topic` |
| `v1/s/{sid}/up/ctrl/ack` | C → S | `:rt` | QoS 1 | 6 | 10 s | 客户端对服务端命令的业务回执（`ACCEPTED / DONE / FAILED`） |
| `v1/s/{sid}/dn/ctrl` | S → C | `:rt` | QoS 0/1 | 12 | 依 TTL | 动作执行、`RequestKeyframe`、`RateHint`、`barge_in` |
| `v1/s/{sid}/dn/ctrl/ack` | S → C | `:rt` | QoS 1 | 13 | 10 s | 服务端对客户端命令的业务回执（`clock_sync` / 握手） |
| `v1/s/{sid}/sys/presence` | C → S | `:rt` | QoS 1 | — | — | Retained + LWT 遗嘱；异常断线即时清理会话 |

**会话保活约定**：`KeepAlive = 10s`、`CleanStart = true`、`SessionExpiryInterval = 0`（不堆积过期实时流）；`:rt` 车道每 3s 发轻量 `clock_sync` 实现 `< 6s` 死链发现。重连后自动发 `session_hello` + `screen(trigger=INIT)` + `ax(mode=FULL)`。

---

## 4. 四类数据协议详设

### 4.1 20ms 音频分片（`up/audio` / `dn/audio`）

- 24 字节 Big-Endian 二进制头（Magic `0xA501`）+ 裸音频载荷，严禁 QoS 1 或 Base64：
  - `Codec`：`1 = PCM16`、`2 = Opus`
  - `Flags`：`bit0 = VAD_SPEECH`、`bit1 = DTX_SILENCE`、`bit2 = START_OF_UTTERANCE`、`bit3 = END_OF_UTTERANCE`
  - `Seq (u32)`、`PtsMs (u64)`、`SampleRate (u16)`、`Channels (u8)`、`FrameMs (u8)`、`TurnID (u16)`、`PayloadLen (u16)`
- 公网推荐 Opus 20ms（24–32 kbps，开启 DTX 静音段降至 2–5 Hz）；本机/局域网直连本地 ASR 可用 PCM16 16kHz mono（640 B/包）免去编解码开销。
- Go 服务端内置 40–60ms 环形抖动缓冲（`AudioJitterRing`），按 `seq` 顺序消费并统计丢包与抖动。

### 4.2 非固定帧率事件驱动屏幕截帧（`up/screen`）

- 36 字节 Big-Endian 二进制头（Magic `0x5301`）+ Keyframe JPEG/WebP 或多脏区 Delta 补丁流（每块 12B 头部 `X, Y, W, H, Len` + 子图字节）：
  - **触发 Keyframe (`frame_type = 1`)**：初始化/重连/分辨率变更；脏区总面积超过 35%–40% 或脏区数 `> 8`；达到最大 GOP（连续 30–50 帧 Delta 或活跃 10–15s）；收到服务端 `RequestKeyframe`（PLI）。
  - **触发 Deltaframe (`frame_type = 2`)**：常规局部改动（打字、悬浮菜单、弹窗），合并相交脏区并按 8px 对齐后单包发出。
  - **依赖校验与自愈**：`FrameReconstructor` 维护内存 `*image.RGBA` 画布（`< 1ms` 局部 `draw.Draw` 合成，按需编码 JPEG）；发现 `BaseFrameID` 不匹配即丢弃并通过 `:rt` 发送带 200ms 冷却的 `RequestKeyframe`。
  - **1-Slot 覆盖规则**：新 Keyframe 可覆盖任意待发帧；新 Deltaframe 只能覆盖旧 Deltaframe，绝不覆盖未发出的 Keyframe。

### 4.3 屏幕 AX 树与窗口元数据（`up/meta/state` + `up/meta/ax`）

- `up/meta/state`（`< 1 KB`）：活跃 App、窗口标题/坐标、DPI 缩放、光标坐标、聚焦控件、浏览器 URL 和最新 `ax_rev`。
- `up/meta/ax`（Zstd 压缩后 2–8 KB）：端侧裁剪至 300–500 个可见交互/文本节点，坐标对齐截帧坐标系；内容哈希（xxHash64）不变则跳过发送；支持 `FULL` 与 `PATCH(base_ax_rev)`，缺基线时由服务端发 `RequestAxFull` 自愈。

### 4.4 控制信令与双层 ACK（`*/ctrl` + `*/ctrl/ack`）

| 控制级别 | `ack_mode` | MQTT QoS | 典型指令 | 超时 / 重试 / 幂等策略 |
| --- | --- | --- | --- | --- |
| Class 0（发后即忘） | `NONE` | QoS 0 | `rate_hint`、光标遥测、状态同步 | 无业务 ACK；后续覆盖即可 |
| Class 1（快速签收） | `RECV` | QoS 1 | `barge_in`、`request_keyframe`、`capture_policy`、`clock_sync` | 200–500ms 内回 `ACCEPTED/DONE`，幂等允许重试 1–2 次 |
| Class 2（执行确认） | `EXEC` | QoS 1 | GUI 动作（`click`/`type`/`drag`/`hotkey`）、状态变更 | 必带 `cmd_id` + `deadline_ms` + 可选 `Precondition`；端侧 60s LRU 去重防双击，执行完回 `DONE(result_frame_id)` |

---

## 5. 时钟同步与多模态时间线对齐

- 所有上行头使用客户端单调时钟 `client_mono_ms`（规避系统挂钟 NTP 跳变）。
- 通过轻量三时间戳 `clock_sync`（`t1/t2/t3/t4` + EWMA 平滑）估算 RTT 与时钟偏移。
- Go 侧 `TimelineAligner` 按 `screen.ax_rev_hint == ax.ax_rev`（或 `|ax.ts - screen.ts| ≤ 250ms`）绑定截帧与 AX 树，并在语音判停 `turn_end_pts_ms` 时提取时间窗内的对齐多模态上下文。

---

## 6. Golang 服务端架构与带宽预算

### 实现与演进

- **v1 内嵌模式**：使用 `github.com/mochi-mqtt/server/v2`，`IngressHook.OnPublish` 非阻塞投递到会话内存队列（绝不在读协程内解码图片或解压 Zstd），Zstd 解码器通过 `sync.Pool` 复用并限制最大解压内存防压缩炸弹，`adaptive.Controller` 依据 RTT/丢包动态下发 `RateHint`。
- **集群演进**：业务层仅依赖 `internal/transport.TransportAdapter`，未来接入外置 EMQX + `paho.golang` 时协议与客户端零改动。

### 带宽与服务端资源参考（单路 / 100 路并发）

| 场景 | 音频上行 | 屏幕截帧 | AX + State + Ctrl | 单路总上行 | 100 路并发估算 |
| --- | --- | --- | --- | --- | --- |
| 完全静止 + 静音（Opus DTX） | ~3 kbps | 0 kbps (0 fps) | ~1 kbps | ~4 kbps | ~0.4 Mbps |
| 仅语音 + 静止屏幕 | Opus ~34 kbps / PCM16 ~275 kbps | 0 kbps | ~2 kbps | 36 / 277 kbps | 3.6 / 28 Mbps |
| 典型交互（语音 + 2fps 局部变化） | Opus ~34 kbps | Key+Delta ~160–240 kbps（较全帧省 70%+） | ~35 kbps | ~0.25–0.31 Mbps | ~25–31 Mbps，~700 MB RAM |
| 高峰突发（5fps 滚动/切窗） | Opus ~34 kbps | 混合 Key+Delta ~0.9–1.6 Mbps | ~120 kbps | ~1.05–1.75 Mbps | ~105–175 Mbps（触发 `RateHint` 降帧） |

---

## 7. 代码与验证入口

- 完整实现与模拟器：[server/sky-mqtt/README.md](../../server/sky-mqtt/README.md)
- Protobuf 协议定义：[server/sky-mqtt/proto/protocol.proto](../../server/sky-mqtt/proto/protocol.proto)
- 本地端到端验证：
  ```sh
  cd server/sky-mqtt && go test -race -v ./...
  ```
