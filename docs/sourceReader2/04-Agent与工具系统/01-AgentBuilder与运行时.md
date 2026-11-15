# 04-01 · AgentBuilder 与运行时：sans-IO 状态机、Runner、驱动引擎

> 同步基线：workspace 0.46.0（2026-11 核对）。
>
> 相对 0.44 旧基线的主要变化（口径与 00 篇及 03/07 姊妹篇一致）：
> - **bus 已删**：`AgentBus`/`Dispatcher`/`Registrar`/`configure_bus` 全部不存在；dispatch 走 rig-agent 的 `Handlers` 内联表（`crates/rig-agent/src/handlers.rs:133`），由 `drive_agent` 在调用方自己的 future/stream 里驱动。
> - **模型即值**：`AgentBuilder::new(model: impl Into<DynModel<Completion>>)` 直接收模型值（`builder.rs:526`）；`over_handlers` 收宿主表上的 `HandlerKey`（`builder.rs:548`）。
> - **Builder 不再用类型状态切态**：旧的 `WithBuilderTools` 态（0.42 的 `.tool(..):651` 切态）已删，`.tool()` 直接返回 `Self`（`builder.rs:586`），`.build()` 返回 `Agent`（非 `Result`，`builder.rs:462`）。
> - **OutputMode 四变体**在 `run/output.rs:18`；sans-IO 状态机在 `run/mod.rs`（`AgentRun`:309）。

rig-agent 分三层：**AgentRun**（`run/`，可序列化的 sans-IO 状态机）→ **AgentRunner**（`agent/runner.rs`，hook/handlers/未来装配与入口）→ **drive_agent**（`agent/engine.rs:152`，run/stream/run_channel 共用的驱动引擎）。构造面是 **AgentBuilder**（`agent/builder.rs`）。另有实验性的 **rig-ecs** 运行时复用同一份 rig-core 契约。

## 1. 定位

```mermaid
flowchart TB
    AB[AgentBuilder agent/builder.rs:115] -->|build :462| A[Agent agent/completion.rs:204]
    A -->|prompt :603| AR[AgentRunner runner.rs:54]
    AR -->|run :560 / stream / run_channel / chat / resume| E[drive_agent engine.rs:152]
    E --> R[AgentRun run/mod.rs:309]
    R -->|step| S[AgentRunStep :78]
    S --> CM[CallModel / CallTools / Done]
    E --> H[Handlers 内联表 handlers.rs:133]
    H --> HL[AgentHook hook.rs:967 / HookStack :1259]
```

## 2. Why：三层切分的理由

1. **AgentRun 无 IO**：它只持有 `RunSpec`（请求配置/轮次预算/输出策略，可序列化）、`chat_history`、当前轮、usage、`RunState`（`:271`，sans-IO 状态机本体）。全部 `Serialize/Deserialize`，可单步执行（`examples/agent_run_stepping`）、持久化后在另一进程 `resume`、被记录重放。步骤枚举只有三个变体（`CallModel`/`CallTools`/`Done`），模型/工具的实际执行由外部 "driver" 喂回结果。
2. **Runner 负责一切不可序列化的东西**：模型值（`DynModel`/`HandlerKey`）、hook 栈、`Handlers` 表、`ToolContext` scopes；`run`（一次性 future）、`stream`（future + 事件流）、`run_channel`（future 与 `RunEvents` 分离，可先拿接收端再驱动）、`chat`（会话句柄）、`resume`（断点续跑）共享同一个 `drive_agent` 引擎，保证各表面语义一致。`.await` 等价 `run()`（`IntoFuture`，runner.rs:612）。
3. **Builder 提供配置期到运行期的唯一分界**：链式方法累积到 `AgentConfig`，`build()` 一次落成 `Agent`（无 `Result`，配置错误在方法签名/文档上约束）。宿主可 `over_handlers` 把 agent 建在已有 handler 表上。
4. **ECS 是另一个 driver**：同一个 effect 协议，bevy 世界每 tick 推进，证明 sans-IO 核心不绑运行时（详见 04-02 篇 rig-ecs 节）。

## 3. What

### 3.1 AgentRunStep — `run/mod.rs:78`

```rust
pub enum AgentRunStep {
    CallModel { prompt: Arc<Message>, history: Vec<Arc<Message>>, turn: usize /* 1-based */ },
    CallTools { calls: Vec<PendingToolCall> },
    Done(PromptResponse),
}
pub struct PendingToolCall {
    pub tool_call: ToolCall,
    pub preresolved_result: Option<UserContent>,  // 非法调用恢复时的预置结果（不执行、不过工具 hook）
    pub block_id: BlockId,                        // 流式块身份，持久化恢复后不重新 mint
}
```

`AgentRun`（`:309`）持 `RunState`（`:271`，变体：`PreparingRequest`/`AwaitingModel`/`ResolvingToolCalls`/`AwaitingAdvance`/`ExecutingTools(ToolBatch, TurnPolicy)`/`Done`/`Failed`）。driver 喂回用的方法：`model_response(ModelTurn) -> ModelTurnOutcome`（`:1140`）、`answer(ToolAnswer)`（`:1454`）/`answer_all(..)`（`:1467`）、`resolve_invalid_tool_call(..)`（`:1351`）、`record_streamed_completion_call(..)`（`:1628`）。取下一步 `next_step()`（`:879`）。

### 3.2 RunSpec — `run/spec.rs:21`

`RunSpec`（协议面 run 配置）字段：`preamble`、`static_context: Vec<Document>`、`additional_params`、`provider_tools`、`options: GenerationOptions`、`provider_options`、`max_tokens`、`temperature`、`tool_choice`、`max_turns`、`max_invalid_tool_call_retries`、`max_consecutive_malformed_tool_calls`、`output_schema`、`output_mode`、`output_tool_name`、`output_tool_description`、`augment_output_preamble`、`unhandled_invalid_tool_call`、`accept_unknown_finish_reasons`。`Default` 等于 `RunSpec::new()`（`:95`）；`effective_max_turns()`（`:135`）＝ `max_turns.unwrap_or(1)`。

### 3.3 ModelTurn / ModelTurnOutcome — `run/mod.rs:105 / 193`

`ModelTurn` 结构化回合：`head: AssistantMessage`、`response_id`、`provider_request_id`、`choice: Vec<AssistantContent>`、`usage: Usage`、`policy: TurnPolicy`、`finish_reason: Option<FinishReason>`、`raw`。辅助 `from_response(resp, prepared)`（`:129`）从 provider 响应+当轮策略构造。`ModelTurnOutcome`（`:193`）是 `model_response` 喂回后的判定。

### 3.4 OutputMode — `run/output.rs:18`

| 模式 | 行为 |
|---|---|
| `Auto`（默认） | 有 `output_schema` 且存在函数工具且 tool_choice 允许、且原生输出无法与工具组合时取 `Tool`，否则 `Native` |
| `Tool` | 把 schema 注册成合成"输出工具"，模型调它即终局；合成文本答案满足 schema 也接受；尽力而为，需校验 |
| `Native` | 用 provider 原生结构化输出约束，每轮强约束、保证合 schema，但可能压制工具调用（如 Ollama） |
| `Prompted` | schema 注入 system prompt，终轮文本原样返回（可能带散文/markdown），调用方自行解析 |

### 3.5 AgentBuilder — `agent/builder.rs:115`

链式方法（已回源码核实）：`name:135`、`description:141`、`preamble:147`、`without_preamble:153`、`append_preamble:159`、`context:166`、`dynamic_context(samples, index):178`（每轮检索 top-N）与 `dynamic_context_handler:188`、`tool_choice:204`、`default_max_turns:210`、`temperature:216`、`max_tokens:230`、`additional_params:236`、`provider_tool:246`/`provider_tools:251`、`options:264`、`stop:275`、`provider_options:289`、`output_schema::<T>:336`/`output_schema_raw:345`/`output_mode:351`、`model_route:358`/`model_route_handler:370`、`owner:388`、`memory(store):418`、`conversation(log):436`、`record_to(recorder):447`（取代旧 `record_effects`，观察每个 dispatch）、`add_hook:453`、`build:462` 返回 `Agent`。

构造：`AgentBuilder::new(model):526`（自建 handler 表，默认模型标 `default`）、`named_model(label, model):532`、`over_handlers(handlers, owner, key):548`（宿主表）、`tool_server_handle:575`、`.tool(..):586`（返回 `Self`，**无 WithBuilderTools 类型态**）、`dynamic_tool:594`/`dynamic_tools:599`、`retrieved_tools:604`/`retrieved_tools_handler:615`。

> 旧基线把 `record_effects`/`record_effects_with_events`（rig-effect-log）、`configure_bus`、`memory_handler` 列为方法——0.46 **均已不存在**；`memory_handler` 语义由 `dynamic_context_handler` + `memory(store)` + `conversation` 组合承担，效果记录改走 `record_to`。

### 3.6 Agent / AgentRunner 入口 — `agent/completion.rs`、`agent/runner.rs:54`、`agent/streaming.rs`

`Agent`（completion.rs:204）值语义，持 `AgentConfig` + `tool_server_handle`，克隆保持各自默认模型。入口：`prompt(msg):603 -> AgentRunner`、`chat(prompt, history):659`（caller-owned 历史，成功后追加 committed 消息）、`resume(run):645`、`prompt_typed::<T>(msg):689 -> TypedRun<T>`。`TypedRun<T> = AgentRunner<TypedOutput<T>>`（typed.rs:108）；`TypedPromptResponse<T>`（typed.rs:31）。

`AgentRunner<O=()>`（runner.rs:54）。配置方法（每 run 覆盖 builder 默认）：`add_hook:137`、`max_turns:150`、`conversation:172`、`using_model(label):199`/`using_model_value(model):207`、`tool_context:216`、`history:223`、`tool_concurrency:425`、`ordered_by_footprint:444`、`max_invalid_tool_call_retries:451`。终端入口：`run():560`、`IntoFuture:612`；`stream():244 -> StreamingResult`（streaming.rs:30 `WasmBoxedStream<'static, Result<MultiTurnStreamItem, PromptError>>`）、`run_channel():376 -> (impl Future, RunEvents)`。`RunEvents`（streaming.rs:319）有界缓冲（`RUN_EVENTS_CAPACITY`），`try_next():329`/`is_done():334`。`MultiTurnStreamItem`（streaming.rs:40）0.46 含 `ToolExecutionStarted`/`ToolResultItem`/`ToolExecutionCommitted`/`FinalResponse` 等。

### 3.7 drive_agent 与派发

- `engine.rs:152 drive_agent<S: TurnSource>`：run 与 stream 只是两个 `TurnSource` 实现（`StreamingTurnSource:794`、blocking unary:1533）；`DriveItem:84` 是 yield 项；`drive_tool_calls:512` 并发执行工具。
- 派发经 `Handlers`（handlers.rs:133）内联表：`dispatch:356`、`dispatch_stream:367`、`bind<F>(key):478`（类型化句柄）、`register_erased:189`；不依赖任何 bus 任务。
- 钩子在 `agent/hook.rs`：`AgentHook:967`、`HookContext:140`、`HookStack:1259`、`on_*` 事件见 04-02 篇。

## 4. How：一次 run 的驱动时序

```mermaid
sequenceDiagram
    participant U
    participant Runner as AgentRunner
    participant E as drive_agent engine.rs:152
    participant R as AgentRun（sans-IO run/mod.rs:309）
    participant H as Handlers 内联表 handlers.rs:133
    U->>Runner: prompt(msg).run()
    Runner->>R: 从 RunSpec 建状态机（可从持久态 resume）
    loop
        E->>R: next_step() :879
        R-->>E: CallModel{prompt,history,turn}
        E->>H: dispatch Completion（经 HookStack：select/call/dispatch/outcome/turn）
        H-->>E: ModelTurn
        E->>R: model_response(turn) :1140
        R-->>E: CallTools{calls} 或 Done
        opt 有工具
            E->>H: 并发 dispatch ToolCall（tool_concurrency）
            H-->>E: ToolResult[]（非法调用走 resolve_invalid_tool_call 或 preresolved）
            E->>R: answer / answer_all
        end
    end
    E-->>U: PromptResponse（run_settled 恰好触发一次）
```

**AgentRun 状态机流转**（`RunState`，run/mod.rs:271）：

```mermaid
stateDiagram-v2
    [*] --> PreparingRequest: 首步/重启
    PreparingRequest --> AwaitingModel: next_step 发 CallModel
    AwaitingModel --> ResolvingToolCalls: model_response 回填（有工具调用）
    AwaitingModel --> AwaitingAdvance: model_response 回填（纯文本轮）
    ResolvingToolCalls --> AwaitingAdvance: 全部工具调用合法/已解决
    AwaitingAdvance --> ExecutingTools: next_step 发 CallTools
    AwaitingAdvance --> Done: next_step 发 Done
    ExecutingTools --> PreparingRequest: 工具结果回填（answer_all）→ 下一轮
    ExecutingTools --> Failed: 超限/非法调用不可恢复
    Done --> [*]: PromptResponse
    Failed --> [*]: PromptError
```

**rig-ecs 对应面**：效果是实体，handler 是带 `Bound` 的实体，取消=despawn；细节见 04-02 篇尾与 `tests/ecs_parity/`。

## 5. 从零实现的映射

要自己写一个 driver：① 从 `RunSpec` 建 `AgentRun` → ② loop：`next_step()` 得 `CallModel` 就自己发补全（或 dispatch 到 `Handlers`）并 `model_response(ModelTurn::from_response(.., prepared))` 喂回；得 `CallTools` 就执行并 `answer`/`answer_all` 回填；`Done` 退出 → ③ 流式时按 BlockId 增量记录、turn 被拒时回滚（`record_streamed_completion_call`）。`examples/agent_run_stepping` 是标准范本。

## 6. 边界与坑

- `build()` 返回 `Agent` 不是 `Result`；缺配置的组合靠文档与方法可见性约束，别给它加 `?`。
- `RunSpec::effective_max_turns` 默认一轮——没显式 `max_turns` 的 run 只打一次模型。
- 流式 turn 在 `on_model_turn_finished` 接受前都是临时的；重试会回滚该 turn 的 completion 记录。
- `resume` 的 run 不再做 memory append（持久化它的 driver 拥有 append）。
- `OutputMode::Tool` 是尽力而为：必须读 `completion_calls`/校验输出，不能假设模型一定调了输出工具。
- `AgentRun` 的字段多为私有；推进只能通过喂回方法，外部不能跳过步骤。
- WASM：runner/streaming 类型约束 `WasmCompatSend`/`WasmCompatSync`，agent 构造无运行时假设；`record_to` 的 recorder 须 `Send + Sync`。

## 7. 自检问题

1. 为什么 `AgentRun` 能跨进程持久化而 `Agent` 不能？
2. `run`、`stream`、`run_channel` 共用哪个函数？流式特有的部分以什么抽象注入？
3. `Auto` 输出模式在什么条件下解析成 `Tool`？为什么需要这个默认？
4. `preresolved_result` 解决什么场景？
5. 自己写 driver 时，如何把一个模型响应喂回状态机？工具结果呢？
6. 旧基线的 `WithBuilderTools`/`configure_bus`/`record_effects` 在 0.46 分别被什么取代？