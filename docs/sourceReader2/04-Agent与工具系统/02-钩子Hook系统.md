# 04-02 · Hook 系统：13 个生命周期、每事件独立动作、合并与门控

> 同步基线：workspace 0.46.0（2026-11 核对）。
>
> Hook 是"每 run 一次装配、每事件被回调"的观察者/转向器。它的设计约束是：**每个事件返回自己的动作枚举**（不支持的组合在编译期被拒绝）、**流式与非流式行为完全一致**、**效果派发是唯一硬边界**。主文件：`crates/rig-agent/src/agent/hook.rs`（1543 行）。
>
> 相对旧基线（约 0.42）的主要变化（口径与 00/01 篇及姊妹库 `docs/sourceReader/07-Agent与钩子系统.md` 一致）：
> - **bus 已删除**：dispatch 不再上 `Bus::channel`，改走 rig-agent 的 `Handlers` 内联表（`crates/rig-agent/src/handlers.rs:133`），在调用方自己的 future/stream 里内联执行。
> - **`EffectKind::Memory` 家族已删**（0.45）：记忆持久化是 rig-memory store 的普通操作；`StepEventKind` 不再有 Memory 变体，hook 的 `observes` 默认不再涉及 Memory。
> - **`HookContext` 不再持 `Dispatcher`**，改持 `Handlers` 表（`bind/model/tool/index` 绑定类型化句柄）。
> - **rig-ecs 完全重写**：0.46 的 kernel 是 `AgentPlugin` + `SessionLogPlugin`（`AgentPass`/`Stage`），效果即 Bevy 实体、运行即图，持久化是 rig-memory `session_log`（内核拥有最后一次保存，commit b11d45eae）。

## 1. 定位

```mermaid
flowchart LR
    subgraph Stack[HookStack 按注册序]
        H1[观测 hook 先注册] --> H2[转向 hook]
    end
    subgraph Events["事件（每类一个 Action 枚举）"]
        RS[RunStart → RunStartAction]
        MS[ModelSelect → ModelSelectionAction]
        CC[CompletionCall → CompletionCallAction]
        TD[Text/Reasoning/ToolCall delta → ObservationAction]
        MTF[ModelTurnFinished → ModelTurnAction]
        ITC[InvalidToolCall → Option&lt;InvalidToolCallAction&gt;]
        DP[Dispatch → DispatchAction]
        OC[Outcome → OutcomeAction]
        SET[RunSettled → ()]
    end
    Stack --> Events
```

钩子在 `agent/hook.rs`：`AgentHook`（+967）、`HookContext`（+140）、`HookStack`（+1259）、`Scratchpad`（+62）。补全动作/补丁在 `run/patch.rs`（`RequestPatch` :29）、`run/policy.rs`（`InvalidToolCallAction` :320）。

## 2. Why：动作按事件分裂

一个补丁能改请求，但不能"批准工具"；一个拒绝只能发生在派发边界。若所有 hook 方法都返回同一个 `HookResult { patch, stop, deny, retry }`，非法组合只能运行时报错。当前设计让"补全调用不能 deny、delta 不能 patch、模型选择必须同步"全部由类型系统表达——**不支持的组合直接编不过**。

## 3. What：AgentHook trait 全貌（`agent/hook.rs:967`）

`AgentHook: WasmCompatSend + WasmCompatSync`，默认实现全为 no-op，只需覆写关心的事件：

```rust
pub trait AgentHook: WasmCompatSend + WasmCompatSync {
    fn name(&self) -> Option<String> { None }   // 携带状态决策的 hook 必须命名（重放身份）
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

### HookContext（hook.rs:140）

run 作用域：`handlers: Handlers`（run 的派发表，hook 经 `bind/model/tool/index` 绑定类型化句柄，派发经 handlers 内联执行且不重入 hook）、`run_id`、`turn`（AtomicUsize，当前一次 model-call 索引）、`is_streaming`、`agent_name`、共享 `Scratchpad`、`salvaged_patches`（被 `Deny` 拦下时抢救的补丁，按 effect id 存，嵌套栈记录进同一槽因此任何深度都保得住）、`output_tool`（Tool 输出模式下派发补丁必须保住的参数）、`entries` 与 `pending_entries`（本 run 可见/待冲刷的 `Aside`）。

`Scratchpad`（hook.rs:62）是 `HashMap<TypeId, Box<dyn Any>>` 的共享存储，`insert/get/contains/remove/update`（update 采用"锁外更新、last-writer-wins"），克隆共享进程内状态，**不随 run 序列化、fork 时不回放**。

### 事件 × 动作对照表

| 事件 | 动作枚举（文件:行） | 变体 | 组合语义 |
|---|---|---|---|
| `on_run_start` | `RunStartAction`（hook.rs:498） | `Continue` / `Rewrite(Message)` / `Stop(String)` | 改写按注册序链式传递；第一个 Stop 终止，**在任何 provider 调用前** |
| `on_model_select` | `ModelSelectionAction`（hook.rs:887） | `Continue` / `Select(ModelRef)` / `Stop(String)` | **completion-call hooks 全部 proceed 后才运行**（收到合并后的 patch）；最后的选择生效；同步非阻塞；in-flight 尝试不换绑；Stop 不推进 `previous_model` |
| `on_completion_call` | `CompletionCallAction`（hook.rs:919） | `Continue` / `Patch(RequestPatch)` / `Stop(String)` | **补丁按注册序合并**（见下）；**先于** `on_model_select` 运行；停止短路、抑制 model selection |
| `on_model_turn_finished` | `ModelTurnAction`（hook.rs:416） | `Continue` / `Retry(RetryRequest)` / `Stop(String)` | Retry 仅对无工具轮合法、消耗总预算；第一个非 Continue 短路剩余 hook |
| `on_invalid_tool_call` | `Option<InvalidToolCallAction>`（run/policy.rs:320） | `Fail` / `Retry{feedback}` / `Repair{tool_name}` / `Skip{reason}` / `Stop{reason}` | 返回 None 交给后面的 hook；全 None = 走 `UnhandledInvalidToolCall` 策略 |
| `on_text_delta` / `on_reasoning_delta` / `on_tool_call_delta` | `ObservationAction`（hook.rs:947） | `Continue` / `Stop(String)` | 观察；流式增量在轮被接受前是暂定的 |
| `on_dispatch` | `DispatchAction`（hook.rs:616） | `Proceed` / `Patch(EffectKind)` / `Deny(ErrorReport)` | 每个效果都过这里；Patch 必须保家族（`validate_dispatch_patch` :669）；工具调用只可改参数、不可改名；Completion 必须保工具选择/工具名/raw tools/tool_choice/output schema；Deny 时补丁存入 `salvaged_patches`；Cancelled report 取消 run，其它成为模型看到的"已跳过"结果 |
| `on_outcome` | `OutcomeAction`（hook.rs:799） | `Proceed` / `Replace(Result<Answered, ErrorReport>)` | 后一个 hook 看到前一个 Replace 后的值；`stop()`=Cancelled 替换短路嵌套栈；`rewrite_tool_output`/`rewrite_tool_result` 改写工具结果文本 |
| `on_run_settled` | `()` | — | 观察 only：结局已定；run 的错误**先**过这里再到达消费者；此处的 entry 追加不转入 finished run |
| `observes(kind)` | `bool` | — | 兴趣门控（见 §5） |

### RequestPatch 合并规则（`run/patch.rs:29`）

| 字段 | 合并 |
|---|---|
| `extra_context: Vec<Document>` | **追加** |
| `additional_params: Value` | **浅合并**（两者皆为 JSON 对象时顶层键覆盖；否则后写者替换） |
| `active_tools: Option<Vec<String>>` | **交集**（收窄） |
| `preamble` / `temperature` / `max_tokens` / `tool_choice` / `history` | **后写者赢** + `tracing::warn!`（`merge_last_wins`） |

补丁**只对当轮生效，不粘滞**；`is_empty()` 判定后不发空补丁。

### 非法工具调用恢复（run/policy.rs:320）

`Fail`（默认 fail-fast）/ `Retry{feedback}`（让模型带纠正反馈重试，消耗预算）/ `Repair{tool_name}`（修好名字后照发）/ `Skip{reason}`（以合成跳过反馈回到模型）/ `Stop{reason}`。run 级默认由 `UnhandledInvalidToolCall` 策略与 `max_invalid_tool_call_retries` 决定。

## 4. How：组合语义（HookStack）

```mermaid
flowchart TB
    subgraph CC2["CompletionCall（累积合并）"]
        P1[hook1 Patch] --> P2[hook2 Patch 合并] --> P3[任一 Stop 短路]
    end
    subgraph DP2["Dispatch（链式改写）"]
        D1[hook1 Patch=下一个所见] --> D2[hook2] --> D3{第一个 Deny 获胜}
    end
    subgraph OC2["Outcome（链式替换）"]
        O1[hook1 Replace=下一个所见] --> O2[hook2 Replace 再包]
    end
    subgraph SEL["ModelSelect（后者赢）"]
        S1[选择传递] --> S2[最后选择胜出; Stop 终止]
    end
```

- **链式事件**（`on_run_start`/`on_model_select`/`on_completion_call`/`on_dispatch`/`on_outcome`）：每个 hook 的输出是下一 hook 的输入；按注册序手工分派。
- **短路事件**（`on_model_turn_finished`/三个 delta，用 `first_non_continue` +1355）：第一个非 Continue 动作即返回，之后 hook 不再调用。
- 补全 patch 按注册序合并；`Stop` 短路整个栈。
- **Dispatch**：每 hook 的 `Patch` 是下一 hook 看到的请求；第一个 `Deny` 获胜——被拒的**工具调用变成模型看到的"已跳过"结果**（不是 run 错误）；completion 被拒则按策略结束。
- **Outcome**：每个 `Replace` 是下一 hook 与运行时看到的结果。
- **ModelSelect**：选择向后传递，最后写者赢，`Stop` 终止；flight 中的尝试绝不重绑。
- 注册顺序约定：**观测 hook 在前、转向 hook 在后**，因为 stop/deny 短路。
- 嵌套 `HookStack` 必须保持同样的 merge/chaining 语义：宏 `for_each_boxed_hook_event!`（擦除普通事件）与手写的 select/invalid 分派保证擦除后一致（`DynAgentHook` +1229）。

## 5. observes：不是提示，是硬门

`StepEventKind`（hook.rs:548）：`RunStart / RunSettled / CompletionCall / ModelTurnFinished / InvalidToolCall / TextDelta / ReasoningDelta / ToolCallDelta` + 六个 `*Dispatch`（`CompletionDispatch / ToolDispatch / EmbedDispatch / RerankDispatch / RetrieveDispatch / CustomDispatch`）。**无 Memory 变体**（0.45 已删）。

默认 `observes` 对四个内部族返回 `false`：`EmbedDispatch / RerankDispatch / RetrieveDispatch / CustomDispatch`；对 `CompletionDispatch` 与 `ToolDispatch` 默认 `true`（hook.rs:1157）。

- 对两个派发边界，`false` 会**同时静音** `on_dispatch` 与 `on_outcome`——该 hook 再也无法拒绝/补丁工具调用。
- 只想去掉 delta 噪声的覆写应只对 delta kind 返回 `false`，保留所有 `*Dispatch`。
- `impl AgentHook for ()` 对一切返回 `false`（空栈零开销）。

## 6. 流式等价性

delta 在 model turn 被 `on_model_turn_finished` 接受前是临时的：`Retry/Stop` 回滚该 turn（含其 completion-call 记录，见 AgentRun 的 `rollback_pending`）。run 与 stream 共用 `drive_agent`（`agent/engine.rs:152`），因此任何 hook 语义差异都是 bug——新增 hook 事件时两条表面都要测。0.46 流面新增 `ToolExecutionStarted`/`ToolResultItem`/`ToolExecutionCommitted` 三报告。
## 7. 时序：一次带 patch+deny 的工具轮

```mermaid
sequenceDiagram
    participant D as drive_agent
    participant H as HookStack
    participant T as Handlers(内联表)
    D->>H: on_completion_call → 合并 RequestPatch
    alt 任一 Stop
        D-->>D: 短路，终止 run
    else 全部 proceed
        D->>H: on_model_select（同步，可能换模型，收到合并 patch）
        D->>H: on_dispatch(Completion)
        H-->>D: Proceed（或 Deny 结束）
        D->>T: 内联派发补全
        T-->>H: on_outcome（可 Replace）
        D->>H: on_model_turn_finished（Continue）
    end
    Note over D: 模型给出 2 个工具调用
    D->>H: 每个 on_dispatch(Tool)
    H-->>D: hook A Patch；hook B Deny → 该调用=跳过结果
    D->>T: 另一个调用实际执行
    T-->>H: on_outcome(Tool)
    D->>D: 结果入历史，下一轮
```

## 8. rig-ecs 里的对应物

ECS 运行时不用 hook trait，而把同一套 effect 协议搬进 Bevy World：**效果即实体**，干预即写组件，持久化走 `session_log`。`crates/rig-ecs/`（Bevy `=0.20.1` kernel，依赖 bevy_app/bevy_ecs/bevy_time/bevy_tasks/bevy_reflect/bevy_log 等 + rig-core + rig-memory），**不依赖 rig-agent**。

### 插件与运行循环（lib.rs）

- **`AgentPlugin`**（lib.rs:175）：kernel 主体。加 Bevy `TimePlugin`（若缺）、把 `First`/`PreUpdate`/`Last`/`Persist` 设为单线程；在 `StartupSystems::{FirstAgent, Reconcile}`（+139/+141）spawn 首个 agent / 恢复半途工作；退出时 `StopTurnsOnExit`（+128）停运行中的轮次。
- **`SessionLogPlugin`**（session_log.rs:394）：把 `Persist` 里 `WriteLogs` 集（lib.rs:163）接到 `SessionStore`。**内核拥有最后一次保存**（commit b11d45eae）：它在每个插件的 `Last` 之后的**自己的 `Persist` 调度**里写本帧改的日志，所以 `Last`/退出帧里的改动无需排序行即被保存——这就是 "persistence barrier"。
- **循环**：`AgentPass` 调度（stage.rs:88）跑 `Stage` 集直到 `AgentLoop`（+102）判定无变化；`BetweenStages`（+95）在两个 Stage 之间、pass 结束及 AgentLoop 之后跑。

### Stage 顺序与相位（stage.rs）

- **`Stage` 顺序**：`Arrive → Review → Commit → Admit → Prepare → Gate → Start`（stage.rs:107，顺序表见 +141 的 `fn all`）。相位集 `PrepareSystems`（+156：Input/Compose/Edit/Adapt/AdaptOutermost/Fit）、`ReviewSystems`（+184：Edit/Act）、`GateSystems`（+199：FromRecord/…/After/Fallback）。
- **效果即实体**：`EffectRequest`（stage.rs:298）+ 就绪 `Outcome`（+340）；`Decision`（+403，第一个决定赢）是 Gate 槽；`HoldOf`（+473）保持某效果在原地。
- **转向槽**：`Prepare` 相位（插件编辑请求）、`Review` 相位（插件就地编辑 `Outcome`）、`Gate` 相位（插件 `Decision`/`HoldOf`）——分别对应 rig-agent 的 patch（请求侧）、结果替换、deny。
- **时间即 Bevy 的**：重试的模型调用等在延迟命令上，插件动画/轮询跑在 `on_real_timer`。

### 运行即图（agent.rs / turn.rs）

| 概念 | 载体 |
|---|---|
| Agent | 实体 + `Agent`（agent.rs:58，`#[require]` AgentId/Conversation/ReasoningSetting/LastUsage/SystemPrompt/ToolAccess）+ `CacheKey`（+114）/`SpawnedBy`（+148） 等组件 |
| 会话 | `Conversation`（agent.rs:205，rig-core conversation 值，agent 的组件；变更入 `session_log`） |
| Turn | `Turn`（agent.rs:500）+ `TurnOf`（+491）+ `ActiveTurn`（+525）+ `CallOf`（+539）；`StopTurn`（+704）、`Stop`（+891）、`Notice`（+808） |
| 工具 | `ToolAccess`（+304）；`tools.rs` 的 `ToolRequest`/`CallHandler`/`Footprint` |

**fold 不单独存在**：请求由 `turn.rs` 的 `build_requests` 等系统在 `Stage::Admit`/`Prepare` 构造并适配（`Adapted`/`ModelRequest`）。持久化恢复走 rig-memory `session_log`（`SessionStore` session_log.rs:184 / `SessionLog` +197 / `Restored` restore.rs:346 启动 `Reconcile` 重连半途工作；`ReflectSaved` +60 / `Reset` +70 / `Never` +76 / `SavedKeys` restore.rs:464 控制保存与 fork 取值）。

### 跨运行时对齐

逐 provider wire 比较经典（rig-agent，`drive_agent` 手工步进）与 ECS 两套运行时：OpenAI Chat / Responses / Anthropic / Gemini / DeepSeek / Doubleword / Venice / OpenRouter / xAI 等（`crates/rig-ecs/tests/` + `tests/ecs_parity/`）。0.46 新增 `interpreters_agree`（rig-cassette）逐 wire 对齐两个解释器。

## 9. 边界与坑

- `on_model_select` 里做 await/IO 是编译期就排除的（同步签名）；需要 IO 的决策放在更早的 patch/scratchpad 准备阶段。
- 有状态 hook 必须实现 `name()` 描述状态，否则两个同类型不同状态的 run 在 replay 看来是同一个程序（`HookStack` 用 `short_type_name` +1270 展平名字，`names()` 是 effect 日志 header 里"程序"的一部分）。
- 不要在 `on_run_settled` 里依赖追加条目持久化（run 已结束，此处的 entry 追加不转入 finished run）。
- Patch 的 `active_tools` 只能取交集——别用 hook 给 run 增加 builder 没给的工具。
- Dispatch 的 Patch 必须保家族、保工具名；Completion 必须保工具选择/工具名/raw tools/tool_choice/output schema（`validate_dispatch_patch` :669）——家族改动是 `ErrorKind::Internal`，改工具名是 `ErrorKind::Other`。

## 10. 自检问题

1. 为什么 delta 事件没有 `Patch` 动作？
2. 一个 hook 想审计嵌入调用，默认能收到吗？要覆写什么？代价是什么？
3. 两个 hook 都 patch 了 `temperature`，最终值是什么？有什么信号？
4. 拒绝一个工具调用后，模型看到什么？run 会失败吗？
5. 流式 turn 被 `Retry`，已经 yield 给用户的 delta 怎么办？
6. rig-ecs 里，"拒绝一个工具调用"对应写哪个组件？在哪个 `Stage` 槽？
