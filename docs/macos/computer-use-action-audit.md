# 行业主流 Computer Use 指令体系梳理、SkyDive 差异对比与优化方案

> 调研对象：Anthropic Claude (`computer_20250124` / `computer_20251124`)、OpenAI CUA (`Responses API / computer`)、Google Gemini Computer Use、ByteDance UI-TARS，对照 SkyDive 当前实现（`Sources/DiveCore/AgentAction.swift`、`StreamedPlanner.swift`、`DeepSeekClient.swift`、`Sources/SkyDive/InputController.swift`）。

---

## 一、行业主流 Computer Use 指令集全景对比

| 能力类别 | 动作 / 原语 | Anthropic Claude (`20250124`/`20251124`) | OpenAI CUA (`computer`) | Google Gemini Computer Use | ByteDance UI-TARS | **SkyDive（当前）** |
|---|---|---|---|---|---|---|
| **基础点击** | 左键单击 | `left_click` | `click(button=left)` | `click_at` | `click` | `click`（支持 `#id` 与坐标） |
| | 双击 | `double_click` | `double_click` | `double_click` | `left_double` | `double_click` |
| | 右键单击 | `right_click` | `click(button=right)` | —（靠组合键/右键扩展） | `right_single` | `right_click` |
| | **三击（选整行/段）** | **`triple_click`** | 可选 `click_count` | **`triple_click`** | — | **缺失** |
| | **中键点击（新标签打开）** | **`middle_click`** | **`click(button=middle)`** | — | — | **缺失** |
| | **修饰键点击（Cmd/Shift+Click）** | `hold_key` + `left_click` | `click` + modifiers | 组合键配合 | — | **缺失** |
| **指针移动/悬停** | **悬停（不点击）** | **`mouse_move`** | **`move`** | **`hover_at`** | 支持（部分版本） | **缺失** |
| | 查询当前光标位置 | `cursor_position` | — | — | — | 内部可读，未对模型暴露 |
| **拖拽与画布** | 两点拖拽 | `left_click_drag` | `drag(path=[p0,p1])` | `drag_and_drop` | `drag` | `drag`（刚补齐） |
| | 多点连续轨迹 | `left_mouse_down`+`move`+`up` | **`drag(path=[p0..pn])`** | — | — | `draw / draw_path`（刚补齐） |
| | **低层按住/松开左键** | **`left_mouse_down` / `left_mouse_up`** | — | — | — | **缺失** |
| **滚动** | 整页滚动 | `scroll` | `scroll` | `scroll_document` | `scroll` | `scroll`（仅窗口中心） |
| | **定点滚动（分栏/弹窗）** | **`scroll(coordinate)`** | **`scroll(x, y, dx, dy)`** | **`scroll_at(x, y)`** | **`scroll(start_box)`** | **流式 DSL 缺失（仅 JSON Schema 有 `x,y`）** |
| **键盘输入** | 文本输入 | `type` | `type` | `type_text_at` | `type` | `type`（剪贴板粘贴，中文友好） |
| | **清空后替换输入** | 需 `key(ctrl+a)` + `type` | 需组合键 | **`type_text_at(clear_before_typing)`** | 需组合键 | 需手动 `select_all` + `type` |
| | 快捷键/按键 | `key` | `keypress(keys[])` | `key_combination` | `hotkey` | `hotkey` + `enter/tab/escape` |
| | **长按按键** | **`hold_key(duration)`** | — | — | — | **缺失** |
| **视觉/感知** | 主动截屏 | `screenshot` | `screenshot` | 自动回传 | 自动回传 | 8 FPS 自动变化门控 + 按需强制取帧 |
| | **局部高分放大看图** | **`zoom(region)`**（`20251124`） | — | — | — | **缺失** |
| **高层快捷原语** | 浏览器导航 | 无（需键鼠） | 无（需键鼠） | `navigate` / `go_back` / `go_forward` / `open_web_browser` / `search` | 无 | `goto` / `back` / `forward` / `reload` / `new_tab` / `close_tab` |
| | 打开原生应用 | 无（靠 bash/UI） | 无 | — | — | **`open_app`（OS 直达）** |
| | 多显示器切换 | 单屏 `display_number` | 单屏 | 单屏 | 单屏 | **`switch_display`（独有优势）** |
| | 语义控件定位 | 纯像素坐标 | 纯像素坐标 | 纯归一化坐标 | 纯坐标 | **`#id` AX 树 + Set-of-Marks 混合定位（独有优势）** |
| **流程控制** | 等待 / 结束 / 失败 | `wait` | `wait` | `wait_5_seconds` | `wait` / `finished` / `call_user` | `wait` / `done` / `fail` / `point`（指引模式） |
| **单轮多动作** | 批处理/连招 | 单步为主 | `actions[]` 批处理 | 单步/多调用 | 单步 | **流式逐行 TTFA 连招（1~4 步即时执行）** |

---

## 二、SkyDive 相对行业的优势与核心差异

### 1. SkyDive 已具备的架构优势（值得继续保留）
1. **AX 控件 `#id` + Set-of-Marks 混合定位**：主流云端 CUA 基本是纯视觉像素坐标；SkyDive 结合 macOS Accessibility Tree 编号，常规按钮/输入框几乎零点偏，且大幅省 token。
2. **流式首行即时执行（TTFA）+ 多行连招**：不需要等整条回复生成完才动手，配合 8 FPS `ChangeGate` 在交互响应上显著快于传统「截屏 → 思考 → 单步执行 → 固定等待」循环。
3. **macOS 原生增强**：`open_app` / `open_url` 直达、`switch_display` 多屏协同、剪贴板保真 `Cmd+V` 防中文输入法吞字，以及 `point` 屏幕指引模式，都是行业通用 API 未覆盖的桌面体验优势。

### 2. 当前最突出的 6 项能力短板
1. **缺少 `hover`（悬停移动）—— 行业 4 家全部标配**
   - **痛点**：网页和桌面应用中大量操作入口仅在鼠标悬停时出现（如 Notion 块操作按钮、飞书/Slack 消息悬浮菜单、二级下拉导航、Tooltip 提示、关闭按钮）。当前 SkyDive 只能点击，无法触发悬停态。
2. **流式路径缺少定点滚动（`scroll_at`）**
   - **痛点**：`StreamedPlanner` 的 `scroll down 5` 固定传入 `x: nil, y: nil`，永远在窗口正中心滚动；在三栏布局（系统设置、微信、Finder、邮箱、VS Code、弹窗列表）中，根本无法滚动左侧导航栏或弹窗内部滚动区。
3. **缺少局部高分放大（`zoom`）**
   - **痛点**：在 2K/4K 外接屏或信息密集的表格、设计软件、小字号网页中，整屏缩放后的 JPEG 会丢失细小图标或密集数字细节。Anthropic `computer_20251124` 引入 `zoom` 后，小目标定位准确率显著提升。
4. **缺少修饰键点击、三击与中键点击**
   - **痛点**：
     - `triple_click`：在文本/代码/地址栏快速选中整行或整段；
     - `modifier_click`（`cmd+click` / `shift+click` / `opt+click`）：Finder/表格多选、后台新标签打开链接、展开 macOS 隐藏菜单项；
     - `middle_click`：浏览器后台新标签页打开链接，不破坏当前列表上下文。
5. **缺少「清空并替换输入」语义与长按按键（`hold_key` / 修饰键拖拽）**
   - **痛点**：改写已有内容的输入框时，如果模型忘了先输出 `select_all`，就会把新文本直接拼在旧文本后面；此外在白板/设计工具中缺少 `shift+drag`（画正圆/水平直线）和 `hold_key`（按住方向键/空格拖画布）。
6. **流式 DSL 与 JSON Tool Schema 存在能力断层**
   - **痛点**：`StreamedPlanner`（主路径）与 `DeepSeekClient`（结构化兜底路径）各自手写指令解析、提示词和参数校验，导致像 `scroll` 坐标参数这类能力在 JSON Schema 里支持、但主路径流式 DSL 却没接通。

---

## 三、分优先级优化方案（Roadmap）

### P0：高频刚需补齐（建议优先落地，改动小、收益立竿见影）

1. **新增 `hover` 指令**
   - 流式 DSL：`hover #编号` / `hover x y 名称`
   - 执行逻辑：发送 `.mouseMoved`（同步更新 `TakeoverMonitor` 抑制点，不触发点击水波纹），停留 `140ms` 后强制拉取一帧（`forceNextFrame()`），让模型看到悬停后浮现的菜单或按钮。
2. **升级 `scroll` 为支持定点滚动（`scroll_at`）**
   - 流式 DSL 向后兼容：`scroll down 5`（默认窗口中心），新增 `scroll down 5 #编号` 与 `scroll down 5 x y`（移动到指定控件或归一化坐标后滚轮）。
   - 同时支持更大滚距微调，并将坐标解析接入 `StreamedPlanner` 和 `LoopGuard` 指纹。
3. **新增 `triple_click`、`middle_click` 与修饰键点击**
   - 流式 DSL：`triple_click #编号 / x y`、`middle_click #编号 / x y`、`click #编号 cmd`（或 `mod_click cmd #编号` / `mod_click shift x y 名称`）。
   - 执行层：在 `InputController.postMouseClick` 扩展 `button: .center`、`clicks: 3` 和可选 `modifiers: CGEventFlags`（点击期间附加 `maskCommand / maskShift / maskAlternate`）。
4. **新增 `replace`（清空并输入）语义**
   - 流式 DSL：`replace #编号 新文本`（以及 `DeepSeekClient` 的 `clear_before_typing: true`）。
   - 执行层：点击聚焦 → `Cmd+A` → `Delete` → `pasteText`，彻底杜绝旧文本拼接污染。

### P1：准确率与专业场景跃升

5. **引入 `zoom x1 y1 x2 y2`（局部无损放大观察）**
   - 借鉴 Claude `computer_20251124`：利用 `ScreenCaptureKit` 内存中已有的原分辨率 `CGImage`，按模型请求的归一化矩形裁剪出高分辨率局部图（附带映射回整屏的 0~1000 坐标标尺），在下一轮送给模型做精确定位，不额外消耗截图等待时间。
   - 专门解决 2K/4K 大屏密集表格、小图标、网页弹窗里的误点问题。
6. **增强拖拽与按键持续能力：`drag` 修饰键 + `hold_key`**
   - 允许 `drag` 携带修饰键（如 `shift` 画正圆/水平线、`opt` 复制拖动）。
   - 新增 `hold_key <key> <ms>`（限制 100~1500ms），支持按住空格拖画布、按住方向键微调等场景。
7. **统一 `drag` 与 `draw_path` 表达，消除两条规划路径断层**
   - 内部将 `drag` 视为 2 点 `path` 的特例（与 OpenAI `drag(path[])` 对齐），确保流式 DSL 与 JSON Schema 100% 能力对称。

### P2：长期架构升级

8. **指令单一真源（Unified Action Registry）**
   - 将动作定义、参数范围校验、流式 DSL 语法、JSON Tool Schema 生成、`LoopGuard` 量化指纹与 `InputController` 分发收敛到统一的描述结构，后续新增动作只需改一处，避免再次出现能力漂移。
9. **轻量化只读辅助通道（Read-Only Context Tools）**
   - 在不破坏桌面交互主线的前提下，评估增加安全的只读辅助原语（如读取当前剪贴板文本 `read_clipboard`，配合 `copy` 后直接拿结果，减少不必要的视觉 OCR 误差）。

---

## 四、推荐落地顺序

建议先做 **P0 打包升级（`hover` + 定点 `scroll_at` + `triple_click / middle_click / modifier_click` + `replace`）**，可直接覆盖 90% 以上的日常桌面与 Web 交互缺口；随后推进 **P1 的 `zoom` 局部高清放大** 进一步拉高多屏与高分屏定位准确率。
