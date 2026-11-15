# 03-01 · OpenAI Provider 深度解剖：配置 + wire 构造器与双路由

> 同步基线：workspace 0.46.0（2026-11 核对）。本文从 0.42 基线全量重写：0.45/0.46
> OpenAI 不再是 `CompletionModel`/`EmbeddingModel` 等 trait 实现，而是「**配置 + wire 构造器**」，
> 产 `Model<W, T>` 值（`crates/rig-core/src/driver.rs`）。事实口径与 00 篇、姊妹库 05-Provider体系说明.md 一致。
> 基目录：`crates/rig-core/src/providers/openai/`，行号均回源码核实，漂移以符号名 grep 为准。

## 1. 定位

OpenAI 是「配置 + wire 构造器」族中最完整的实现，也是 OpenAI 兼容网关（DeepSeek/Groq/Mistral/…）
共享的 wire 基座：两条补全 API（**Chat Completions** 与 **Responses**）由 `OpenAiWire` 双路由选择，
加上嵌入、重排、转录、图像、音频、模型列表、WebSocket，几乎覆盖全部能力面。

```mermaid
flowchart TB
    subgraph CFG["配置（可序列化）"]
        OC[OpenAIConfig<br/>wire.rs :593<br/>api_key:Secret + base_url + dialect + route]
    end
    subgraph CLIENT["http_client! 宏生成"]
        OAI[OpenAI 客户端<br/>client/openai.rs :19<br/>completion/responses/chat/embedding/... ]
    end
    subgraph WIRE["wire 家族"]
        OAW[OpenAiWire 双路由<br/>wire/route.rs :63<br/>routed :82]
        CHAT[Chat wire<br/>wire/chat.rs :41 + ChatDecoder :1171]
        RESP[Responses wire<br/>responses_api/wire.rs]
        MOD[modality wire<br/>Embeddings/Transcriptions/Images/Speech/Rerank/Models/Verify]
    end
    OC --> OAI
    OAI -->|completion(model)| OAW
    OAW -->|Route::Chat| CHAT
    OAW -->|Route::Responses| RESP
    OAI -->|embedding/rerank/transcription/image/audio/list_models/verify| MOD
    subgraph DRV["driver（模型即值）"]
        M[Model W,T<br/>driver.rs :52 / call :368 / stream :389]
    end
    CHAT & RESP & MOD --> M
```

## 2. Why：为什么是「配置 + wire 构造器」而不是 trait 实现

- **无 vtable、无运行时探测**：每个操作是 `Operation` 标记类型，缺能力 = 没有那个 wire 构造方法，编译期可见。
  换 OpenAI 兼容厂商 = 换一个 `Dialect` 常量 + 配置，业务代码拿同一个 `Model<W>` 零改动。
- **OpenAI 同时维护两代补全 API**：Chat Completions（`/chat/completions`，行业事实标准，也是十几家兼容厂商复用的协议）
  与 Responses（`/responses`，新有状态/内置工具协议，支持 WebSocket）。请求体、事件流、工具形态都不同，
  无法用一个类型的 flag 表达。Rig 用 `OpenAiWire` 双路由：配置、catalog 行、模型 hook、方言默认四级裁决。
- **凭据不打码即泄**：`OpenAIConfig.api_key: Secret`（`crate::wire::Secret`）——`Debug`/序列化恒为 `[redacted]`。
- **请求/响应转换在 wire 里**：`Operation::prepare` + `Wire::encode` 把 `CompletionRequest` 编成该家字节；
  回包按帧解码为块模型事件。**不要添加真实 API 不存在的字段**（仓库规则）。

## 3. What：模块树与类型

`mod.rs:26-52`：

```
providers/openai/
├── mod.rs                       # PROVIDER_NAME="openai"(:24)、pub use 汇总、sanitize_schema(:58)
├── completion/mod.rs            # 模型常量 GPT_5_6(:46)/GPT_5_2(:70)/GPT_5(:80)/O3(:104)/GPT_4O(:89)
├── embedding.rs                 # TEXT_EMBEDDING_3_* 常量(:6-10)、EmbeddingResponse
├── extension/{mod,chat,responses}.rs  # OpenAiExt(:44) 键入请求选项 OpenAiOptions(:67)/OpenAiExtras(:255)
├── options.rs                   # (pub(crate)) 选项合并
├── responses_api/{mod,streaming,websocket,wire}.rs  # Responses 面（含 history_tests）
├── transcription.rs             # WHISPER_1(:14)、TranscriptionResponse
├── image_generation.rs          # feature=image
├── audio_generation.rs          # feature=audio
├── wire.rs                      # Dialect/Quirks/OpenAIConfig(:593)/Route 再导出、SubRoute(:53)
└── wire/
    ├── auth.rs                  # Auth/AuthAlternative/CallerIdentity、default_user_agent
    ├── chat.rs                  # Chat wire(:41)、ChatDecoder(:1171)、ChatEvent
    ├── chat/{document,finish,reported}.rs  # 流折叠文档、finish_reason、上报
    ├── dialects.rs              # OPENAI(:33) 等 25 个 Dialect 常量、by_name
    ├── dto.rs                   # 流式 provider 对象片段合并
    ├── modality.rs              # Embeddings/Transcriptions/Images/Speech/Rerank/Models/Verify wire
    ├── route.rs                 # Route(:41)/OpenAiWire(:63)/routed(:82)/OpenAiEvent/OpenAiDecoder
    └── 各 tests.rs
```

**模型常量**（completion/mod.rs）：`GPT_5_6:46`、`GPT_5_5:58`、`GPT_5_2:70`、`GPT_5_1:77`、`GPT_5:80`、
`O3:104`、`GPT_4O:89`；嵌入常量 `embedding.rs:6-10`；`WHISPER_1`（transcription.rs:14）；
`DALL_E_*`/`GPT_IMAGE_*`（image_generation.rs）；`TTS_1/TTS_1_HD`（audio_generation.rs）。

**端点方言**：`Dialect` 常量（wire/dialects.rs，`OPENAI` :33，base_url/key_env/quirks 全在一处），**注册制**：
`Dialect::serialize` 只写注册名（`internal::named_dialect`），未注册或被改的 dialect 持久化即报错。
OpenAI 族 25 个 dialect（`registry.rs` `OPENAI_DIALECTS`：OPENAI/AZURE/DEEPSEEK/GROQ/HYPERBOLIC/MIRA/PERPLEXITY/TOGETHER/HUGGINGFACE/LLAMACPP/MISTRAL/OPENROUTER/VENICE/DOUBLEWORD/ZAI/ZAI_CODING/MINIMAX/MINIMAX_CHINA/MOONSHOT/MOONSHOT_CHINA/XIAOMIMIMO/COHERE/OLLAMA/OPENCODE/OPENCODE_GO）。

## 4. How

### 4.1 配置与客户端（配置 → wire 构造器）

`http_client!` 宏（`client/macros.rs`）生成 `struct OpenAI { config: OpenAIConfig, http: DynHttpClient }`，
提供 `config()`、`Config::connect(self, http)`（挂任意 `HttpClientExt`）、`Config::client()`（reqwest 共享传输）。
客户端能力方法（`client/openai.rs`）：

```rust
OpenAI::new("sk-...");                        // :43（feature reqwest）
OpenAI::from_env()?;                          // :51 读 OPENAI_API_KEY / OPENAI_BASE_URL
client.completion(model) -> Model<OpenAiWire> // :57 按配置/目录路由 Chat|Responses
client.responses(model)  -> Model<Responses>  // :62 POST /responses
client.chat(model)       -> Model<Chat>       // :67 Chat Completions
client.embedding(model, ndims) -> Model<Embeddings> // :72
client.rerank(model)     -> Model<Rerank>     // :77
client.transcription(model)    -> Model<Transcriptions> // :82
client.image_generation(model) -> Model<Images>  // :89（feature image）
client.audio_generation(model) -> Model<Speech>  // :96（feature audio）
client.list_models().await?;                  // :101 模型列表
client.verify().await?;                       // :112 打 VERIFY_PATH 验凭据
```

`OpenAIConfig`（wire.rs:593，字段 `api_key:Secret / base_url / dialect / route / api_version / auth / …`）：
`new`（:642）/`with_key`（:648）/`from_env`（:681）/`from_env_with`（:692）/`with_route`；
wire 构造器在 wire.rs:834（`chat`）与 wire/modality.rs:236-270（embedding/rerank/transcription/models/verify/image/audio）。

调用面（详见 02-02 篇）：`model.call(CompletionRequest)` → `CompletionResponse`（driver.rs:368）；
`model.stream(..)` → `Streamed<Op>`（driver.rs:389，可 `finish()` 折叠）；`model.erase()` → `DynModel<Op>`。
流式 300 秒无帧失败为可重试 `ProviderError::Stalled`（`STREAM_IDLE_TIMEOUT`，driver.rs:69，`with_idle_timeout` :95 可改）。

### 4.2 OpenAiWire 双路由（Chat Completions vs Responses）

`OpenAiWire`（wire/route.rs:63，`enum { Chat(Chat), Responses(Responses) }`）是补全的**路由 wire**。
`OpenAiWire::routed`（:82）选择序：

1. 配置 `with_route`（wire.rs:807 附近）显式指定；
2. dialect `routes_by_catalog`（OpenCode/Copilot）时读 catalog 行（`catalog_route` :50，按 models.dev 的 npm/shape）；
3. dialect 的模型 hook（`quirks.hooks.model_route`）；
4. dialect 默认 `completion_route`（OpenAI/xAI/ChatGPT 是 `Route::Responses`，其余兼容网关是 `Chat`，wire.rs:814）。

`impl Wire for OpenAiWire`（:196）`type Op = Completion`，`OpenAiDecoder`/`OpenAiEvent` 在 route.rs；`Chat` 与
`Responses` 各自是独立 `Wire`（`Chat` :chat.rs:728、`Responses` :responses_api/wire.rs:115），可被直接 `client.chat()`/`client.responses()` 选用。

### 4.3 请求/响应转换：CompletionRequest → OpenAI 请求

- **Chat 面**：`Chat` wire 的 `encode`（chat.rs:728+）用 `internal::object`/`set_fields`/`WireIds` 把
  `CompletionRequest` 编成 `/chat/completions` 请求体；消息 `Message → Vec<Message>` 转换与工具定义、参数合并
  都在 wire/chat.rs。结构化输出清洗走 `openai::sanitize_schema`（mod.rs:58）→ `internal::schema::sanitize_schema`
  （`strip_ref_siblings + inject_empty_properties`）；strict 工具在 `sanitize_tool_schema`（mod.rs:76）按
  `quirks.strict_schema`（OpenAi/DeepSeek）分派。
- **Responses 面**：`Responses::encode`（responses_api/wire.rs:136）→ `responses_request`（responses_api/mod.rs:421）
  把 `CompletionRequest` 编成 `/responses` 请求体：`input_image`/`input_file`/`input_text` 内容 parts
  （mod.rs:42-96）、工具 result output（:100）、custom tool call、缓存点 `boundary`（:351）。
  Codex 网关只回答事件流（`ResponsesContract::Codex`，wire.rs:146 附近强制流式）。
- **provider 键入选项**：`OpenAiExt`（extension/mod.rs:44）`key = "openai"`；`OpenAiOptions`（:67）三 section——
  `"*"` 共享（`OpenAiShared`，`store` :224）、`"openai.chat"`（`ChatOptions`）、`"openai.responses"`（`OpenAiResponsesOptions`）。
  `OpenAiExtras`（:255）解析回包 typed extras（reasoning/effort、phases、service_tier…）。

### 4.4 流式：SSE 事件映射、unfinished tool call 语义、reasoning

**Chat 流**：`Chat` wire 的 decoder 是 `ChatDecoder`（wire/chat.rs:1171，`impl Decoder` :1834）。
SSE 帧 `chat.completion.chunk`/`[DONE]`（:1061-1065）按 `ChatEvent` 折叠进 `ChatCompletion` document
（wire/chat/document.rs:32），chunk `delta` 折叠进 `message`：文本追加、tool call 按 `index` 合并 `arguments` 追加、
`reasoning_details`/`thinking_blocks` 合并（document.rs:5-8）。**unfinished tool call 语义**：流关闭时
（`[DONE]` 或 dialect 无 sentinel 的 finish reason，chat.rs:1712-1732）"flush the calls the provider delivered"；
一个 `finish_reason: Length` 截断的调用、或其参数未写完的调用会被判为未完成，进回包
`CompletionResponse::with_unfinished_calls`（`crates/rig-core/src/completion/request.rs:478`，
`unfinished_calls()` :455 列出）。reasoning 输出经 `reasoning_content`/`reasoning_details` 折叠为
`AssistantContent::Reasoning`（chat/history_tests.rs 大量用例，如 Mistral `thinking_blocks` 认作 reasoning :118）。

**Responses 流**：`ResponsesEvent`（responses_api/streaming.rs:71，`Frame/Whole/Failure/Sentinel`）由
`classify_responses_payload`（:115）分帧（`[DONE]`→Sentinel、带 `type` 的 tagged 帧、无 type 的 whole/error 信封）；
lifecycle 事件 `response.created/queued/in_progress/completed/failed/incomplete`（`is_lifecycle_event` :62）。
`ResponsesDecoder`（:392，`impl Decoder`）逐 `output_item` 事件（`:680 write_one_output_item`）产出流；
reasoning 经 `response.reasoning_summary_text.delta`/`response.reasoning_text.delta`（:727-730）折叠，
done item 合并进已 streamed（:604-641）。流关闭时未完成调用："A call never done shows what streamed, in a turn
that fails"（:856）——未 done 的调用保留其已 streamed 参数，作为未完成调用进 `unfinished_calls`。

```mermaid
sequenceDiagram
    participant U as 用户
    participant M as Model W,T (driver.rs:52)
    participant W as Chat/Responses wire
    participant D as Decoder (ChatDecoder/ResponsesDecoder)
    participant F as internal::wire 帧分类
    U->>M: stream(CompletionRequest)
    M->>W: Wire::encode → POST /chat/completions 或 /responses
    W-->>M: SSE 帧字节流
    M->>D: 驱动逐帧
    D->>F: classify_*（Known/Unknown/Corrupt）
    F-->>D: 已知帧 → 完整类型解码
    D->>D: 折叠进 document（delta 追加、tool_calls 按 index 合并、reasoning_details 合并）
    D-->>M: StreamEvent 块模型流（BlockStart/Delta/End）
    M-->>U: Streamed Op（可 finish() 折叠为 CompletionResponse）
    Note over D: 流关闭：未 done 调用保留已 streamed 参数 → reply.unfinished_calls()
```

### 4.5 WebSocket 会话（0.46 增量）

`responses_api/websocket.rs`（feature `websocket` + native 目标）：
- `ResponsesWebSocketSessionBuilder`（:207）、`ResponsesWebSocketSession`（:300，顺序会话，自动 response-ID chaining，
  完成/未完成响应更新链，除非请求自带 `previous_response_id`）；
- `cache_key`（:260）作为**握手 session id**：`websocket_request` 把 `GenerationOptions::cache_key` 等价键
  经 dialect 的 session header（`wire.rs:423` 附近）在 handshake 发送，重连共享同一 session；没有则每次连接新 id
  （`wire/websocket/tests.rs:340-341` 验证）；
- 建连 `connect`（:271）/`connect_with`（:278），`warmup`（:512，`generate:false` 预热），`completion`（:531）；
- 错误保留：握手失败读 `OPENAI.request_id_header`（`x-request-id`，:36-37），`from_transport_error(...).with_provider_request_id(...)`（:914-917）。

### 4.6 其余能力（全部复用 wire 构造器）

| 能力 | 接线 | wire |
|------|------|-------------|
| 嵌入 | `client.embedding`（openai.rs:72）→ `Embeddings`（wire/modality.rs:424）+ `EmbeddingsDecoder`（:553） | `OpenAIEmbeddingsCompatible` 兼容族 |
| 重排 | `client.rerank`（openai.rs:77）→ `Rerank`（modality.rs:1443） | OpenAI 有 rerank 端点 |
| 转录 | `client.transcription`（openai.rs:82）→ `Transcriptions`（modality.rs:680），路径 `/audio/transcriptions` | transcription.rs |
| 图像（`image`） | `client.image_generation`（openai.rs:89）→ `Images`（modality.rs:857），`/images/generations` | image_generation.rs |
| 音频（`audio`） | `client.audio_generation`（openai.rs:96）→ `Speech`（modality.rs:1109），`/audio/speech` | audio_generation.rs |
| 模型列表 | `client.list_models`（openai.rs:101）→ `Models`（modality.rs:1281），`GET /models`；dialect hook 可换 listing | modality.rs |
| 验凭据 | `client.verify`（openai.rs:112）→ `Verify`（modality.rs:1594），401/403 → `ProviderError::InvalidAuthentication` | modality.rs |

### 4.7 错误与观测保留（0.46）

- OpenAI 错误响应 → `ProviderResponseError`（`crates/rig-core/src/provider_response.rs:15`，字段含
  `status/body/provider_request_id/headers/code/transient/refusal/route`）——status/body/headers/request-id 全保留，
  0.46 加 `code`（如 `rate_limit_exceeded`，responses_api/websocket/tests.rs:70）、`transient`、`refusal`、`route`。
  挂 `ProviderError::ProviderResponse`/`InvalidAuthentication`（`crates/rig-core/src/error.rs:282`）。
  request-id 读取：`dialect.request_id_header`（wire/dialects.rs:33，OpenAI=`x-request-id`）经
  `driver::http_transport::request_id_from`（responses_api/websocket.rs:915）。
- **`RateLimits::from_headers`（0.46 新增）**：`crates/rig-core/src/error/rate_limits.rs:103` 读 OpenAI/Groq 的
  `x-ratelimit-*-requests|tokens`、Anthropic `anthropic-ratelimit-*`、OpenRouter `x-ratelimit-*`、IETF `ratelimit-*`
  （rate_limits.rs:35-67），读时不动时钟。重试表见 07 篇。

## 5. 调用关系图（一次 Chat 流式补全）

```mermaid
sequenceDiagram
    participant U as 用户
    participant C as OpenAI client (http_client! 宏)
    participant W as OpenAiWire::Chat
    participant D as ChatDecoder
    participant H as HttpClientExt
    U->>C: completion(GPT_5_2)
    C->>W: OpenAiWire::routed → Route::Chat
    U->>W: stream(CompletionRequest) 经 Model
    W->>H: encode → POST /chat/completions (SSE)
    H-->>D: SSE 帧（chat.completion.chunk / [DONE]）
    D->>D: classify_* + delta 折叠 + tool_call 按 index 合并
    D-->>U: Streamed Completion（finish() 折叠为 CompletionResponse）
```

## 6. 测试布局

- **内联单测**：`openai/tests.rs`、`wire/tests.rs`、`wire/chat/tests.rs`（+ history_tests/hard_case_tests/request_tests）、
  `wire/route/tests.rs`、`responses_api/tests.rs`（+ history_tests）、`responses_api/streaming/tests.rs`、
  `responses_api/websocket/tests.rs`、`extension/tests.rs`、`embedding/tests.rs`、`transcription/tests.rs` 及各 modality tests.rs。
- **cassette 回归**：`crates/rig-cassette/tests/providers/openai/`（`support.rs` + `cassette/` 按主题 yaml +
  `live/` 真实 API）；fixture 在 `crates/rig-cassette/fixtures/cassettes/openai/`（每用例一目录）。
- 回放默认无需 key：`RIG_PROVIDER_TEST_MODE=record` 录制 + `OPENAI_API_KEY`，录制会 scrub 敏感字段（见 08 篇）。

## 7. 边界与坑

- 默认 `OpenAI::completion(model)` 走 **Responses** 面（dialect 默认路由）；需要 Chat 协议（或兼容厂商）用
  `client.chat()` 或 `with_route(Route::Chat)`。
- Responses 与 Chat 的请求体、工具调用、reasoning、usage 形状不同，wire 代码不可互换。
- WebSocket 面需要 `websocket` feature + native（非 WASM）目标。
- OpenAI 的 rerank 是独立端点；不能给不支持该端的方言接 wire。
- `store` 语义（0.46）：`Responses::with_store(false)` 时每请求**都不发 store**，而回放推理走密文
  （responses_api/wire.rs:73-80）；`OpenAiOptions::store`（extension/mod.rs:123）走共享 `"*"` section 每请求发送。

## 8. 自检问题

1. 默认 `OpenAI::completion(model)` 走哪条 API？`OpenAiWire::routed` 的裁决顺序是什么？
2. DeepSeek/Groq 这类兼容厂商复用的是 OpenAI 的哪个层？它们需要自己写 HTTP/SSE 代码吗？
3. Chat 流的 unfinished tool call 是如何判定的？什么情况下一个 streamed 调用进 `reply.unfinished_calls()`？
4. `Responses::with_store` 与 `OpenAiOptions::store` 各起什么作用？为什么 WebSocket 的 `cache_key` 是握手 session id？
5. OpenAI 错误响应中的 request-id 和 rate-limit 头分别经哪个函数读取？