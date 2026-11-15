# 03-API 与接口设计

> 同步基线：workspace 版本 **0.46.0**（2026-11 核对）。
>
> 相对 0.44 基线的主要变化（口径与 01/02 篇一致）：
> - **模型契约重写**：`CompletionModel`/`EmbeddingModel` 等 provider trait 与泛型 `Client<P,H>` 全部删除。模型是 **`Model<W, T>`** 值（Wire+Transport+Operation），provider 客户端是"配置 + wire 构造器"（`http_client!` 宏生成，见 `crates/rig-core/src/client/`）。
> - **bus 删除**：`rig::bus` / `Bus::channel` 没了，dispatch 走 rig-agent 的 `Handlers` 内联表（`crates/rig-agent/src/handlers.rs`）。
> - **`PortableTool` 删除**：工具统一为上下文版 `Tool`（`call` 取 `&mut ToolContext`）。
> - **sans-IO 状态机**在 `crates/rig-agent/src/run/mod.rs`（`AgentRun`/`AgentRunStep`/`next_step`）。

本篇按使用面组织 rig 的对外 API，全部为当前代码的真实签名（文件 + 符号 + 偏移均可定位）。

---

## 🧠 接口总览

| 抽象层 | 主要入口 | 路径 |
|--------|----------|------|
| 客户端/模型 | `OpenAI::new/from_env`、`OpenAIConfig::connect/client`、`completion/responses/chat/embedding` | `crates/rig-core/src/client/` |
| 补全 | `CompletionRequest::new(...)` builder、`Model::call`、`Model::stream` | `crates/rig-core/src/completion/request.rs`、`crates/rig-core/src/driver.rs` |
| Agent | `AgentBuilder::new(model)` → `Agent` → `prompt/stream/run_channel/chat/resume/prompt_typed` | `crates/rig-agent/src/agent/` |
| 工具 | `#[rig_tool]`、`impl Tool`、`DynamicTool`、`ToolSet` | `crates/rig-derive/src/`、`crates/rig-core/src/tool/`、`crates/rig-agent/src/tool/` |
| 向量库 | `VectorStoreIndex::{top_n,top_n_ids}` + 各伴侣 crate builder | `crates/rig-core/src/vector_store/` |

---

## 1️⃣ 客户端构造（provider 配置 + wire 构造器）

0.45 起泛型 `Client<P,H>` 与 `ClientBuilder` 删除（`crates/rig-core/src/client/mod.rs` 只剩 provider 客户端模块与 `env`）。每个 provider 是一个结构体客户端：以 OpenAI 为例（`crates/rig-core/src/client/openai.rs`，由 `http_client!` 宏生成，`client/macros.rs`）：

```rust
use rig_core::completion::CompletionRequest;
use rig_core::providers::openai::{self, OpenAIConfig};

// ① 一参构造（共享 reqwest 传输，Bearer key）——reqwest feature 下可用
let client = OpenAI::new("sk-...");                      // openai.rs +43

// ② 环境变量（OPENAI_API_KEY，可选 OPENAI_BASE_URL）
let client = OpenAI::from_env()?;                        // openai.rs +51

// ③ 显式接传输：配置挂在自定义 http 上（HttpClientExt）
let client = OpenAIConfig::from_env()?.connect(http);    // macros.rs connect，+32
//   或默认共享 reqwest 客户端
let client = OpenAIConfig::from_env()?.client();         // macros.rs client，+43（reqwest feature）
```

无凭据 provider（ollama、llamacpp 等）用 `Secret` 空值；环境变量辅助 `env::required/optional`（`client/env.rs`）。

### 能力方法（每个 provider 客户端自带构造器）

```rust
let model: Model<OpenAiWire>       = client.completion(openai::GPT_5_2);   // openai.rs +57
let responses: Model<Responses>    = client.responses(openai::GPT_5_2);    // +62  POST /responses
let chat: Model<Chat>              = client.chat(openai::GPT_5_2);         // +67  Chat Completions
let embedding: Model<Embeddings>   = client.embedding("text-embedding-3-small", None); // +72
let rerank: Model<Rerank>          = client.rerank(openai::GPT_5_2);       // +77
let transcription: Model<Transcriptions> = client.transcription("whisper-1"); // +82
let image: Model<Images>           = client.image_generation("dall-e-3");  // +89（feature image）
let speech: Model<Speech>          = client.audio_generation("gpt-4o-mini-tts"); // +96（feature audio）
client.list_models().await?;                            // +101
client.verify().await?;                                 // +112 打 VERIFY_PATH 验凭据
```

模型常量示例（`providers/openai/mod.rs`）：`GPT_5_6`、`GPT_5_5`、`GPT_5_2`…。"vendor/model 字符串"选模型走 catalog：`Catalog::connect`（`crates/rig-core/src/catalog/connector.rs` 函数：connect 偏移：+312，返回 `(Arc<ModelSpec>, ErasedHandler)`）；`Catalog::builtin()` 由 models.dev 生成。

`http_client!` 宏（`client/macros.rs`）生成的客户端持有 `config` + `http: DynHttpClient`，提供 `config()`、内部 `model(wire) -> Model<W>`、`connect(self, http)`、`client()`。各 provider 用它写自己的构造器与能力方法。

---

## 2️⃣ 补全请求与调用

### 模型即值：Model/Transport

`Model<W, T = DynHttpClient>`（`crates/rig-core/src/driver.rs` 函数：Model 偏移：+52）持 `wire: W` + `transport: T`。`Transport<W>`（driver.rs 函数：Transport 偏移：+212）`send(payload, exchange) -> Opening<W::Frame>`。调用面（driver.rs）：

```rust
// File: crates/rig-core/src/driver.rs 函数：Model 偏移：+52
pub struct Model<W, T = crate::http_client::DynHttpClient> { pub wire: W, pub transport: T, … }

// 同步调用：折叠整条回复（driver.rs +368）
let response: CompletionResponse = model.call(CompletionRequest::new("What is Rig?")).await?;
// 流式：开一条流（driver.rs +389），Streamed<Op> 是 Stream
//   Item = Result<Item<StreamEvent>, ProviderError>，可 finish() 折叠成响应
let stream = model.stream(CompletionRequest::new("What is Rig?"))?;
```

`DynModel<Op>`（`driver/dyn_model.rs` 函数：DynModel 偏移：+81）擦除到操作，`Model::erase()` 是入口；`AgentBuilder::new(model: impl Into<DynModel<Completion>>)` 直接收它。流式 300 秒无帧失败为可重试的 `ProviderError::Stalled`（`STREAM_IDLE_TIMEOUT`，driver.rs:69）。

### CompletionRequest

`CompletionRequest`（`crates/rig-core/src/completion/request.rs`，struct 在 +1272）字段：`model: Option<String>`、`chat_history: Vec<Arc<Message>>`（最后一条是 prompt，"至少一条"是规则而非类型保证，构造边界校验 `validate_message_content`）、`documents`、`tools: Vec<Arc<ToolDefinition>>`、`temperature: Option<f64>`、`max_tokens: Option<u64>`、`tool_choice: Option<ToolChoice>`、`additional_params: Option<Value>`、`output_schema: Option<schemars::Schema>`、`options: GenerationOptions`、`provider_options`、`cache_points` 等。构造器（builder）以 `CompletionRequest::new(prompt)` 起（request.rs +1552）：

```rust
let request = CompletionRequest::new("Who are you?")
    .preamble("You are a concise assistant.")
    .temperature(0.5)             // +1679
    .max_tokens(1024)             // +1687
    .tool_choice(ToolChoice::Required) // +1694
    .output_schema(schema)        // +1703
    .additional_params(json!({}));// +1655
let response = model.call(request).await?;
```

### 消息模型

`crates/rig-core/src/completion/message.rs`（enum Message 在 +15）：

```rust
pub enum Message {
    System { content: String },
    User { content: Vec<UserContent> },        // Text/ToolResult/Image/Audio/Video/Document
    Assistant(AssistantMessage),               // 0.46 起是 AssistantMessage 值
}
// AssistantMessage { content: Vec<AssistantContent>, origin: Option<Origin>, stop: Option<StopReason> }（+45）
```

流事件是**块模型**（`crates/rig-core/src/streaming/event.rs` 函数：StreamEvent 偏移：+81）：`BlockStart{id,kind}` → `BlockDelta{id,delta}`* → `BlockEnd{id,end,…}`，块的 `BlockId` 贯穿流；文本/推理/工具调用参数都是 delta，块结束携带终结记录。

---

## 3️⃣ Agent：构造与运行

### 构造（AgentBuilder）

`AgentBuilder::new(model: impl Into<DynModel<Completion>>)`（`crates/rig-agent/src/agent/builder.rs` 函数：new 偏移：+526）：

```rust
let agent = AgentBuilder::new(model)              // model: DynModel<Completion>
    .name("helper")                               // builder.rs +135
    .preamble("You are a helpful assistant.")     // +147
    .dynamic_context(3, vector_index)             // 每轮检索（Retrieve 效果） +178
    .tool(weather_tool)                           // 注册上下文 Tool
    .tool_choice(ToolChoice::Required)            // +204
    .temperature(0.8)                             // +216
    .max_tokens(1024)                             // +230
    .model_route("fast", cheap_model)             // 多模型路由（on_model_select 可切） +358
    .memory(memory_store)                         // 会话记忆（rig-memory store） +418
    .conversation("c1")                           // 会话日志名 +436
    .add_hook(my_hook)                            // +453
    .build();                                     // 直接返回 Agent（builder.rs +462）
```

`AgentBuilder` 持 `config: AgentConfig` + `tools: ToolServer` + `model: DefaultModel`（`agent/completion.rs:212` 是 builder/agent/runner 三者共享配置）。`Agent`（`agent/completion.rs` 函数：Agent 偏移：+204）值语义，克隆保持各自默认模型。

### 运行入口（`agent/completion.rs` / `runner.rs` / `streaming.rs`）

```rust
// 一次性提问，聚合响应：.await 或 .run()
let response: PromptResponse = agent.prompt("What is 2+2?").await?;
//   Agent::prompt -> AgentRunner（completion.rs +603）
//   AgentRunner::run（runner.rs +560）-> impl Future<Output=Result<PromptResponse, PromptError>>
let response: PromptResponse = agent.prompt("...").max_turns(3).run().await?;  // runner.rs +560

// 多轮流式：run 与 stream 共享同一驱动循环（agent/engine.rs drive_agent +152）
let stream: StreamingResult = agent.prompt("...").stream();  // streaming.rs +244
// StreamingResult = WasmBoxedStream<'static, Result<MultiTurnStreamItem, PromptError>>（streaming.rs +30）

// 拆分驱动：返回 (驱动 future, RunEvents 事件 feed)
let (fut, events: RunEvents) = agent.prompt("...").run_channel();  // streaming.rs +376
// RunEvents（streaming.rs +319）有界缓冲（RUN_EVENTS_CAPACITY=32），try_next()/is_done()（+329/+334）

// 会话式：自带 caller-owned 历史，成功后追加 committed 消息
agent.chat("hi", &mut history).await?;   // completion.rs +659

// 断点续跑：从持久化的 AgentRun 继续
let run: AgentRun = serde_json::from_str(saved)?;
agent.resume(run).tool_concurrency(4).await?;   // completion.rs +645
```

`AgentRunner` 的其他配置（runner.rs）：`add_hook`（+137）、`max_turns`（+150）、`tool_context`（+216）、`tool_concurrency`（+425）、`ordered_by_footprint`（+444）。`.await` 等价 `run()`（`IntoFuture`，runner.rs +612）。

`PromptResponse`（`crates/rig-agent/src/run/response.rs`）：`output: String`（最终轮聚合文本）、`usage: Usage`（全程聚合）、`completion_calls: Vec<CompletionCall>`、`messages`、`finish_reason` 等。每个 `CompletionCall`（response.rs）按调用记录 `call_index/usage/message_id/response_id/provider_request_id/finish_reason/raw`（provider 原始响应）。

### sans-IO 状态机

`crates/rig-agent/src/run/mod.rs`：`AgentRun`（+309）自身不做 IO、不带 hook，宿主逐步取 `AgentRunStep`（+78：`CallModel{prompt,history,turn}` / `CallTools{calls}` / `Done`）、完成 IO、再经 `model_response(turn) -> ModelTurnOutcome` / `answer` / `answer_all` / `resolve_invalid_tool_call` / `record_streamed_completion_call` 回填。`ModelTurn`（+105）结构化回合（`head: AssistantMessage`、`choice`、`usage`、`policy`、`finish_reason`、`raw`）。`next_step()`（+879）返回下一步。

### 结构化输出

```rust
// 类型化提取（agent 上便捷）：native 模式解析最终文本
let response = agent.prompt_typed::<T>("...").retries(1).await?;  // TypedRun<T>，completion.rs +689
// TypedRun<T> = AgentRunner<TypedOutput<T>>，.await -> TypedPromptResponse<T> { output: T, usage, … }

// 经典提取器：输出工具 submit 模式，retries 预算
let extractor = ExtractorBuilder::<T>::new(model).retries(2).build();  // extractor.rs +89
let person = extractor.extract("John is 30.").await?.output;           // TypedRun<T>，extractor.rs +78

// OutputMode（crates/rig-agent/src/run/output.rs +18）决定 schema 落点：
//   Auto（默认：有 schema+函数工具时用 Tool，否则 Native）、Tool（合成输出工具 submit）、
//   Native（provider 原生约束）、Prompted（注入系统提示词）
```

---

## 4️⃣ 工具定义

### `#[rig_tool]` 属性宏（crates/rig-derive/src/lib.rs，函数 rig_tool 偏移：+84）

```rust
use rig_derive::rig_tool;

#[rig_tool(description = "Add integers", params(a = "First operand"), required(a))]
fn add(a: i32, b: i32) -> Result<i32, rig_core::tool::ToolExecutionError> { Ok(a + b) }

let output = runtime.block_on(ToolAdapter::new(Add).run(json!({ "a": 2, "b": 3 })))?;
```

宏从函数生成工具类型 + 参数 struct + 大写静态，**直接实现 `rig_core::tool::Tool`**（不再有 `PortableTool`）。函数可带 `&mut ToolContext` 参数（`#[rig(context)]` 导入上下文名）；`name`/`description`/`params(name="...")`/`required(name,...)` 选项；文档注释可作 description。

### 手写上下文工具

```rust
// File: crates/rig-core/src/tool/contextual.rs 函数：Tool 偏移：+32
impl Tool for WeatherTool {
    const NAME: &'static str = "get_weather";
    type Args = WeatherArgs;        // serde 反序列化
    type Output = String;          // 任意 IntoToolOutput；ToolResultContent 保留富内容
    type Error = MyError;

    fn description(&self) -> String { "Get weather".into() }
    fn parameters(&self) -> serde_json::Value { schema_json() }
    fn annotations(&self) -> ToolAnnotations { .. }          // 可覆盖（+63）
    fn footprint(&self, args: &Self::Args) -> Touches { .. } // 读/写什么，host 并发调度（+71）
    fn map_error(&self, error: Self::Error) -> ToolExecutionError { .. } // +81

    fn call(&self, ctx: &mut ToolContext, args: Self::Args)
        -> impl Future<Output = Result<Self::Output, Self::Error>> + WasmCompatSend;
}
```

`ToolContext`（`crates/rig-core/src/tool/context.rs` 函数：ToolContext 偏移：+48）携带类型化入站值（`ContextValue` 槽，`insert/get/require`）与 `insert_result` 发布的宿主侧元数据（`FilesRead`/`FilesChanged`/`ExitStatus`，`tool/facts.rs`），整体可 serde。运行时定义工具用 `DynamicTool::new_with_context`（contextual.rs +182）。`ToolEmbedding: Tool`（+94）支持向量库检索工具。

注册：builder 的 `.tool()`，或运行时经 `ToolServer`/`ToolServerHandle`（远端源/MCP 同步，`crates/rig-agent/src/tool/server.rs`）。执行侧：`ToolCatalog`（`tool/catalog.rs:26`）每轮按 active_tools 过滤 → dispatch 按名解析 → 结果规范化 `ToolResultContent`。

---

## 5️⃣ 向量检索

```rust
// 建索引（任意伴侣 crate，以 in-memory 为例）
let mut store = InMemoryVectorStore::from_documents(vec![(doc, embedding)]);

// 查询（VectorSearchRequest 携带查询文本与样本数）
let hits: Vec<VectorSearchResult<Doc>> = store
    .top_n(VectorSearchRequest::new("...").samples(5).build())
    .await?;
//   top_n（vector_store/mod.rs 函数：VectorStoreIndex 偏移：+152）
//   -> impl Future<Output=Result<Vec<VectorSearchResult<T>>, VectorStoreError>>
//   VectorSearchResult { score, id, document }（不再是裸元组）
```

伴侣 crate 各有自己的 builder（`rig_qdrant::Qdrant::builder()...`），统一实现 `VectorStoreIndex`。接入 agent：`.dynamic_context(samples, index)`（检索为 Retrieve 效果，可被 hook 门控）。

---

## 6️⃣ 多轮流式事件面

`stream()` 与 `run_channel()` 产出 `MultiTurnStreamItem`（`crates/rig-agent/src/agent/streaming.rs` 函数：MultiTurnStreamItem 偏移：+40，`#[non_exhaustive]`，serde tag="type"）。0.46 全量事件：

- `StreamAssistantItem(Item<StreamEvent>)` — provider 流块（含文本/推理/工具参数 delta，块结束携带验证过的 call）；
- `ToolCall { tool_call }` — 已**提交进 run 历史**的模型工具调用（commit 顺序）；
- `ToolExecutionStarted { tool_call }` — **0.46 新增**：工具调用开始，dispatch hooks 与主体运行前逐批报告（streaming.rs +79）；
- `ToolResultItem { tool_result, index, count }` — **0.46 新增**：工具某条 accepted output，不等兄弟调用；恰好一个 JSON 数组的输出逐元素报（streaming.rs +102）；
- `ToolExecutionCommitted { tool_call }` — 工具 body 实际运行并随批成功提交（streaming.rs +120）；
- `ToolResult { tool_result }` — 已提交进 run 历史、回答某 `ToolCall` 的结果（streaming.rs +135）；
- `CompletionCall(CompletionCall)` — 每次补全的调用详情（含 raw，streaming.rs +154）；
- `ModelTurnRetried { turn }` — 模型回合被 hook 拒后重试（streaming.rs +161）；
- `FinalResponse(PromptResponse)` — 流的终项（streaming.rs +173）。

`StreamingResult = WasmBoxedStream<'static, Result<MultiTurnStreamItem, PromptError>>`。`RunEvents`（streaming.rs +319，有界 `RUN_EVENTS_CAPACITY=32`）：`try_next()`（+329）非阻塞取一件、`is_done()`（+334）判断结束；`Stream` impl（+339）。

### 多轮流式时序（真实事件类型）

```mermaid
sequenceDiagram
    participant U as 用户
    participant S as stream() 消费方
    participant R as AgentRunner / drive_agent
    participant H as Handlers 表（dispatch）
    participant M as Model handler（ModelAdapter）
    participant T as Tool handler（ToolAdapter）

    U->>R: agent.prompt("天气如何？").stream()（completion.rs +603 / streaming.rs +244）
    loop 每轮
        R->>M: Handlers::dispatch_stream EffectKind::Completion
        M-->>S: StreamAssistantItem(Item<StreamEvent>) 文本/推理 delta
        alt 模型发出工具调用
            R->>S: ToolCall { tool_call }（提交进历史）
            R->>S: ToolExecutionStarted { tool_call }（0.46，body 运行前）
            R->>T: dispatch EffectKind::ToolCall（ToolAdapter）
            T-->>S: ToolResultItem { tool_result, index, count }（0.46，逐条 accepted output）
            R->>S: ToolExecutionCommitted { tool_call }（批成功后）
            R->>S: ToolResult { tool_result }（提交进历史）
        else 纯文本回答
            R->>S: CompletionCall(CompletionCall)
            R->>S: FinalResponse(PromptResponse)（终项）
        end
    end
```

---

## 📁 文件路径映射表

| 功能 | 路径 |
|------|------|
| provider 客户端（`http_client!` 宏） | `crates/rig-core/src/client/{macros,openai,anthropic,gemini,ollama,...}.rs` |
| 模型即值 Model/Transport/DynModel | `crates/rig-core/src/driver.rs`、`driver/dyn_model.rs` |
| CompletionRequest/builder | `crates/rig-core/src/completion/request.rs` |
| Message/内容部件 | `crates/rig-core/src/completion/message.rs` |
| 流块模型 | `crates/rig-core/src/streaming/event.rs` |
| AgentBuilder | `crates/rig-agent/src/agent/builder.rs` |
| Agent 入口（prompt/resume/chat/prompt_typed） | `crates/rig-agent/src/agent/completion.rs` |
| AgentRunner（run/stream/run_channel） | `crates/rig-agent/src/agent/runner.rs`、`agent/streaming.rs` |
| MultiTurnStreamItem/RunEvents | `crates/rig-agent/src/agent/streaming.rs` |
| sans-IO 状态机 AgentRun/AgentRunStep/ModelTurn | `crates/rig-agent/src/run/mod.rs` |
| Extractor/OutputMode | `crates/rig-agent/src/extractor.rs`、`run/output.rs` |
| Tool/ToolContext/DynamicTool | `crates/rig-core/src/tool/{contextual,context}.rs` |
| `#[rig_tool]` | `crates/rig-derive/src/lib.rs` |
| ToolSet/Catalog/Server | `crates/rig-agent/src/tool/{registry,catalog,server}.rs` |
| Handlers 表（dispatch） | `crates/rig-agent/src/handlers.rs` |
| effect 词汇 / serve 契约 | `crates/rig-core/src/effect/mod.rs`、`src/serve/handler.rs` |
| VectorStoreIndex | `crates/rig-core/src/vector_store/mod.rs:152` |
| 门面重导出矩阵 | `src/lib.rs` |