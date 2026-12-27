# sky-mqtt

基于 **MQTT v5.0 + Golang 1.23** 的低延迟多模态实时传输与控制网关实现。完整协议规范见 [docs/architecture/sky-mqtt-protocol.md](../../docs/architecture/sky-mqtt-protocol.md)。

## 核心特性

- **双车道防 TCP 队头阻塞**：同一会话拆分为 Fast Lane（`:rt`，20ms 音频 + 控制/ACK + LWT，`TCP_NODELAY` + 32KB 小发送缓冲）与 Bulk Lane（`:media`，屏幕截帧 + AX 树 + 窗口状态），大图片绝不阻塞语音与打断信令。
- **事件驱动 ~5fps 截帧 + Keyframe / 多脏区 Deltaframe**：
  - 画面静止时 **0 fps**；变化即采（最小间隔 200ms + 100ms 尾帧收敛）；
  - 36 字节固定二进制包头区分 `KEYFRAME (1)` 与 `DELTAFRAME (2)`，单包支持多块不相邻脏区；
  - 服务端 `FrameReconstructor` 维护内存 `*image.RGBA` 画布做 `< 1ms` 局部 `draw.Draw` 合成，按需编码 JPEG；发现 QoS 0 跳帧自动通过 `:rt` 车道发送带冷却的 `RequestKeyframe`（PLI）自愈。
- **20ms 音频流**：24 字节零拷贝二进制头 + 裸 Opus / PCM16，MQTT v5 `Topic Alias` 省去 50Hz Topic 字符串开销，Go 侧内置 40–60ms 环形抖动缓冲与丢包率/抖动统计。
- **AX 树与元数据**：客户端内容哈希去重 + Zstd 池化压缩 + 增量 `PATCH` 合并（基线缺失自动发 `RequestAxFull`）。
- **三类控制与双层 ACK**：区分 `NONE / RECV / EXEC`，内置 `AckTracker`（支持 `ACCEPTED` 刷新等待、重试与 `context` 截止时间）、`CmdDedupCache`（防 QoS 1 重传导致双击）及 `Precondition`（防错屏/错窗点击）。
- **可平滑演进架构**：v1 使用内嵌 `mochi-mqtt/server/v2` 实现零跳直投；通过 `TransportAdapter` 接口解耦，未来可无缝接入外置 EMQX + `paho.golang`。

## 目录结构

```text
server/sky-mqtt/
├── cmd/gateway/         # Golang MQTT v5 网关 (TCP + WebSocket + HTTP /stats & /aligned & /snapshot.jpg)
├── cmd/simclient/       # 双车道客户端模拟器 (20ms 音频 + Key/Delta 截帧 + AX + 时钟同步)
├── proto/protocol.proto # 完整 Protobuf 协议契约
└── internal/
    ├── protocol/        # 24B Audio / 36B Screen 二进制编解码、Topic 路由、Zstd 池化编解码
    ├── transport/       # TransportAdapter 接口 + mochi-mqtt/v2 Auth/ACL/IngressHook 实现
    ├── session/         # AudioJitterRing, FrameReconstructor, AxStore, AckTracker, TimelineAligner
    ├── adaptive/        # 拥塞与丢包自适应 RateHint 控制器
    └── client/          # CaptureFSM (事件截帧与 Key/Delta 切换) + DualClient Go SDK
```

## 快速启动与测试

```sh
cd server/sky-mqtt

# 运行全部单元测试与真实 TCP 端到端集成测试（含竞态检测）
go test -race -v ./...

# 启动 Golang MQTT 网关（默认 TCP :1883, WS :8083, HTTP :8090）
go run ./cmd/gateway --tcp :1883 --ws :8083 --http :8090 --token dev-secret

# 启动双车道模拟器（另开终端）
go run ./cmd/simclient --addr 127.0.0.1:1883 --session demo-1 --token dev-secret --duration 5s

# 查看实时会话统计 / 多模态对齐上下文 / 服务端合成画布快照
curl -s http://127.0.0.1:8090/stats
curl -s http://127.0.0.1:8090/sessions/demo-1/aligned
curl -s http://127.0.0.1:8090/sessions/demo-1/snapshot.jpg -o latest.jpg
```
