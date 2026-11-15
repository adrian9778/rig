# 07-Agent 与钩子系统

> 同步基线：workspace 版本 **0.46.0**（2026-11 核对）。
>
> 相对 0.44 基线的主要变化（口径与 01/02 篇一致）：
> - **bus 已删除**：`rig::bus` / `Bus::channel` 没了。dispatch 走 rig-agent 的 `Handlers` 内联表（`crates/rig-agent/src/handlers.rs`），在调用方自己的 future/stream 里内联执行；rig-ecs 侧则把每个效果做成 Bevy 实体，走 `AgentPass` schedule 的 `Stage` 集。
> - **`EffectKind::Memory` 家族已删**（0.45）：记忆持久化是 rig-memory store 的普通操作，hook 的 `observes` 默认不再涉及 Memory。
> - **`HookContext` 不再持 `Dispatcher`**，改持 `Handlers` 表（`bind/model/tool/index` 绑定类型化句柄）。
> - **rig-ecs 完全重写**：旧的 `run_to_quiescence` / `policy::fold_request` / `Bus::with_policy` / `scene` / `replay::stamp_run` 全删。0.46 的 kernel 是 `AgentPlugin` + `SessionLogPlugin`（`AgentPass`/`Stage`），效果即实体、运行即图，持久化是 rig-memory `session_log`（commit b11d45eae "the kernel owns the last save and the persistence barrier"）。

Agent 是 Rig 的工作单元：围绕模型与工具集执行多轮任务。钩子（`AgentHook`）是 per-run 的生命周期观察者与转向器。本篇给出**全部**事件、动作、组合语义，以及 rig-ecs 这一替代运行时。

---

## 🧠 架构分层回顾

- `Agent`（构造面，`agent/completion.rs`）→ `AgentRunner`（hook 感知驱动器，`agent/runner.rs`）→ `AgentRun`（sans-IO 状态机，`run/mod.rs`）→ dispatch 经 `Handlers` 内联表（`handlers.rs`）。
- `run` 与 `stream` 共享同一驱动核心 `drive_agent`（`agent/engine.rs:152`），**事件在两个面上行为完全一致**；`run_channel` 把 run 拆成 future + `RunEvents`（`agent/streaming.rs`）。
- 钩子在 `agent/hook.rs`：`AgentHook`（+967）、`HookContext`（+140）、`HookStack`（+1259）。

---

## 🔗 AgentHook：每个事件一个方法（`agent/hook.rs:967`）

```rust
pub trait AgentHook: WasmCompatSend + WasmCompatSync {
    fn name(&self) -> Option<String> { None }   // 依赖携带状态决策的 hook 必须命名（重放身份）
    // —— 运行边界 ——
    fn on_run_start(&self, ctx, event: RunStart<'_>) -> Future<RunStartAction>;       // +980
    fn on_run_settled(&self, ctx, event: RunSettled<'_>) -> Future<()>;               // +991  观察 only
    // —— 模型边界 ——
    fn on_model_select(&self, ctx, event: ModelSelection<'_>) -> ModelSelectionAction; // +1010  同步、非阻塞
    fn on_completion_call(&self, ctx, event: CompletionCallEvent<'_>) -> Future<CompletionCallAction>; // +1022
    fn on_model_turn_finished(&self, ctx, event: ModelTurnFinished<'_>) -> Future<ModelTurnAction>;    // +1034
    // —— 无效调用 ——
    fn on_invalid_tool_call(&self, ctx, event: &InvalidToolCallContext) -> Future<Option<InvalidToolCallAction>>; // +1057
    // —— 增量（观察 only）——
    fn on_text_delta / on_reasoning_delta / on_tool_call_delta -> Future<ObservationAction>; // +1068/+1081/+1095
    // —— 派发边界 ——
    fn on_dispatch(&self, ctx, event: DispatchEvent<'_>) -> Future<DispatchAction>;   // +1114
    fn on_outcome(&self, ctx, event: OutcomeEvent<'_>) -> Future<OutcomeAction>;      // +1133
    // —— 观察开关 ——
    fn observes(&self, kind: StepEventKind) -> bool;                                  // +1145
}
```

### `HookContext`（hook.rs:140）

run 作用域：`handlers: Handlers`（run 的派发表，hook 经 `bind/model/tool/index` 绑定类型化句柄）、`run_id`、`turn`（AtomicUsize）、`is_streaming`、`agent_name`、共享 `Scratchpad`（hook 间读写）、`salvaged_patches`（被 Deny 拦下时抢救的补丁，嵌套栈也保得住）、`output_tool`（Tool 输出模式下派发补丁必须保住的参数）、`entries` 与 `pending_entries`（本 run 可见/待冲刷的 `Aside`）。`Scratchpad`（hook.rs:62）是 `HashMap<TypeId, Box<dyn Any>>` 的共享存储，克隆共享进程内状态，**不随 run 序列化、fork 时不回放**。

### 事件 × 动作对照表

| 事件 | 动作枚举 | 变体 | 组合语义 |
|---|---|---|---|
| `on_run_start` | `RunStartAction`（+498） | `Continue` / `Rewrite(Message)` / `Stop(String)` | 改写按注册序链式传递；第一个 Stop 终止，**在任何 provider 调用前** |
| `on_model_select` | `ModelSelectionAction`（+887） | `Continue` / `Select(ModelRef)` / `Stop(String)` | **completion-call hooks 全部 proceed 后才运行**（收到合并后的 patch）；最后的选择生效；同步非阻塞；in-flight 尝试不换绑；Stop 不推进 `previous_model` |
| `on_completion_call` | `CompletionCallAction`（+919） | `Continue` / `Patch(RequestPatch)` / `Stop(String)` | **补丁按注册序合并**（见下）；**先于** `on_model_select` 运行；停止短路、抑制 model selection |
| `on_model_turn_finished` | `ModelTurnAction`（+416） | `Continue` / `Retry(Repeat\|Feedback)` / `Stop(String)` | Retry 仅对无工具轮合法、消耗总预算；第一个非 Continue 短路剩余 hook |
| `on_invalid_tool_call` | `Option<InvalidToolCallAction>` | `Fail` / `Retry{feedback}` / `Repair{tool_name}` / `Skip{reason}` / `Stop{reason}` | 返回 None 交给后面的 hook；全 None = 走 `UnhandledInvalidToolCall` 策略 |
| `on_text_delta` / `on_reasoning_delta` / `on_tool_call_delta` | `ObservationAction`（+947） | `Continue` / `Stop(String)` | 观察；流式增量在轮被接受前是暂定的 |
| `on_dispatch` | `DispatchAction`（+616） | `Proceed` / `Patch(EffectKind)` / `Deny(ErrorReport)` | 每个效果都过这里；Patch 必须保家族（`validate_dispatch_patch`，+669）；工具调用只可改参数、不可改名；Completion 必须保工具选择/工具名/raw tools/schema；Deny 时补丁存入 `salvaged_patches`；`skip`/`stop` 是 Deny 的便捷构造（Cancelled 取消 run） |
| `on_outcome` | `OutcomeAction`（+799） | `Proceed` / `Replace(Result<Answered, ErrorReport>)` | 后一个 hook 看到前一个 Replace 后的值；`stop()`=Cancelled 替换短路嵌套栈；`rewrite_tool_output`/`rewrite_tool_result` 改写工具结果文本 |
| `on_run_settled` | `()` | — | 观察 only：结局已定；run 的错误**先**过这里再到达消费者；此处的 entry 追加不转入 finished run |

### `RequestPatch` 合并规则（`run/patch.rs:29`）

| 字段 | 合并 |
|---|---|
| `extra_context: Vec<Document>` | **追加** |
| `additional_params: Value` | **浅合并**（两者皆为 JSON 对象时顶层键覆盖；否则后写者替换） |
| `active_tools: Option<Vec<String>>` | **交集**（收窄） |
| `preamble` / `temperature` / `max_tokens` / `tool_choice` / `history` | **后写者赢** + `tracing::warn!` |

补丁**只对当轮生效，不粘滞**；`is_empty()` 判定后不发空补丁。

### `observes` 门（hook.rs:1145）

默认对 `CompletionDispatch`/`ToolDispatch` 可见（可转向），对 `EmbedDispatch`/`RerankDispatch`/`RetrieveDispatch`/`CustomDispatch` **不可见**（observe-only，需 opt-in）。对 `CompletionDispatch`/`ToolDispatch` 返回 false 是**硬门**——该 hook 对这些派发不再被调用（也不能再 Deny/Patch）。只想去掉增量噪音的覆写应只对 delta 类返回 false。`StepEventKind`（hook.rs:548）无 Memory 变体（0.45 已删）。

### 注册顺序

`HookStack`（hook.rs:1259）按注册序组合；组合语义随事件而异：**链式**（`on_run_start`/`on_model_select`/`on_completion_call`/`on_dispatch`/`on_outcome`）与**短路**（`on_model_turn_finished`/三个 delta 用 `first_non_continue`，+1355）。`.add_hook(h)`（builder.rs:453）或 runner 上 `.add_hook(h)`（runner.rs:137）；嵌套 `HookStack` 展平名字，`names()` 是 effect 日志 header 里"程序"的一部分（`name()` 或类型名去模块路径，`short_type_name` +1277）。

### 单轮模型边界时序（completion-call → model-select → turn-finished）

一次 `CallModel` 步骤里 hook 的解析顺序（`hook.rs:312` `CompletionCallEvent` 文档、`HookStack` +1433/+1407/+1457）：

```mermaid
sequenceDiagram
    participant Runner as AgentRunner<br/>(drive_agent)
    participant H1 as hook₁
    participant H2 as hook₂
    participant Sel as on_model_select 栈
    participant Prep as request 准备

    Runner->>H1: on_completion_call (CompletionCallEvent)
    H1-->>Runner: Patch(RequestPatch A)
    Runner->>H2: on_completion_call
    H2-->>Runner: Patch(RequestPatch B)
    Runner-->>Runner: merge A ⊕ B（注册序）
    alt 任一 hook Stop
        Runner-->>Runner: 短路，终止 run（不推进 previous_model）
    else 全部 proceed
        Runner->>Sel: on_model_select (收到合并 patch)
        Sel-->>Runner: Select/Continue（最后的选择赢）
        Runner->>Prep: 按选中模型能力准备请求 → 派发
    end
```

---

## 🧩 现实示例（`examples/`）

- `agent_with_retry_hook`：`on_model_turn_finished` 返回 `retry_with_feedback`。
- `request_hook`：`on_completion_call` 注入 RequestPatch。
- `agent_with_approval_policy` / `agent_with_durable_approval`：`on_dispatch` Deny + 外部审批（`agent_with_human_in_the_loop` 同族）。
- `agent_run_stepping`：直接逐步驱动 `AgentRun`。

---

## 🧪 测试

`test_utils`（门面 feature `test-utils`）提供构造 agent 的假设施；hook 语义本身由 `agent/hook/tests.rs`、`agent/engine/tests.rs` 与 loom 模型检查（`--cfg rig_loom` 选 `sync.rs` 的模型 shim）钉住。**每个 hook 语义必须在 stream 与 run 两个面上一致**——CI 断言。

---

## 🧬 rig-ecs：运行即图（替代运行时）

`crates/rig-ecs/`（Bevy `=0.20.1` kernel，依赖 `bevy_app`/`bevy_ecs`/`bevy_time`/`bevy_tasks`/`bevy_reflect`/`bevy_log` 等 + rig-core + rig-memory）。**不依赖 rig-agent**，直接消费 rig-core 的 effect/serve 契约；同时是编码 Agent 的 kernel（rig-harness 在其上，`plugins/rig-*` 只基于 rig-harness 公开 API）。

### 插件与运行循环（`lib.rs`）

- **`AgentPlugin`**（lib.rs:175）：kernel 主体。加 Bevy `TimePlugin`（若缺）、把 `First`/`PreUpdate`/`Last`/`Persist` 设为单线程；在 `StartupSystems::{FirstAgent, Reconcile}`（+137）spawn 首个 agent / 恢复半途工作；退出时 `StopTurnsOnExit`（+128）停运行中的轮次。
- **`SessionLogPlugin`**（session_log.rs:394）：把 `Persist` 里 `WriteLogs` 集（lib.rs:163）接到 `SessionStore`。**内核拥有最后一次保存**（commit b11d45eae）：它在每个插件的 `Last` 之后的**自己的 `Persist` 调度**里写本帧改的日志，所以 `Last`/退出帧里的改动无需排序行即被保存——这就是"persistence barrier"。
- **循环**：`AgentPass` 调度（stage.rs:87）跑 `Stage` 集（stage.rs:107）直到 `AgentLoop`（+101）判定无变化；`BetweenStages`（+94）在两个 Stage 之间、pass 结束及 AgentLoop 之后跑。
- **`Stage` 顺序**：`Arrive → Review → Commit → Admit → Prepare → Gate → Start`（stage.rs:141）。相位集 `PrepareSystems`（+156：Input/Compose/Edit/Adapt/AdaptOutermost/Fit）、`ReviewSystems`（+184：Edit/Act）、`GateSystems`（+199：FromRecord/…/After/Fallback）。

### 效果即实体（`stage.rs` / `effects.rs`）

- 每个效果是 Bevy 实体：`EffectRequest`（stage.rs:298）+ 就绪 `Outcome`（+340）；`Decision`（+403，第一个决定赢）是 Gate 槽；`HoldOf`（+473）保持某效果在原地。
- **单一派发路径**：`Effects` 资源（effects.rs:35）记录 in-flight 效果，派发到 Bevy 任务池；落定写 `EffectRecorded`（stage.rs）。流式模型调用记录为结束时的响应，重放前在 Gate 回答、不再重发流。
- 转向槽：`Prepare` 相位（插件编辑请求）、`Review` 相位（插件就地编辑 `Outcome`）、`Gate` 相位（插件 `Decision`/`HoldOf`）。
- 时间即 Bevy 的：重试的模型调用等在延迟命令上，插件动画/轮询跑在 `on_real_timer`。

### 运行即图（`agent.rs` / `turn.rs`）

| 概念 | 载体 |
|---|---|
| Agent | 实体 + `Agent`（agent.rs:58，`#[require]` AgentId/Conversation/ReasoningSetting/LastUsage/SystemPrompt/ToolAccess）+ `CacheKey`/`SpawnedBy` 等组件 |
| 会话 | `Conversation`（agent.rs:205，rig-core conversation 值，agent 的组件；变更入 `session_log`） |
| Turn | `Turn`（agent.rs:500）+ `TurnOf`（+491）+ `ActiveTurn`（+525）+ `CallOf`（+539）；`StopTurn`（+704）、`Stop`（+891）、`Notice`（+808） |
| 工具 | `ToolAccess`（+304）；`tools.rs` 的 `ToolRequest`/`CallHandler`/`Footprint` |

**fold 不单独存在**：请求由 `turn.rs` 的 `build_requests` 等系统在 `Stage::Admit`/`Prepare` 构造并适配（`Adapted`/`ModelRequest`）。转向即写组件（`Decision`/`HoldOf`/`Outcome`），与 rig-agent 的 hook 语义对应。

### 持久化与恢复（`session_log.rs` / `restore.rs`）

- 每个 agent 一条日志（rig-memory `Writer`，名是其 `AgentId`），资源进 `SESSION` 日志；只追加，`restore` 启动时读回。
- `SessionStore`（session_log.rs:184）持 `Arc<dyn Store>`；`SessionLog`（+197）管 outbox 与 flush；`SessionRestored`（+228）记录读回时的修复（`repairs`）。
- `ReflectSaved`（+60）声明一个组件/资源随会话保存（`#[reflect(Component, Saved)]`）；`Reset`（+70）/`Never`（+76）控制 fork 时取值；`SavedKeys`（restore.rs）给类型路径自定义日志 key。
- 保存时机（session_log.rs 头部）：每 pass 的 Stage 之间、帧尾、可能改状态的工具**启动前**、turn 停止时——覆盖所有 `Footprint` 声明可改东西的效果（不止工具调用）。
- 恢复（`restore.rs`）：`Restored`（+346）spawn 半途工作，`StartupSystems::Reconcile` 启动它们的轮次；拒绝读不完整的会话。

### 最小用法（`lib.rs` 头部文档示例，约 6 行）

```rust
let mut app = App::new();
app.insert_resource(SessionStore::new(MemoryStore::default()))
    .add_plugins((AgentPlugin, SessionLogPlugin));
```

### 跨运行时对齐（`crates/rig-ecs/tests/` + `tests/ecs_parity/`）

逐 provider wire 比较经典（rig-agent，`drive_agent` 手工步进）与 ECS 两套运行时：OpenAI Chat / Responses / Anthropic / Gemini / DeepSeek / Doubleword / Venice / OpenRouter / xAI 等。0.46 新增 `interpreters_agree`（rig-cassette）逐 wire 对齐两个解释器；native 身份期望钉在 `test-support/rig-test-support/src/ecs_goldens/identities.json`。

---

## 🧩 总结

- 钩子是**每事件一方法**的编译期完备面：不支持的组合直接编不过。
- 派发边界是唯一干预点：完成调用可打补丁、模型可选、工具调用可拒/改参、结果可替换；嵌入/重排/检索/自定义内部家族要 opt-in。
- 流式与非流式共享 `drive_agent` 语义；`RunSettled` 保证 run 错误先被观察再交给消费者；0.46 流面新增 `ToolExecutionStarted`/`ToolResultItem`/`ToolExecutionCommitted` 三报告。
- rig-ecs 把同一套 effect 协议搬进 Bevy World：干预=写组件（`Decision`/`HoldOf`/`Outcome`），持久化=内核所有 `Persist` barrier 的 `session_log`，恢复=启动 `Reconcile` 重连半途工作。