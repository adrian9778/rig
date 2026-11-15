# 02-01 · 核心 Trait 契约：能力面如何被描述

> 同步基线：workspace 0.46.0（2026-11 核对）。
>
> 相对旧基线（0.42/0.44）本篇**全量重写**：旧的 `CompletionModel`/`EmbeddingModel`/
> `RerankModel`/`TranscriptionModel`/`ImageGenerationModel`/`AudioGenerationModel` 六个
> provider trait、`PortableTool`/`ErasedTool`、`ConversationMemory`、bus 相关 trait 均已
> 删除（0.45，见 `MIGRATING.md` 0.44→0.45）。0.46 的核心契约是 **`Operation` / `Wire` /
> `Transport` / `Model<W,T>` / `DynModel`**（模型即值）、**`Tool`**（唯一工具 trait）、
> **`VectorStoreIndex` / `InsertDocuments`**，以及横切的 **`Serve`** handler 契约。事实口径与
> `docs/sourceReader/01-架构总览.md`、`02-核心模块与类关系.md` 一致，锚点均为 2026-11 对照
> 当前源码核实。

本篇回答：Rig 到底用哪些 trait/类型契约描述"一个 LLM 平台"。所有核心契约都是
**provider 无关、transport 无关、runtime 无关** 的：rig-agent 与 rig-ecs 建在它们之上，
内置 provider 不再实现任何 trait——它们只是"配置 + wire 构造器"。

## 1. 定位

```mermaid
flowchart TB
    subgraph Op["操作面（rig-core wire.rs）"]
        OP[Operation] --- WIRE[Wire]
    end
    subgraph Driver["模型即值（rig-core driver.rs）"]
        M[Model&lt;W,T&gt;] --- T[Transport&lt;W&gt;]
        M --> DYN[DynModel&lt;Op&gt;]
    end
    subgraph Tool["工具面（rig-core tool/）"]
        TL[Tool]
        TC[ToolContext]
        TA[ToolAnnotations]
        TP[Touches]
    end
    subgraph Vec["向量面（rig-core vector_store/）"]
        VSI[VectorStoreIndex]
        ID[InsertDocuments]
    end
    subgraph Serve["实现面（rig-core serve/）"]
        SV[Serve]
        AD[ModelAdapter / ToolAdapter / RetrieveAdapter]
    end
    WIRE -. 关联类型 .-> OP
    M *-- WIRE : wire
    M *-- T : transport
    T ..> WIRE : W
    DYN ..> WIRE : Op
    TL ..> TC : call(&mut ToolContext)
    TL ..> TA : annotations
    TL ..> TP : footprint
    VSI ..|> TL : 自动 Tool（search_vector_store）
    SV <|.. AD
    AD ..> DYN : 模型
    AD ..> TL : 工具
    AD ..> VSI : 检索
```

旧篇把"模型"当 trait 实现，provider 各自 impl。0.45 起**能力面是一组纯数据 trait + 值
组合**：`Wire` 描述端点、`Transport` 发送载荷、`Operation` 命名一次操作的类型形状，三者
由 `Model<W,T>` 拼成一个可调用的"模型值"；`DynModel<Op>` 把 wire 和 transport 一并擦除到
操作，供运行时与 handler 表存储。

## 2. Why：为什么是这些形状

1. **模型是值，不是 impl**：同一操作的所有 provider 在 `DynModel` 后面可互换，无需 trait
   object 派发。每个 provider 只是一份配置（`OpenAIConfig` 等）+ 若干 wire 类型
   （`OpenAiWire`/`Responses`/`Chat`/`Embeddings`…），`client.rs` 的 `http_client!` 宏生成
   `completion(model)`/`embedding(model, ndims)`/… 构造器。
2. **`Wire` 是纯数据**：`Clone + PartialEq + Serialize + Deserialize`（凭据放 `Secret`），
   可存进场景/组件/配置文件；`Clone` 是超 trait，因为 driver 要把 wire 克隆进每个调用。
3. **流式与非流式走同一条驱动**：`Model::call` 是 `stream` 折叠成响应的特例
   （`finished(request.into(), …)` = `open(.., Mode::Unary, ..)?.finish().await`，driver.rs:383），
   同一个 decoder + fold 服务两种模式，这是"流式/非流式行为必须一致"的物质基础。
4. **`async fn` 用 `impl Future + WasmCompatSend`**：`Operation`/`Wire`/`Transport`/`Tool`/
   `VectorStoreIndex`/`InsertDocuments` 全部走原生 async-in-trait + `WasmCompatSend/Sync`，
   WASM 目标上 `Send`/`Sync` 退化为空约束。
5. **工具只剩一个 trait**：`Tool` 的 `call` 取 `&mut ToolContext`（上下文版唯一契约）。
   `PortableTool` 及其 blanket impl 已删除；无上下文场景由 `DynamicTool::new`（回调忽略
   context）覆盖。0.46 新增 `annotations()`/`footprint()` 供宿主做审批、计划模式、并发调度。

## 3. What：真实签名清单（锚点均为 2026-11 核对）

### 3.1 Operation — `crates/rig-core/src/wire.rs:135`

```rust
pub trait Operation: Sized + 'static {
    type Request: WasmCompatSend + 'static;   // 归一化请求（completion 即 CompletionRequest）
    type Event: WasmCompatSend + 'static;      // 回复的每一步解码产物
    type End: WasmCompatSend + 'static;        // provider 结束回复时发的东西；fold 需要一个
    type Response: WasmCompatSend + 'static;   // 事件与 end 折叠成的归一化响应
    type Fold: Fold<Self> + WasmCompatSend + 'static;   // 一次回复的状态（逐个 absorb 事件）
    type Emit: Emit<Self>;                     // Free（decoder 自己写事件）或 Assembled（completion）
    fn fold(request: &Self::Request, call: &mut Call<'_>) -> Self::Fold;
    fn prepare(request: Self::Request, wire: &Descriptor<'_>)
        -> Result<Self::Request, ProviderError> { Ok(request) }   // 默认直通
}
```

- **契约语义**：`Operation` 命名"一次操作"的完整形状——进去什么、每步出来什么、怎么结束、
  怎么折叠成一个响应。每个操作**只实现一次，与 provider 无关**，所以同一操作的所有 provider
  在 `DynModel` 后可以互换。
- **输入/输出/错误**：`fold` 产出 `Fold` 状态；`prepare` 在请求被编码前塑造请求或拒绝之
  （`ProviderError`），被拒的请求到不了 wire/transport。
- **实现方责任**：操作作者（rig-core 内置）实现一次；provider 从不实现。
- **调用方**：driver（`Model::open` 先 `<W::Op as Operation>::prepare`，再 `::fold`）。
- **内置操作**（`crates/rig-core/src/operation.rs`）：`Completion`（Request=CompletionRequest、
  Event=StreamEvent、End=Finish、Response=CompletionResponse、Emit=Assembled，`operation/completion.rs:37`）、
  `Embedding`/`ImageEmbedding`/`Rerank`/`Transcription`/`ImageGeneration`/`AudioGeneration`
  （`modality_operation!` 宏生成，`operation/modality.rs:48` 起宏，`:142` 起实例）、
  `ModelListing`（`operation/listing.rs:20`）、`Verify`（`operation/verify.rs:19`）。
- 关联的 `Fold` trait（wire.rs:235）：`absorb(&mut self, event: &Op::Event) -> Result<(), ProviderError>`
  逐个吸收；`finish(self, end: Op::End, reply: Reply) -> Result<Op::Response, ProviderError>` 折叠成响应。
  整文档操作用 `Whole<Op>` fold（`operation.rs:58`）；嵌入用 `Embedded`（`operation/modality.rs:216`，
  zip 向量与文档、校验计数/宽度）。

### 3.2 Wire — `crates/rig-core/src/wire.rs:706`

```rust
pub trait Wire: Clone + WasmCompatSend + WasmCompatSync + 'static {
    type Op: Operation;                       // 这个 wire 执行的操作
    type Payload: WasmCompatSend + 'static;   // encode 产生、transport 发送的东西
    type Frame: WasmCompatSend + 'static;     // 回复的一个传输单元
    type Event: WasmCompatSend + 'static;     // decoder 分类后的事件（reassembler 也读）
    type Decoder<'id>: Decoder<'id, Self::Op, Self::Frame, Event = Self::Event> + WasmCompatSend;
    type Reassembler: document::Reassemble<Self::Event> + document::Serves<Self::Op>;
    fn describe(&self) -> Descriptor<'_>;
    fn encode(&self, request: Request<Self>, mode: Mode) -> Result<Self::Payload, EncodeError>;
    fn decoder<'id>(&self) -> Self::Decoder<'id>;
    fn reassembler(&self) -> Self::Reassembler { Self::Reassembler::default() }
}
```

- **契约语义**：`Wire` 是一个 provider 端点（纯数据）。`encode` 纯函数式读 `self`/`request`/
  `mode`，产出 `Payload`；命名一个 `Decoder` 解码回复的每一帧；`Reassembler` 在 transport
  没报整篇文档时（流式）从事件重建 `raw`。
- **关联类型**：`Op` 是 `Operation`；`Payload`/`Frame`/`Event` 分别是发送/传输/解码三类形状。
  `Request<W>`/`Response<W>` 是别名（wire.rs:845/847）：请求 = `<W::Op as Operation>::Request`，
  响应 = `<W::Op as Operation>::Response`。
- **实现方责任**：wire 作者（每个 provider 的 wire 类型）。JSON wire 的 decoder MUST 委托给
  `crates::providers::internal::wire` 的 classifier，保证 decode-then-validate 策略不逐家重写
  （wire.rs:680 注释）。
- **调用方**：driver。`Transport` 消费 `W::Payload`。
- `Decoder`（wire.rs:676）：`classify(frame) -> WireEvent<Self::Event>`、
  `decode(event, out) -> Result<Flow, ProviderError>`、`eof(out)`（默认 `Truncated`）。
- HTTP 传输下 `Payload = Encoded`（wire.rs:37）、`Frame = WireFrame`（来自
  `rig-http/src/http_client/framing.rs`，`:93`，`Text`/`Bytes` 两种）。

### 3.3 Transport — `crates/rig-core/src/driver.rs:212`

```rust
pub trait Transport<W: Wire>: Clone + WasmCompatSend + WasmCompatSync + 'static {
    fn send(&self, payload: W::Payload, exchange: Exchange) -> Opening<W::Frame>;
}
```

- **契约语义**：`send` 打开"对一个 payload 的回复"，什么也没发送，直到 `Opening` 首次被 poll。
- **实现方责任**：传输实现者。HTTP 客户端（`HttpClientExt`）是每个把 `Payload=Encoded`、
  `Frame=WireFrame` 的 wire 的 transport（`driver/http_transport.rs:15` 的 blanket impl）；本地
  runtime/proxy/mock 也可以是 transport。`driver::Local<Op>`（`driver/local.rs:41`）是穿透式
  wire，其 transport 就是本地 runtime 本身。
- **调用方**：driver（`Model::open` 调 `self.transport.send(payload, exchange)`，driver.rs:440）。

### 3.4 Model<W,T> — `crates/rig-core/src/driver.rs:52`

```rust
pub struct Model<W, T = crate::http_client::DynHttpClient> {
    pub wire: W,                    // 发什么、怎么读回复
    pub transport: T,               // 载荷怎么走
    prepared: crate::wire::Prepared,// 上次 prepare 留下的状态
    idle_timeout: Option<Duration>, // 流式回复多久无帧算失败
}
// call(request: impl Into<Request<W>>) -> impl Future<Output = Result<Response<W>, ProviderError>>（+368）
// stream(request) -> Result<Streamed<W::Op>, ProviderError>（+389）
// check(&CompletionRequest) -> Result<(), CheckError>（+128，Completion op 上）
// capabilities() -> Capabilities（+360）
// with_idle_timeout(t)（+95）/ erase(self) -> DynModel<W::Op>（dyn_model.rs:91）
```

- **契约语义**：一个 provider 端点 = wire 绑上一个 transport。两个半场都是公开的：跨模型共享
  transport 就 clone 它；换传输就替换 `transport`。默认 `T = DynHttpClient`（`rig-http` 的擦除
  HTTP 客户端），所以默认传输上 `Model<W>` 成立。
- **W/T 参数**：`W: Wire`，`T: Transport<W>`。`Model<W,T>` 的 `call` 受限于 `W: Wire<Op = Completion>`
  （driver.rs:103）或对应操作。
- **错误**：`ProviderError`；流式 300 秒无帧失败为可重试的 `ProviderError::Stalled`
  （`STREAM_IDLE_TIMEOUT`，driver.rs:69；`with_idle_timeout` 可改）。
- **实现方责任**：没有——它是具体 struct，调用方拼装。
- **调用方**：客户端构造器返回 `Model<XxxWire>`（如 `OpenAI::completion(model)` →
  `Model<OpenAiWire>`，`client/openai.rs:57`）；`.embedding(model, ndims)` →
  `Model<Embeddings>`。嵌入便捷方法 `embed_text` 在
  `crates/rig-core/src/embeddings/embedding.rs:24`（`Model<EmbeddingsWire,T>`）与 `:31`
  （`DynModel<Embedding>`）各一份。

### 3.5 DynModel<Op> — `crates/rig-core/src/driver/dyn_model.rs:81`

```rust
pub struct DynModel<Op: Operation> { inner: Arc<dyn ErasedModel<Op>> }
// call(request: impl Into<Op::Request>) -> impl Future<Output = Result<Op::Response, ProviderError>>（+152）
// stream(request) -> Result<Streamed<Op>, ProviderError>（+170）
// name()/id()/spec()/capabilities()（+127 起）
// DynModel<Completion>::check(&CompletionRequest) -> Result<(), CheckError>（+208）
```

- **契约语义**：把 wire 和 transport 一起擦到操作。`Arc<dyn ErasedModel<Op>>`，`ErasedModel`
  （dyn_model.rs:18，crate 私有）是 `Model` 的 object-safe 镜像；`Model::erase()`（:91）或
  `From<Model<W,T>>`（:98）是入口，消费者收 `impl Into<DynModel<Op>>`。
- **调用方**：`AgentBuilder::new(model: impl Into<DynModel<Completion>>)`（`rig-agent/src/agent/builder.rs:526`）、
  store、`serve::ModelAdapter`（adapters.rs:59）。

### 3.6 Tool — `crates/rig-core/src/tool/contextual.rs:32`

```rust
pub trait Tool: Sized + WasmCompatSend + WasmCompatSync {
    const NAME: &'static str;
    type Args: for<'de> Deserialize<'de> + WasmCompatSend + WasmCompatSync;
    type Output: IntoToolOutput;                 // 任何 owned 可序列化值自动满足
    type Error: std::error::Error + WasmCompatSend + WasmCompatSync + 'static;
    fn description(&self) -> String;
    fn parameters(&self) -> serde_json::Value;   // JSON Schema
    fn annotations(&self) -> ToolAnnotations { ToolAnnotations::default() }  // 可覆盖（+63）
    fn footprint(&self, args: &Self::Args) -> Touches {                      // 0.46 新增（+71）
        Touches::from_annotations(&self.annotations())                       // 默认从 annotations 读
    }
    fn map_error(&self, error: Self::Error) -> ToolExecutionError { ToolExecutionError::from_error(error) }
    fn call(&self, context: &mut ToolContext, args: Self::Args)
        -> impl Future<Output = Result<Self::Output, Self::Error>> + WasmCompatSend;   // 上下文版（+86）
}
```

- **契约语义**：工具作者提供元数据 + 恰好一个执行方法。`call` 取 `&mut ToolContext`。
- **0.46 扩展**：
  - `annotations()` 返回 `ToolAnnotations`（`crates/rig-core/src/completion/request.rs:129`）：
    `title` / `read_only_hint` / `destructive_hint` / `idempotent_hint` / `open_world_hint`
    （MCP 工具注解直读）；每个 hint 不设则取协议默认。`with_annotations`/`read_only()`/
    `destructive()` 等访问器在 request.rs:152 起。
  - `footprint(args)` 返回 `Touches`（`crates/rig-core/src/tool/footprint.rs:27`）：
    `Reads(Scope)` / `Writes(Scope)` / `Independent`；`Scope::Paths(Vec<PathBuf>)` / `Scope::Anything`。
    host 据 `conflicts_with` 判断同一回复里哪些调用可并行、哪些要等（如 read-only 工具默认
    `Reads(Anything)`，其余默认 `Writes(Anything)`，footprint.rs:109 `Default`）。
- **类型错误只在直接调用出现**；擦除派发边界才归一化为 `ToolExecutionError`
  （contextual.rs:47 注释），保留 `?` 与类型化单测。
- **相关**：`ToolEmbedding: Tool`（contextual.rs:94，`embedding_docs`/`context`/`init`，可存进向量库
  RAG 重建）；`DynamicTool`（:151，`new`/`new_with_context`/`with_annotations`/`with_liveness`）；
  `ManagedToolSink`/`ManagedToolToken`（`tool/managed.rs:47/:23`，可刷新远端工具源）。
- **实现方**：工具作者（`#[rig_tool]` derive 直接产出当前 trait 的实现）；运行时用
  `DynamicTool::new_with_context`。

### 3.7 ToolContext — `crates/rig-core/src/tool/context.rs:48`

```rust
#[derive(Default, Clone, Serialize, Deserialize)]
pub struct ToolContext {
    inbound: BTreeMap<String, serde_json::Value>,   // 宿主注入的凭据/配置（类型化，key=ContextValue::KEY）
    result: BTreeMap<String, serde_json::Value>,    // insert_result 发布的宿主侧元数据
    scopes: Vec<Arc<dyn Any + Send + Sync>>,        // 运行时按类型反查（如 ECS Dispatcher），不上线
}
```

- 入站值用 `insert<T: ContextValue>`/`get`/`require`/`remove`；发布元数据用
  `insert_result`/`result`；`scope<T>()` 反查运行时 scope（context.rs:302）。结果元数据可整体取
  `result_context()` → `ToolResultContext`（context.rs:64，纯数据、无入站凭据，进 effect log）。
- 键由 `ContextValue::KEY` 声明（context.rs:177，trait `ContextValue: Serialize + DeserializeOwned +
  'static`），而非 `type_name`——重构、持久化 effect log、换工具链后键仍稳定。
- 事实类型 `FilesRead`/`FilesChanged`/`ExitStatus`/`OutputCut`/`ContentHash` 在
  `tool/facts.rs`（0.46 保留）。

### 3.8 VectorStoreIndex — `crates/rig-core/src/vector_store/mod.rs:152`

```rust
pub trait VectorStoreIndex: WasmCompatSend + WasmCompatSync {
    type Filter: SearchFilter + WasmCompatSend + WasmCompatSync;

    fn top_n<T: DeserializeOwned + WasmCompatSend>(
        &self, req: VectorSearchRequest<Self::Filter>,
    ) -> impl Future<Output = Result<Vec<VectorSearchResult<T>>, VectorStoreError>> + WasmCompatSend;

    fn top_n_ids(&self, req: VectorSearchRequest<Self::Filter>)
        -> impl Future<Output = Result<Vec<VectorSearchIdResult>, VectorStoreError>> + WasmCompatSend;
}
```

- 返回 `VectorSearchResult { score: f64, id: String, document: T }`（mod.rs:173）/
  `VectorSearchIdResult { score, id }`（:184）。
- 请求体 `VectorSearchRequest<F>`（`vector_store/request.rs:23`）：`query`（**文本**，存储内部嵌入）、
  `samples: u64`、`threshold: Option<f64>`、`filter: Option<F>`。`SearchFilter`（request.rs:119）用
  tagless-final 编码，每个后端有专属 `Filter` 类型；`DynamicSearchFilter`（request.rs:309）支持
  serve 层的动态过滤。
- **任何 `VectorStoreIndex` 自动成为名为 `search_vector_store` 的 `Tool`**
  （`impl<T, F> Tool for T where F: SearchFilter<Value = serde_json::Value> + DeserializeOwned,
  T: VectorStoreIndex<Filter = F>`，mod.rs:191）：`Args = VectorSearchRequest<F>`、
  `Output = Vec<VectorSearchResult<Value>>`、`Error = VectorStoreError`。这就是 RAG 能
  `.tool(index)` 的原因，前提是 `Filter` 能用 JSON 值表示。

### 3.9 InsertDocuments — `crates/rig-core/src/vector_store/mod.rs:140`

```rust
pub trait InsertDocuments: WasmCompatSend + WasmCompatSync {
    fn insert_documents<Doc: Serialize + Embed + WasmCompatSend>(
        &self, documents: Vec<(Doc, Vec<Embedding>)>,
    ) -> impl Future<Output = Result<(), VectorStoreError>> + WasmCompatSend;
}
```

- 每个文档至少一个嵌入；`Embed` trait（`embeddings/embed.rs:39`，`embed(&self, &mut TextEmbedder)`）
  承载"取文档文本"（`InsertDocuments` 的 `Doc: Embed` bound 据此）。
- `Embedding { document: String, vec: Vec<f64> }`（`embeddings/embedding.rs:107`）。
- 便捷组装 `flatten_embedded`（mod.rs:125）序列化文档成 JSON 再逐对施加。

### 3.10 Serve（实现面）— `crates/rig-core/src/serve/handler.rs:78`

```rust
pub trait Serve: WasmCompatSend + WasmCompatSync {
    type Family: crate::effect::Served;
    fn descriptor(&self) -> HandlerDescriptor;
    fn key(&self) -> HandlerKey { self.descriptor().key }
    fn serve(&self, kind: EffectKind, dispatch: Dispatch)
        -> impl Future<Output = Reply> + WasmCompatSend;
    fn footprint(&self, kind: &EffectKind) -> Option<Touches> { None }   // 工具 handler 用
    fn check(&self, kind: &EffectKind) -> Vec<UnsupportedOption> { Vec::new() }
}
```

- 处理方实现 `Serve`，`ErasedHandler`（handler.rs:210）擦除后注册进 handler 表。key 家族：
  `model:<label>` / `tool:<name>` / `embed:<label>` / `rerank:<label>` / `retrieve:<label>`
  （`effect/mod.rs:306-330` 的 `model_key`/`tool_key`/`embed_key`/`rerank_key`/`retrieve_key`）。
- **适配器**（`serve/adapters.rs`）：`ModelAdapter<Op>`（:59，`Serve` key=`model_key(label)`）、
  `ToolAdapter<T>`（:395，key=`tool:<name>`，可 `retrievable` 附嵌入描述）、`RetrieveAdapter<I>`
  （:585，key=`retrieve` 或 `retrieve:<label>`）。
- **effect 数据**：`EffectKind`（`effect/mod.rs:631`）六家族——`Completion{request,stream}` /
  `ToolCall{name,args}` / `Embed{inputs}` / `Rerank{request}` / `Retrieve{query}` / `Custom{kind,payload}`
  （**Memory 家族 0.45 已删**，记忆持久化是 rig-memory store 的普通操作）；`EffectFamily`（:193）；
  `Answered`（:765，`Completion`/`ToolResult`/`Embeddings`/`Reranked`/`Documents`/`Custom`）；
  `EffectRecord`（:824）。

## 4. How：一次补全请求穿过契约的变换

```mermaid
sequenceDiagram
    participant Run as 运行时(run loop)
    participant Model as Model&lt;W,T&gt;
    participant Op as W::Op = Completion
    participant Wire as W (wire)
    participant Tr as T (transport)
    Run->>Model: call(CompletionRequest)
    Model->>Op: Operation::prepare(request, describe)（driver.rs:430，拒绝则返回）
    Model->>Op: Operation::fold(&request, &mut call)（:433，产出 ReplyFold）
    Model->>Wire: encode(request, Mode::Unary)（:435，产出 Payload=Encoded）
    Model->>Tr: transport.send(payload, exchange)（:440，Opening）
    Tr-->>Model: Opened (frames)
    Model->>Model: Streamed::finish() 折叠（driver.rs:383）
    Op-->>Model: Response=CompletionResponse
    Model-->>Run: Ok(CompletionResponse) 或 ProviderError
```

"从零实现一个新能力动词"的映射：① 在 rig-core 定义 canonical 请求/响应/错误（serde + thiserror）
→ ② 定义 `Operation`（Request/Event/End/Response/Fold/Emit，`modality_operation!` 或手写）
→ ③ 定义 `Wire`（encode + decoder + reassembler）→ ④ 定义客户端构造器（`http_client!` 宏）
→ ⑤ 若要在 handler 表被调度，包进 `ModelAdapter<Op>`。rerank/transcription 都是这个五步法的
既成范例。

## 5. 边界与坑

- 所有公共 trait 的 `Send/Sync` 都走 `WasmCompatSend/WasmCompatSync`（定义在
  `crates/rig-http/src/wasm_compat.rs:39/:64`，经 rig-core 重导出 `pub use rig_http::wasm_compat`）；
  手写 bound 用裸 `Send` 会在 wasm 目标报错。`WasmBoxedFuture`/`WasmBoxedStream`（wasm_compat.rs:76/:92）
  在 wasm 上退化掉 `Send`。
- `Tool`/`VectorStoreIndex` 要求 `Sized`；`DynamicTool` 覆盖运行时才知道 name/回调的场景，
  `DynModel`/`ErasedHandler` 才做擦除。不要在自定义 API 里 `dyn Tool`。
- `Operation::Event`/`End`/`Response`/`Request` 都要求 `WasmCompatSend + 'static`，`Fold`
  额外 `WasmCompatSend + 'static`——定义新操作时别省这些 bound。
- `VectorSearchRequest` 的查询是**文本**不是向量；嵌入发生在存储内部。需要自带向量的低层 API
  是另一套（`InMemoryVectorStore::from_documents` 接收已嵌入结果，见 05 篇）。
- `Embed` fold 校验向量数与文档数相等、宽度与声明一致（`operation/modality.rs:240`），保序
  zip——乱序即静默脏数据。
- `Wire::encode` 必须纯函数式（只读 `self`/`request`/`mode`）；`encode` 失败是 `EncodeError`，
  一律作为请求失败上报。

## 6. 自检问题

1. 为什么 `Model::call` 能同时服务 completion / embedding / listing？`Op` 是怎么进 `Request<W>`/
   `Response<W>` 别名的？
2. 给 `VectorStoreIndex` 加一个新过滤字段，会影响哪几层（请求类型、自动工具的 JSON Schema、
   `RetrieveAdapter`、伴侣 crate）？
3. `Tool::annotations()` 与 `footprint()` 的默认关系是什么？一个不声明的工具 host 会把它当
   只读还是可写调度？
4. `DynModel<Op>` 相比 `Model<W,T>` 少了什么、多了什么？为什么 `AgentBuilder::new` 收
   `DynModel<Completion>` 而不是具体 wire？
5. 新增"视频生成"能力需要动 rig-core 的哪五处（request/response 类型、Operation、Wire、
   客户端构造器、handler 适配）？