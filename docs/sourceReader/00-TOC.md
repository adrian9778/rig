# Rig 项目文档库索引

本目录为 **Rig** 项目的源码级技术文档库，旨在帮助开发者深入理解项目架构与核心组件，并可基于此文档进行代码复现或重构。

> 同步基线：workspace 版本 **0.46.0**（2026-11 核对，main 领先 0.46.0 tag 的提交均已纳入）。
> 相对 0.44 基线的主要变化：
> - **模型契约重写**：`CompletionModel`/`EmbeddingModel` 等 provider trait 删除（0.45）。模型是一个 **`Model<W, T>`** 值（`Wire` + `Transport`，由 `Operation` 关联类型参数化），`DynModel<Op>` 擦除到操作；内置 provider 是「配置 + wire 构造器」，不再是 trait 实现。
> - **bus 删除**：`rig::bus` / `Bus::channel` 没了，dispatch 走 rig-agent 的 `Handlers` 内联表；rig-ecs 侧把每个效果做成 Bevy 实体，走 `AgentPass` 的 `Stage` 集。
> - **`PortableTool` 删除**：统一为上下文版 `Tool`（`call` 取 `&mut ToolContext`）。`EffectKind` 六家族：Completion/ToolCall/Embed/Rerank/Retrieve/Custom。
> - **启动器独立成 crate**：`rig` 命令是 `crates/rig-cli`（bin 名 `rig`），根 crate 只剩 lib 门面（`src/lib.rs`）。工作区 33 crates，插件 9 个（rig-basics/rig-inspect/rig-steel/rig-tui/rig-fold/rig-acp/rig-claude-cloak/rig-mcp-client/rig-traffic），`corpus/*` 17 个 publish=false 测试插件包。
> - **插件启停用 `$RIG_HOME/settings.toml` 的 `[plugins]` 表**（`rig plugin enable/disable/list/new/check`）；0.46.0 版的 `plugins.toml`/`defaults.json` 已不读（launcher 警告一次）；`rig update` 重装 launcher 并 `/update` 重启会话。
> - 0.46 其它：`RateLimits::from_headers`、`FileTokenStore`、output limit 成为 catalog 事实（`ModelSpec::output_limit`）、reasoning setting 统一按文本读写、streamed run 新报告 `ToolExecutionStarted`/`ToolResultItem`、新增 `rig-markdown`、Rust 1.97.1、Bevy `=0.20.1`。所有类型签名与文件路径均与当前代码逐条核对。

---

## 📁 路径结构概览

```bash
docs/sourceReader/
├── 00-TOC.md                    # 本文件
├── 01-架构总览.md               # 工作区拓扑、核心抽象（Model<W,T>）、一次请求的完整旅程
├── 02-核心模块与类关系.md         # rig-core / rig-agent / rig-ecs 的模块地图与类型关系
├── 03-API与接口设计.md           # 客户端、模型、Agent、工具、向量库的对外 API
├── 04-配置与数据流.md             # 配置体系（AgentConfig、feature 矩阵）与运行时数据流
├── 05-Provider 体系说明.md        # 配置 + wire 构造器、27 个内置 provider 模块、新增 Provider 指南
├── 06-VectorStore 系统.md         # 向量库 trait、InsertDocuments、12 个伴侣 crate、记忆策略
├── 07-Agent 与钩子系统.md         # AgentHook 全事件、动作语义、HookStack 规则、rig-ecs（AgentPass/Stage）
├── 08-错误与异常处理.md           # ErrorReport 线错误模型、ProviderError 统一枚举、可重试语义
└── 09-构建与运行说明.md           # 工具链、测试布局、cassette、xtask 验证、rig 编码 Agent 构建运行
```

> 编码 Agent 侧（crates/rig-cli 启动器、rig-harness / rig-tools / plugins / corpus）已并入 01、02、09 篇：01 篇「编码 Agent 一侧」章节介绍整体拓扑与依赖，09 篇「rig 编码 Agent 的构建与运行」大节详解 `rig` 命令、settings.toml 的 [plugins] 表与 $RIG_HOME 布局；更细的模块级拆解（Bevy 插件清单、tools 足迹模型、launcher 协议）见 docs/agent.md 与 crates/rig-harness/PLUGINS.md，本目录索引中未单列独立篇章。

---

## 📘 各篇章说明

### 🧠 01-架构总览.md
> **目的**：介绍工作区的 crate 拓扑（facade `rig`、无传输依赖的 `rig-core`、经典运行时 `rig-agent`、Bevy World 运行时 `rig-ecs`、编码 Agent 的 rig-cli / rig-harness / rig-tools / plugins），以及贯穿其中的模型契约与 effect 协议。
>
> **内容包括**：
> - 工作区 crate 依赖图与职责表（33 crates、9 插件、17 corpus）
> - 核心抽象（Model<W,T>、DynModel、VectorStoreIndex、上下文版 Tool、Handlers 表、EffectKind 六家族）
> - 经典运行时与 rig-ecs 两个运行时、一次带工具的多轮请求的完整旅程
> - 编码 Agent 一侧（rig-cli / rig-harness / rig-tools / plugins）整体拓扑

### 🔗 02-核心模块与类关系.md
> **目的**：从模块角度梳理模型即值契约 `Model<W,T>`（Operation/Wire/Transport）、effect 协议与 handler 表（bus 的替代）、Agent/AgentRunner/AgentRun 状态机，以及 rig-ecs / rig-harness / rig-tools 的顶层模块。
>
> **内容包括**：
> - rig-core 与 rig-agent 的模块地图（真实路径）
> - 模型即值：Operation / Wire / Transport / Model
> - effect 协议与 handler 表（bus 的替代）、sans-IO 运行状态机
> - rig-ecs 一图速览、rig-harness / rig-tools 顶层模块、Mermaid 依赖图

### ⚙️ 03-API与接口设计.md
> **目的**：展示对外 API 的真实签名与用法：客户端构造、completion/embedding 调用、Agent 的 run/stream/run_channel/chat/resume、提取器、工具定义。
>
> **内容包括**：
> - 各 API 的真实代码签名（文件:行号可定位）
> - 客户端构造（provider 配置 + wire 构造器）、补全请求与调用
> - Agent 构造与运行、`#[rig_tool]` 宏与上下文工具
> - 向量检索、多轮流式事件（MultiTurnStreamItem / RunEvents）

### 🧭 04-配置与数据流.md
> **目的**：解释配置项来源（builder → 共享 AgentConfig → runner 副本）、RequestPatch 合并语义、feature 门控矩阵。
>
> **内容包括**：
> - 配置流转图（builder → 共享 AgentConfig → runner 副本）
> - AgentRunner 一次 run 的逐步数据流、RequestPatch 每轮合并
> - facade feature 矩阵、0.46 配置范畴新增、环境变量一览

### 🌐 05-Provider 体系说明.md
> **目的**：详解 0.46 的 provider 编写模型——「配置 + wire 构造器」产出 `Model<W, T>` 值（旧的 `Provider` 值类型 + `Has*` 能力 trait 家族已删除）、内置 provider 名录、共享适配层与 registry/catalog 连接层。
>
> **内容包括**：
> - 编写模型：配置 + wire 构造器 + `Model<W, T>`
> - 内置 Provider 名录（27 个 provider 模块 + internal + registry）、共享适配层 `providers/internal/`
> - 请求/响应转换与错误保留、registry 与 catalog
> - 新增 Provider 的步骤清单与环境变量约定

### 🧠 06-VectorStore 系统.md
> **目的**：描述向量库 trait（VectorStoreIndex / InsertDocuments / VectorSearchRequest）、内存实现与 LSH、各伴侣 crate 与 rig-memory 记忆/会话存储。
>
> **内容包括**：
> - 接口定义（当前签名）、请求与过滤、内存实现（InMemoryVectorStore / LSHIndex）
> - 伴侣 crate 名录（12 个后端全部实现 InsertDocuments）
> - 嵌入能力（`Model<W,T>` / DynModel<Embedding>，EmbeddingModel trait 已删）
> - Agent 侧接入（dynamic_context）、记忆与会话（rig-memory，不再是效果）

### 🧩 07-Agent 与钩子系统.md
> **目的**：完整解析 AgentHook 的每个生命周期事件、动作枚举与组合语义；并介绍 rig-ecs 这一"运行即图"的替代运行时（0.46 完全重写：`AgentPlugin` + `SessionLogPlugin`，`AgentPass`/`Stage`）。
>
> **内容包括**：
> - 事件 × 动作对照表（on_run_start/on_model_select/on_dispatch/…）
> - 补丁合并与短路规则（`HookContext` 持 `Handlers` 表，不再持 `Dispatcher`）
> - rig-ecs：效果即实体、`AgentPass`/`Stage`、session_log 持久化屏障

### 🛑 08-错误与异常处理.md
> **目的**：梳理线错误模型 `ErrorReport`/`ErrorKind`、域错误枚举（0.46 收敛为统一 `ProviderError`，辅以 VectorStoreError、ToolExecutionError、PromptError）、可重试判定与错误保留 retry class（从产生地）。
>
> **内容包括**：
> - 线错误模型与状态码→可重试表（`retryable_status` 在 rig-http 重导出）
> - 域错误枚举（0.46 现状）、`RateLimits`/`retry_after`/`is_context_overflow`
> - 转换链、run 内错误处理流、用户侧模式匹配

### 🏗️ 09-构建与运行说明.md
> **目的**：帮助开发者正确编译、测试和验证项目（Rust 1.97.1 工具链、nextest、cassette、xtask），并构建/运行 rig 编码 Agent（`rig` 启动器、settings.toml 的 [plugins] 表、$RIG_HOME 布局）。
>
> **内容包括**：
> - 环境准备、工作区结构、构建与检查、测试组织与规则
> - cassette 录制/回放（provider cassette 走 `-p rig-cassette`）、`cargo xtask verify`
> - rig 编码 Agent 的构建与运行（rig-cli 子命令、$RIG_HOME 布局、从 checkout 运行）
> - 发布与变更文档规则、重要路径速查