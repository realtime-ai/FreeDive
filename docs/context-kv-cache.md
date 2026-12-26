# OhMyDive 上下文批量清理与 KV-Cache 保活设计

本文档记录 OhMyDive 桌面智能体中**多轮上下文投影、滞回批量清理、中文 Token 估算与 HTTP 413 应急降级**的实现方案（借鉴自 `Mars-CRM-Agent/OpenSkydive` 的 `projection.js` / `thread.js` / `record.js`）。

## 1. 解决什么问题

多步桌面任务中，每一轮都会产生一张截图（约 1,000 tokens）和一棵无障碍控件树（中文网页常达上万字符）。如果不做结构化上下文治理，会出现三个典型问题：

1. **滑动窗口每轮删老图，KV-Cache 轮轮失效**：大模型前缀缓存要求从 `system` 到历史消息的前缀**逐字节完全一致**；每轮都改最前面那张图，会导致每一轮都从头重算 Prefill，首字延迟和费用双高。
2. **整条删除消息会破坏工具配对**：直接丢弃旧消息容易把 `tool_calls` 和 `tool` 结果拆散，触发 API 400 错误。
3. **中文按英文 3.5 字符/token 估算严重低估**：中文页面会被低估约 3 倍，导致清理阈值形同虚设，上下文在几轮内悄悄飙破 35,000+ tokens。

## 2. 总体架构与工作流程

```mermaid
flowchart TD
    S["每步观测: 窗口头 head + 无障碍树 + JPEG 截图"] --> D{"同一 App 控件树<br/>与上次完全一致?"}
    D -->|是| U["追加精简 result:<br/>App state unchanged<br/>(保留上一份完整状态受保护)"]
    D -->|否| A["Append-Only 追加到 ContextThread.log<br/>(仅内存标记 kind/app/head，不序列化)"]
    U --> E["估算总 tokens<br/>中文 1字≈1token · 其他 3.5字≈1token · 图=1000"]
    A --> E
    E --> H{"总 tokens > pruneHigh<br/>(50% = 16,384)?"}
    H -->|否| K["不做任何改动<br/>前缀逐字节不变 → KV-Cache 100% 命中"]
    H -->|是| P1["第 1 遍(从后往前): 圈定白名单 keep<br/>最新 2 张截图 + 每个 App 最新 1 份状态"]
    P1 --> P2["第 2 遍(从前往后): 最老非白名单下标<br/>加入单调集合 pruned，直降到 ≤ pruneLow (30% = 9,830)"]
    P2 --> V["投影 view(): 原地替换为短占位符<br/>[screenshot dropped] / [app state superseded]"]
    K --> V
    V --> API["发送 DeepSeek 请求<br/>(StreamedPlanner / DeepSeekClient)"]
    API -->|HTTP 413| F413["shrinkOn413(): 强制降到留 1 图 → 0 图重试"]
    F413 --> API
    API -->|任务结束| C["compact(): 原地覆写已清理/已归档图片数据释放内存"]
```

## 3. 核心参数与不变量

### 3.1 水库双水位线（`ContextLimits`）

即便模型支持 128K 或 1M 上下文，仍以 `maxWorkingTokens = 32,768` 作为工作记忆上限封顶，派生 5 个阈值：

| 阈值字段 | 占比 | 默认值（32K 封顶） | 作用 |
|---|---:|---:|---|
| `pruneHigh` | 50% | **16,384** | 超过此线触发一次批量清理 |
| `pruneLow` | 30% | **9,830** | 一次清理的目标水位（腾出 ~6.5K 缓冲带） |
| `observe` | 50% | **16,384** | 任务结束后触发异步摘要压缩的阈值 |
| `reflect` | 25% | **8,192** | 摘要本身过长时二次压缩阈值 |
| `keepTail` | 15% | **4,915** | 摘要切分点之后保留的原始尾部历史上限 |

**为什么能保住 KV-Cache？**
- 平时（`≤ 16,384`）前缀纹丝不动，连续多轮享受前缀缓存命中；
- 越过 `16,384` 后一口气压到 `≤ 9,830`，只在这一轮重算缓存，接下来重新蓄水到 `16,384` 的多轮里前缀再次完全冻结；
- `pruned: Set<Int>` **只增不减**（单调性），清理过的历史消息永久定型为固定占位文本。

### 3.2 两遍扫描白名单 + 原地占位投影（`ContextThread.prune` / `view`）

1. **原始日志 `log` 只追加、不删除**：每条消息的分类标签（`kind` / `app` / `head`）仅存在 Swift 结构体内存属性中，**永不序列化**进发往模型的 JSON。
2. **第 1 遍（从后往前）**：构造受保护白名单 `keep`：
   - 保护**最新 2 张截图**（`keepScreenshots = 2`）；
   - 保护**每个 App 最新 1 份无障碍状态**（按 `app` 去重）。
3. **第 2 遍（从前往后）**：从 `observedUntil` 开始，按时间顺序把不在 `keep` 中的旧截图 / 旧界面状态下标加入 `pruned`，直到预估总 token 降到 `≤ pruneLow` 立刻停手。
4. **原地替换占位符（不删消息）**：
   - 已清理截图 → `{ role: "user", content: "[screenshot dropped]" }`
   - 已清理界面树 → 保留动作结果首行 `head`，大段控件树替换为 `"[app state superseded]"`
   - 整条消息及 `tool_call_id` 完好保留，工具调用与返回永不拆散。

### 3.3 中日韩宽字符 Token 估算（`ContextTokenEstimator`）

- 图像：固定按 **1,000 tokens / 张** 估算；每条消息加 **4 tokens** 结构开销。
- 文本：识别 Unicode 宽字符区段（中日韩汉字 `U+2E80–U+9FFF`、`U+F900–U+FAFF`、`U+20000–U+3FFFF`、韩文 `U+AC00–U+D7AF`、全角符号 `U+FF00–U+FFEF`）：
  $$\text{tokens} = \left\lceil \frac{\text{总标量数} - \text{宽字符数}}{3.5} + \text{宽字符数} \right\rceil$$
- 18,000 字的中文网页控件树会准确估为 **18,000 tokens**（老算法除以 3.5 会误估为 5,143 tokens），从而及时触发 50%→30% 批量清理。

### 3.4 极端兜底与内存回收

1. **HTTP 413 应急降级（`shrinkOn413`）**：若网关直接返回 `HTTP 413 Payload Too Large`，无论估算 token 为多少，按 **`[保留 1 张图 → 0 张图]`** 两档强制剥离旧截图并立即重发（已在 `StreamedPlanner` 流式路径与 `DeepSeekClient.decide(thread:)` 中接入）。
2. **安全切分与乐观并发摘要（`cutPoint` + `applyObservation`）**：只允许切在用户 `.instruction` 消息之前，绝不切在工具调用与结果之间；异步摘要生效前校验 `(from, base)` 一致性。
3. **内存真释放（`compact`）**：在任务退出（`defer { contextThread.compact() }`）或摘要生效后，原地将已清理/已归档的 JPEG `Data` 与旧控件树覆写为短占位字符串，释放进程内存，同时保持投影视图逐字节一致。

## 4. 代码落点与测试覆盖

- **核心实现**：[Sources/DiveCore/ContextProjection.swift](../Sources/DiveCore/ContextProjection.swift)
- **流式规划器集成**：[Sources/DiveCore/StreamedPlanner.swift](../Sources/DiveCore/StreamedPlanner.swift)（`appendStepObservation` / `buildStreamPayload(thread:)`，合并相邻用户块保持 `user/assistant` 严格交替）
- **结构化决策集成**：[Sources/DiveCore/DeepSeekClient.swift](../Sources/DiveCore/DeepSeekClient.swift)（`buildPayload(thread:)` / `decide(thread:)` + HTTP 413 自动缩图重试）
- **主执行引擎接入**：[Sources/SkyDive/AgentEngine.swift](../Sources/SkyDive/AgentEngine.swift)（单任务共享 `ContextThread`，日志输出 `STEP N CONTEXT tokens=... pruned=... shots=... states=...` 及 `HTTP_413_SHRINK`，结束时 `compact()`）
- **单元测试**：[Tests/DiveCoreTests/ContextProjectionTests.swift](../Tests/DiveCoreTests/ContextProjectionTests.swift)
