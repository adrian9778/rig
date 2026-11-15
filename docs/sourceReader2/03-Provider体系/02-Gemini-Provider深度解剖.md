# 03-02 · Gemini Provider 深度解剖：双 API 面 + 三条传输

> 同步基线：workspace 0.46.0（2026-11 核对）。本文从 0.42 基线全量重写：0.45/0.46
> Gemini 不再是 `Provider` 值 + `CompletionModel<T>` trait 实现，而是「**配置 + wire 构造器**」，
> 产 `Model<W, T>` 值（`crates/rig-core/src/driver.rs`）。`GeminiConfig`（`gemini/mod.rs:67`）
> 是唯一配置，两代 API（**GenerateContent** 与 **Interactions**）+ 嵌入 + 转录 + 图像 +
> 语音 + 显式缓存 + 模型列表各是一个 wire 构造方法。事实口径与 00 篇、03-01 篇、
> 姊妹库 05-Provider体系说明.md 一致。基目录：`crates/rig-core/src/providers/gemini/`，
> 行号均回源码核实，漂移以符号名 grep 为准。

## 1. 定位

Gemini 与 OpenAI（03-01）是同一「配置 + wire 构造器」模式下的另一种 API 形态：
一个 `GeminiConfig`（`api_key: Secret` + `base_url`），REST 面把 key 放进 **`x-goog-api-key` 头**（0.46 起
不再走 query 串），两代协议共用同一个 API root，gRPC/Vertex 是同模型不同传输。

```mermaid
flowchart TB
    subgraph CFG["配置（可序列化）"]
        GC[GeminiConfig<br/>mod.rs :67<br/>api_key:Secret + base_url]
    end
    subgraph CLIENT["http_client! 宏生成"]
        G[Gemini 客户端<br/>client/gemini.rs :20<br/>completion/interactions/embedding/<br/>transcription/image/audio/cached_contents/... ]
        CG[Caching transport<br/>client/gemini_caching.rs :78<br/>自动显式缓存]
    end
    subgraph WIRE["wire 家族（每个能力一个）"]
        GC2[GenerateContent<br/>completion.rs :56<br/>REST /v1beta]
        IX[Interactions<br/>interactions_api/mod.rs :121<br/>REST /v1beta/interactions]
        IRES[InteractionResume<br/>interactions_api/mod.rs :303<br/>GET 读/续流]
        EM[Embeddings<br/>embedding.rs :40]
        TR[Transcriptions<br/>transcription.rs :80]
        IMG[Images<br/>image_generation.rs :248]
        SP[Speech<br/>audio_generation.rs :319]
        CC[CachedContents<br/>cached_content.rs]
        ML[Models / InteractionsModels / VerifyKey<br/>model_listing.rs :116/:155/:212]
    end
    subgraph DRV["driver（模型即值）"]
        M[Model W,T<br/>driver.rs :52 / call :368 / stream :389]
    end
    GC --> G
    G -->|completion| GC2
    G -->|interactions| IX
    G -->|interaction / interaction_resumed| IRES
    G -->|embedding| EM
    G -->|transcription| TR
    G -->|image_generation| IMG
    G -->|audio_generation| SP
    G -->|cached_contents| CC
    G -->|list_models / verify| ML
    GC2 -.caching(&book).-> CG
    GC2 & IX & IRES & EM & TR & IMG & SP & CC & ML --> M
    subgraph OTHER["树外传输（独立 crate，同模型不同传输）"]
        GRPC[rig-gemini-grpc<br/>tonic gRPC]
        VX[rig-vertexai<br/>GCP ADC]
    end
    GRPC -.复用 GenerateContentDecoder 解码.-> GC2
    VX -.读 request_body 转 SDK.-> GC2
```

## 2. Why：Gemini 特有的设计压力

1. **两代协议并存**：`generateContent`/`streamGenerateContent`（`/v1beta/models/{model}:…`）是
   事实标准的多模态补全协议；`/v1beta/interactions` 是新的有状态步骤（step）协议，支持按
   `event_id` 断点续传（`StreamCursor`）。两套请求体、事件流、工具形态都不同，Rig 用两个独立 wire
   （`GenerateContent` 与 `Interactions`）表达，而不是一个类型的 flag。
2. **一个端点多种任务**：图像生成、音频转录都打 `generateContent`（只是 part 的模态不同），
   文本转语音打 Interactions 端点（`Speech`，`audio_generation.rs:387`）——所以转录是
   `Transcriptions` wire（`transcription.rs:80`）而非独立协议，图像是 `Images` wire（`image_generation.rs:248`）。
3. **缓存内容是计费资源且有生命周期**：`cachedContents` 必须能 create/get/list/update/delete，
   `CachedContents` wire 是一等模型（`client.cached_contents()`，client/gemini.rs:79）；0.46 还加了
   **`Caching` transport**（client/gemini_caching.rs:78），按 `CacheBook` 决策自动建/用/退显式缓存。
4. **gRPC 与 Vertex 是同模型不同传输**：`completion.rs` 的 `request_body` 刻意
   `pub`（completion.rs:431）——REST wire 发它，Vertex AI 与 gRPC wire 读它转成 SDK/protobuf
   请求（completion.rs:413-416 注释；rig-gemini-grpc/lib.rs:11-13 同口径），解码则三传输共享
   `GenerateContentDecoder`（streaming.rs:47），避免重写 chunk/工具桥逻辑。
5. **凭据不打码即泄**：`GeminiConfig.api_key: Secret`（`crate::wire::Secret`）——`Debug`/序列化
   恒为 `[redacted]`。key 只进 `x-goog-api-key` 头，不进 URI（mod.rs:94-96 注释），代理、
   trace、错误日志都不会带 key。

## 3. What：文件与模块树（mod.rs:16-31）

```
gemini/
├── mod.rs(144)            # 模块树；GeminiConfig :67、BASE_URL :57、API_KEY_ENV :60、
│                          #   request() :97（x-goog-api-key 头）、wire 构造器 :113/:118
├── completion.rs(922)     # GenerateContent 面：PROVIDER_NAME :51、GenerateContent :56、
│                          #   encode :177、request_body :431、ThoughtReplay :87
├── streaming.rs(414)      # GenerateContentDecoder :47（REST/Vertex/gRPC 共享）
│   ├── document.rs(230)   # 流折叠文档
│   └── grounding.rs(240)  # grounding/recitation 引用映射
├── interactions_api/
│   ├── mod.rs(750)        # Interactions wire :121、InteractionResume :303、create_request_body :496
│   ├── streaming.rs(665)  # InteractionsDecoder :126、StreamCursor :55、usage_of :154
│   │   └── document.rs    # Interaction 折叠文档 :49
│   └── history_tests.rs / tests.rs
├── embedding.rs(163)      # Embeddings wire :40（batchEmbedContents）
├── transcription.rs(172)  # Transcriptions wire :80（generateContent 读文本）
├── image_generation.rs(304)# Images wire :248（feature image）、ImageOptions :71
├── audio_generation.rs(448)# Speech wire :319（feature audio）、Script :208、format_of :306
├── cached_content.rs(602) # CachedContents 显式缓存、CacheExpiry :66、on_handle :47
├── caching.rs(1093)       # CacheBook/AutoCache 自动缓存决策（纯数据）
├── model_listing.rs(272)  # Models :116 / InteractionsModels :155 / VerifyKey :212
├── options.rs(340)        # Route（Rest/Vertex/Grpc）:20、typed 选项映射
├── extension.rs(1281)     # GeminiExt :39、GeminiOptions :63、GeminiExtras
└── 各 tests.rs（completion/tests.rs、streaming/tests.rs、caching/tests.rs 等）
```

**模型常量**：补全在 `completion.rs:16-28`（`GEMINI_3_8_FLASH:16`、`GEMINI_3_1_FLASH_LITE_PREVIEW:18`、
`GEMINI_3_FLASH_PREVIEW:20`、`GEMINI_2_5_PRO_PREVIEW_06_05:22`、`GEMINI_2_5_PRO_EXP_03_25:24`、
`GEMINI_2_5_FLASH:26`、`GEMINI_2_0_FLASH:28`）；嵌入 `EMBEDDING_001:20`/`EMBEDDING_004:22`（embedding.rs）；
图像 `GEMINI_NANO_BANANA_2_1:39`…`GEMINI_2_5_FLASH_IMAGE:47`（image_generation.rs，mod.rs:41-45 再导出）；
语音 `GEMINI_3_8_FLASH_TTS:46`/`GEMINI_3_8_FLASH_LITE_TTS:48`（audio_generation.rs，mod.rs:35-36 再导出）；
Deep Research agent `DEEP_RESEARCH_PREVIEW_04_2026:35`/`DEEP_RESEARCH_MAX_PREVIEW_04_2026:38`（interactions_api/mod.rs）。
`PROVIDER_NAME = "gcp.gemini"`（completion.rs:51，两个面共用，mod.rs:54 再导出）。

## 4. How

### 4.1 配置与客户端（配置 → wire 构造器）

`http_client!` 宏（`client/macros.rs`）生成 `struct Gemini { config: GeminiConfig, http: DynHttpClient }`
（client/gemini.rs:20-25），提供 `config()`、`Config::connect(self, http)`（挂任意 `HttpClientExt`）与
`Config::client()`（reqwest 共享传输）。客户端能力方法（`client/gemini.rs`）：

```rust
Gemini::new("AIza…");                       // :32（feature reqwest）
Gemini::from_env()?;                        // :39 读 GEMINI_API_KEY（mod.rs:60）
client.completion(model)      -> Model<GenerateContent> // :44 面一
client.interactions(model)    -> Model<Interactions>    // :49 面二
client.embedding(model, ndims) -> Model<Embeddings>     // :55 ndims 缺省按模型定
client.transcription(model)   -> Model<Transcriptions>  // :60
client.image_generation(model) -> Model<Images>         // :67（feature image）
client.audio_generation(model) -> Model<Speech>         // :74（feature audio）
client.cached_contents()      -> Model<CachedContents>  // :79 显式缓存资源
client.interaction(id)        -> Model<InteractionResume> // :86 读一次
client.interaction_resumed(id, last_event_id)            // :92 断点续流
client.list_models().await?;   // :105 模型列表（翻页到底）
client.verify().await?;         // :111 打 GET /v1beta/models 验凭据，401/403 → InvalidAuthentication
```

`GeminiConfig`（mod.rs:67，字段 `api_key: Secret` / `base_url: String`，`deny_unknown_fields`）：
`new`（:76，默认 `BASE_URL`）、`from_env`（:84，读 `GEMINI_API_KEY`，走 `env::required`）、
`with_base_url`（:89，代理/区域端点）。**认证方式（0.46）**：`request(method, path)`（mod.rs:97-107）
构造 `http::Request`，key 经 `internal::credential_header(builder, "x-goog-api-key", …)`（mod.rs:110
`API_KEY_HEADER`）放进**头**，不进 URI——key 留在请求的 `Debug` 与错误日志之外，坏 key 到 `body()`
才失败。gRPC 面同口径：`ApiKeyInterceptor`（rig-gemini-grpc/src/auth.rs:14-23）把 key 作为
`x-goog-api-key` metadata 附在每个请求上（另加 `x-goog-api-client`）。

**调用面**（详见 02-02 篇）：`model.call(CompletionRequest)` → `CompletionResponse`（driver.rs:368）；
`model.stream(..)` → `Streamed<Op>`（driver.rs:389，可 `finish()` 折叠）；`model.erase()` → `DynModel<Op>`。
流式 300 秒无帧失败为可重试 `ProviderError::Stalled`（driver.rs:69，`with_idle_timeout` 可改）。

### 4.2 GenerateContent 面（completion.rs）

`GenerateContent`（completion.rs:56）字段：`provider: GeminiConfig` / `model: String` /
`cached_content: Option<String>` / `thought_replay: ThoughtReplay`（默认 `All`，:87）/
`facts: ModelFacts`。`impl Wire for GenerateContent`（:161）：`type Op = Completion`、
`type Event = GenerateContentChunk`（super::streaming:37）、`type Decoder = GenerateContentDecoder`。

`encode`（:177-216）按 `Mode` 二选一：

| 模式 | 路径 | 帧 | 说明 |
|------|------|-----|------|
| `Mode::Unary` | `POST /v1beta/models/{model}:generateContent`（:198） | `Framing::Whole` | 整包 JSON |
| `Mode::Streaming` | `POST /v1beta/models/{model}:streamGenerateContent?alt=sse`（:200） | `Framing::Sse` | SSE 流 |

`alt=sse` 是流式与非流式的唯一 URL 差异（:195-196 注释）：不带它，流式拿到的是一整个 JSON 数组。
请求体由 `request_body`（:431）经 `request_params` 三层合并（wire 自身编码 → mapped typed options →
`additional_params`），`cachedContent` 句柄经 `Rewrite::GeminiCachedContent`（:447-449）注入，与
`with_cached_content` 一样校验（:447 注释）：同一字段设两次会拒绝（system instruction 两次、
tool choice 两次，base :485-503）。

**请求体形状**（`base`，completion.rs:455-533）：`contents`（历史，:512）、`generationConfig`
（`responseMimeType`/`responseJsonSchema`/`temperature`/`maxOutputTokens`，:471-476）、
`safetySettings: null`、`toolConfig`（tool choice 映射，:514-517，`calling_config` :559）、
`systemInstruction`（system 消息折叠成前导指令，:513；`later_system` 返回 `Leading`，:259-261）、
`tools`（functionDeclarations，:504-511）。未设字段发 `null`（与录制的请求拼法一致，:424-425 注释）。

**消息→contents**（`contents`，:579-631）：user 消息的 functionResponse 与其它 part 分 content 发
（:593-613，"Gemini 对共享 content 的文本+工具响应回答得差"，:573-578 注释）；调用与响应在
`requires_tool_call_id(model)`（:338，Gemini 3+ / claude / gpt-oss）时带 `WireIds` 拼的 id。
**assistant block→part**（`assistant_part`，:750-799）：`Replay::Item`（原样发 provider item）时，
非取 id 的模型删 `id`（:760-762），非 base64 的 `thoughtSignature` 删掉（:763-771，"Gemini 因非
base64 签名拒绝整个请求"）；重建的 ToolCall 在 Gemini 3 上带占位签名
`skip_thought_signature_validator`（:789，"Gemini 3 拒绝没有签名的调用"）。

**tool call / function calling 处理**：

- 请求侧：`functionDeclarations` 用 `parametersJsonSchema` 承载完整 JSON Schema（`declaration`，:538-545）；
  调用 id 槽位 `CALL_ID_SLOT = "/functionCall/id"`（:304），签名槽位 `BLOB_SLOTS = ["/thoughtSignature"]`（:308）。
- 响应侧：`GenerateContentDecoder::part`（streaming.rs:293-369）对 `functionCall` part 开一个
  `Block::Call { id, name }`（streaming.rs:327-340），`args` 缺失时补 `"{}"`（Proto3 JSON 省略空 Struct，
  :334-337），无名调用记 warn 并丢弃（:330-332）。
- 历史回放：`ThoughtReplay::All`（默认）重发所有 `thoughtSignature`；`CurrentTurn` 只重发最新 user
  消息之后的签名，`drop_finished_signatures`（:144-159）删掉已完成轮的签名（:74-85 注释给出实测
  token 节省：30 轮对话省 42%，配合自动缓存省 83%）。

### 4.3 响应解码与流式（streaming.rs）

`GenerateContentChunk`（streaming.rs:37）是 REST chunk 的透明 Map 包装。`GenerateContentDecoder`
（:47）同时实现两个 `Decoder`：

1. `Decoder<'id, Completion>`（:79）——REST/Vertex 传输喂帧：`classify`（:82）用
   `internal::wire::classify_marker_keyed_frame` 按 `RECOGNIZABLE_CHUNK_KEYS`
   （`candidates`/`usageMetadata`/`promptFeedback`/`error`，:30）分帧；ID-only 元数据帧单独识别
   （`is_analysis_only`，:373-384），避免误判成截断尾。
2. `Decoder<'id, Completion, GenerateContentChunk>`（:197）——gRPC 传输把每回包**转译一次**成 REST
   chunk 直接喂入（completion.rs:4-5 注释：三传输共享本解码器）。

`decode`（:93-186）逐 chunk：

- `responseId`/`modelVersion` 只记录变化值（telemetry，:106-118）；
- `usageMetadata` → `out.usage(usage_of(&usage))`（:119-123，`usage_of` :894-914：input 含
  `toolUsePromptTokenCount`、output 含 `thoughtsTokenCount`，缺省计 0）；
- **错误保留**：chunk 带 `error` 键 = 带内中止，`ProviderError::from_provider_body`（:124-127，
  error.rs:417）把原始 body 原样保留；`promptFeedback.blockReason` → `blocked_prompt_error`
  （:129，completion.rs:816-854：SAFETY/BLOCKLIST/PROHIBITED_CONTENT/IMAGE_SAFETY/MODEL_ARMOR/
  JAILBREAK 判 `refusal`（恒不可重试），其余判 `transient`）；
- `candidates[0]` 非对象 / `candidates` 非数组 → `malformed`（ProviderError::Response，:387-389）；
- `finishReason` last-one-wins（:145-152，未知枚举值按数字拼 `FINISH_REASON_{n}`）；
- part 逐个进 `part()`（:163-166，:293-369）：text/thought part 续写同 kind 的 open block，签名 part
  并入前块或留给后块（:290-292 注释）；`functionCall` → Call block；`inlineData` 图像 → Image block
  （:341-354）；不识别的 part → Opaque（replay=true，:368）。
- **结束语义**：Gemini 在 EOF 结束而非首个 finish reason（hosted-tool 轮可能报中间 finish reason），
  所以失败/ContentFilter 之外的 reason 才 `end`（:179-185），`eof`（:190）兜底调 `end`（:220-241）：
  无 finish reason → `ProviderError::Truncated`；否则 flush 引用（grounding/recitation，:225-230）
  与 usage，`out.end(Finish)`。

```mermaid
sequenceDiagram
    participant U as 用户
    participant M as Model GenerateContent (driver.rs:52)
    participant W as Wire::encode (completion.rs:177)
    participant D as GenerateContentDecoder (streaming.rs:47)
    participant H as HttpClientExt (SSE)
    U->>M: stream(CompletionRequest)
    M->>W: Mode::Streaming
    W->>H: POST /v1beta/models/{m}:streamGenerateContent?alt=sse<br/>header x-goog-api-key
    H-->>D: SSE chunk 帧（candidates/usageMetadata/promptFeedback/error）
    D->>D: classify_marker_keyed_frame（Known/Unknown/Corrupt）
    D->>D: 逐 part：text 续写 / functionCall 开 Call / 签名并入前块 / inlineData 开 Image
    D->>D: error 键 → from_provider_body；promptFeedback → blocked_prompt_error
    D-->>M: 块模型事件（BlockStart/Delta/End，BlockId 关联）
    M-->>U: Streamed Completion（EOF → end(Finish)，可 finish() 折叠为 CompletionResponse）
    Note over D: finishReason last-one-wins；<br/>无 finish reason 时 EOF = Truncated
```

### 4.4 Interactions 面（interactions_api/）

`Interactions`（interactions_api/mod.rs:121）：`impl Wire`（:149，`Event = InteractionsEvent`，
`Reassembler = document::Interaction`）；`encode`（:165-199）：

- 非流式：`POST /v1beta/interactions`（:182）；流式：`POST /v1beta/interactions?alt=sse`（:177），
  且请求体里同时带 `stream: true`（:171-174 注释：本面 `stream` 在字节里也在路径里）。
- 请求体由 `create_request_body`（:496-512，经 `Rewrite::Stream`）→ `create_base`（:516-573）：
  `model`（`agent` 设定时省略，:523/:565-567）、`input`（steps，:568-571）、
  `generation_config`（temperature/max_output_tokens/tool_choice，:529-541，Specific 选择编为
  `allowed_tools: {mode: validated, tools: [...]}`，:533-535）、`tools`（`type: function`，:542-546）、
  `system_instruction`（system 消息用 `\n\n` 连，:562-564）。
  `response_format` 不带 `response_mime_type` 直接 `EncodeError`（:524-528）。

**steps 编码**（`steps`，:578-641）：user 消息按 function result 拆步——文本/媒体 part 归 `user_input`
step，每个 `ToolResult` 是独立的 `function_result` step（带 `call_id`/`is_error`，:600-627）；
assistant 每 block 一个 step：Text → `model_output`、Reasoning → `thought`（`summary`，:724-725）、
ToolCall → `function_call`（带 id，:727-731/:739-741）、Image → `model_output` 媒体。

**响应/流式**（interactions_api/streaming.rs）：

- 整包：unary 回包是 `Interaction` 资源（`InteractionsEvent::Whole`，:91）。
- 流：`event_type` tag 帧，`KNOWN_EVENT_TYPES`（:29-37：`interaction.created` /
  `interaction.completed` / `interaction.status_update` / `step.start` / `step.delta` /
  `step.stop` / `error`）。`InteractionsDecoder`（:126）按 step 顺序解码：`step.start` 开 step、
  `step.delta` 增长、`step.stop` 把 step 变成其 block 的 provider item（:116-121 注释）；
  折叠进 `document::Interaction`（document.rs:49，按 index 重建 steps，`arguments_delta` 片段在
  `step.stop` 拼成 call 的 arguments）。
- **断点续传**：流每过 `interaction.created`（无事件时）与每个带 `event_id` 的事件后，都以
  `StreamCursor`（:55，`{interaction_id, event_id}`）装进 `Item::Unknown` 透传（:46-53 注释，
  `CURSOR_TYPE = "gemini.stream_cursor"` :44）；`interaction_resumed(id, last_event_id)`
  （client/gemini.rs:92）经 `InteractionResume::after_event`（interactions_api/mod.rs:338）续读。
- usage：`usage_of`（streaming.rs:154）从 interaction 的 `usage` 读（:429）。

**读/续既有 interaction**：`InteractionResume`（interactions_api/mod.rs:303，`Op = Completion`）：

- `Mode::Unary`：`GET /v1beta/interactions/{id}`（:399），读资源一次，调用方自己决定轮询（
  client/gemini.rs:83-85 注释）；
- `Mode::Streaming`：`GET /v1beta/interactions/{id}?stream=true[&last_event_id=…]&alt=sse`
  （:402-409），`InteractionsDecoder::resuming`（streaming.rs:221）以 `interaction_id` 起。
- 续读是"读"不是"建"：任何 provider 选项 / `additional_params` 都拒绝
  （`map_options` 走 `internal::refuse_all`，:431-437；encode :377-395 拒绝 tools 与其它选项）。

**Deep Research**：`DEEP_RESEARCH_PREVIEW_04_2026` / `DEEP_RESEARCH_MAX_PREVIEW_04_2026`
（interactions_api/mod.rs:35/38）是 Interactions 面的 agent，经
`InteractionsOptions::agent`（extension.rs）指名，替代请求的 `model`（create_base :523/:565-567）。

### 4.5 其余能力（全部复用 wire 构造器）

| 能力 | 接线 | wire / 端点 |
|------|------|------------|
| 嵌入 | `client.embedding`（client/gemini.rs:55）→ `Embeddings`（embedding.rs:40） | `POST /v1beta/models/{m}:batchEmbedContents`（embedding.rs:106），**无流式变体**，批量上限 100（`Capabilities::embedding(100, ndims)`，:79）；`ndims` 缺省按模型（`default_ndims` :29：001→3072，004/未知→768）；事件 `gemini_api_types::EmbeddingResponse`（:143） |
| 转录 | `client.transcription`（:60）→ `Transcriptions`（transcription.rs:80） | `POST /v1beta/models/{m}:generateContent`（:116）：音频 base64 内联 + `TRANSCRIPTION_PREAMBLE`（:13）system 指令（含输出语言）；解码 `transcript_of`（:138）读首个 candidate 的非 thought 文本，`usage_of`/`modelVersion`/`responseId` 全保留 |
| 图像（`image`） | `client.image_generation`（:67）→ `Images`（image_generation.rs:248） | `POST /v1beta/models/{m}:generateContent`（:279）：`responseModalities:["IMAGE"]` + `imageConfig`（宽高比按 width/height 从 14 种里选，:236-242；`ImageOptions` :71 另设 `aspectRatio`/`imageSize`/`with_text`）；`parts_of`（:140）/`image_of`（:178）读首个非 thought 图像 |
| 语音（`audio`） | `client.audio_generation`（:74）→ `Speech`（audio_generation.rs:319） | `POST /v1beta/interactions`（:387，带 `speech_config`）：`Turn`（:52，text/speaker/style，`speech_metadata` 注解 :85-121）/`Script`（:208，多说话人）；`AudioEncoding`（:126，wav/l16/mulaw/alaw/mp3/ogg_opus）；`format_of`（:306）读回包音频格式 |
| 显式缓存 | `client.cached_contents`（:79）→ `CachedContents`（cached_content.rs） | `CACHED_CONTENTS_PATH = /v1beta/cachedContents`（:39）：`NewCachedContent`（:94，create，`ttl`/`expire_time` 互斥，`CacheExpiry` :66）、get/list/update/delete；`on_handle`（:47）把 403/404 转 `ProviderError::CacheExpired { name, response }`（保留原回包），只用于既有句柄、不用于创建（:44-46 注释） |
| 模型列表 | `client.list_models`（:105）→ `Models`（model_listing.rs:116） | `GET /v1beta/models?pageSize=1000[&pageToken=…]`（:38-45），marker 键 `models`/`nextPageToken`（:100）；Interactions 面另有 `InteractionsModels`（:155）；`baseModelId` 优先、`name` 去 `models/` 前缀（`model_of` :21-36） |
| 验凭据 | `client.verify`（:111）→ `VerifyKey`（:212） | `GET /v1beta/models`；401/403 → `ProviderError::InvalidAuthentication`（client/gemini.rs:109-111 注释） |

**无 rerank 端点**：Gemini REST 面没有重排能力，缺 `rerank` wire 构造方法（0.46 编译期可见）。

### 4.6 自动缓存 transport（0.46）

`Caching<T>`（client/gemini_caching.rs:78）是**包住另一个 transport 的 transport**：每个
`generateContent`/`streamGenerateContent` 请求经它时，共享的 `CacheBook`（caching.rs）只凭字节决定
本次读哪个缓存、是否新建（决策逻辑纯数据，可在无 IO 环境测）。入口
`Model::<GenerateContent, T>::caching(&book)`（client/gemini_caching.rs:94-106）产
`Model<GenerateContent, Caching<T>>`；`AutoCache`（caching.rs:74，默认 :94-106）按 gemini-3.8-flash
价格比率（cached-read 0.1×、存储 0.5/0.75×/小时）决定何时"缓存的输入溢价覆盖建缓存成本"时建新缓存，
超过 `implicit_ceiling`（16,000 tokens）改走隐式缓存直至见到隐式缓存失效；`MAX_TTL_SECS = 81*60`
（caching.rs:54）。`book.close(&client.cached_contents())` 收尾删缓存（client/gemini_caching.rs:50-72，
`DELETE_TIMEOUT` 10s，`CacheExpired` 视为已删）。**只覆盖 Gemini Developer API REST 面**：
不覆盖 Interactions（无显式缓存）、Vertex AI、`rig-gemini-grpc`、hosted-tool part
（caching.rs:29-31 注释）。`thought_replay` 在包装时读一次（:102）。

### 4.7 错误与观测保留（0.46）

- **带内错误**：GenerateContent chunk 的 `error` 键走 `ProviderError::from_provider_body`
  （streaming.rs:124-127，error.rs:417），原 body 保留为
  `ProviderError::ProviderResponse` 的 body；Interactions 流同理经 `error` 事件。
- **内容拦截**：`promptFeedback.blockReason`（GenerateContent，`blocked_prompt_error`
  completion.rs:816）与 `finishReason`（`map_google_finish_reason` completion.rs:863：STOP→Stop、
  MAX_TOKENS→Length、SAFETY/BLOCKLIST/PROHIBITED_CONTENT/SPII/IMAGE_SAFETY/…→ContentFilter、
  其余→Other(原名)）；拦截内容附 safety ratings（:833-845）。refusal 类**恒不可重试**，
  未知 reason 标 transient（:849-853）。
- **缓存过期**：`ProviderError::CacheExpired { name, response }`（cached_content.rs:47-62）。
- **request-id**：Gemini 无 transport request-id 响应头（completion.rs:214、transcription.rs:122、
  image_generation.rs:285 注释），回包内 `responseId` 进 `Finish.response_id`（streaming.rs:233-237）。
- **遥测**：`Descriptor::telemetry(|_| GenAiOperation::GenerateContent | Chat)`
  （completion.rs:173、interactions_api/mod.rs:161）；`responseId`/`modelVersion` 以
  `gen_ai.response.id`/`gen_ai.response.model` span 属性记录（streaming.rs:110-117）。
- **截断**：流结束无 finish reason → `ProviderError::Truncated`（streaming.rs:221-223）。

### 4.8 typed 选项与回包 extras（extension.rs）

`GeminiExt`（extension.rs:39，`PROVIDER = "gcp.gemini"`）挂 `GeminiOptions`（:63）与 `GeminiExtras`。
`GeminiOptions` 三 section（:65-72）：`"*"`（两路共享）、`"gemini.generate_content"`（仅
GenerateContent 路，`generationConfig` 形字段如 `top_k`/`include_thoughts`，:56-60 注释）、
`"gemini.interactions"`（仅 Interactions 路，含 `agent`，:34 注释）。选项映射在 options.rs：
`Route`（:20，Rest/Vertex/Grpc 三路线）+ `generate_content_options`（completion.rs:282 经
`Route::Rest` 调用）与 `interactions`（interactions_api/mod.rs:214）各自按模型 facts 决定
thinking 档位（options.rs:29-84：Gemini 3 按 level 且不可关、Gemini 2.5 按 token budget）。
回包 typed extras（reasoning/effort、grounding、usage 明细）经 `GeminiExtras` 从两路的回包文档
读取，未走的路径读 `None`（extension.rs:6-7 注释）。

## 5. 树外传输面

- **rig-gemini-grpc**（`crates/rig-gemini-grpc/`，feature `gemini-grpc`）：tonic gRPC。
  `proto` 模块 `tonic::include_proto!("google.ai.generativelanguage.v1beta")`（src/lib.rs:47）生成
  `GenerateContentRequest/Response`、`EmbedContentRequest/Response`、`GenerativeServiceClient`。
  `GeminiGrpc` transport（src/client.rs:58，`connect` :81 / `with_channel` :100 / `new` :108 /
  `from_env` :116，key 经 `ApiKeyInterceptor` 走 `x-goog-api-key` metadata，src/auth.rs:18）；
  `completion::GenerateContent`（src/completion.rs:43，unary `GenerateContent` / stream
  `StreamGenerateContent`）与 `embedding::Embeddings`（src/embedding.rs:27，逐条 `EmbedContent`）。
  **一致性接缝**：请求把 REST 请求体转译成 protobuf（src/completion.rs 读 `rest::request_body`），
  回包**转译一次**成 REST JSON chunk 喂给 `GenerateContentDecoder`（src/lib.rs:11-13、
  src/completion.rs:68-73 注释）——chunk/工具/签名逻辑零重写。`PROVIDER_NAME = "gemini-grpc"`
  （src/completion.rs:39）。registry 中 catalog-only（`gemini-grpc`，见 05 篇）。
- **rig-vertexai**（`crates/rig-vertexai/`，feature `vertexai`）：GCP ADC 托管 Vertex AI 端点，
  走 Google SDK；`completion.rs` 的 `request_body` 被其读入 SDK 请求（completion.rs:413-416
  注释），解码共享 `GenerateContentDecoder`。Vertex 面 `blockReason` 拼 `BLOCKED_REASON_*`
  （completion.rs:815 注释）。
- 两者都不在 rig-core：REST `Gemini` 客户端上没有它们的类型；用对应伴侣 crate。

## 6. 测试布局

- **内联单测**：`mod/tests.rs`、`completion/tests.rs`（+ `cached_content_conflict_matrix`、
  `cached_content_request_tests`）、`streaming/tests.rs`（+ `document/tests.rs`、`grounding/tests.rs`）、
  `interactions_api/tests.rs`（+ `history_tests.rs`）、`interactions_api/streaming/tests.rs`
  （+ `document/tests.rs`）、`embedding/tests.rs`、`transcription/tests.rs`、`image_generation/tests.rs`、
  `audio_generation/tests.rs`、`model_listing/tests.rs`、`cached_content/tests.rs`
  （+ `status_triage_tests`、`exhaustive_validation_tests`）、`caching/tests.rs`、`extension/tests.rs`、
  `options/tests.rs`。
- **cassette 回归**：`crates/rig-cassette/tests/providers/gemini/`（`support.rs` + `cassette/` 录的
  yaml + `live/` 真实 API），fixture 在 `crates/rig-cassette/fixtures/cassettes/gemini/`
  （每用例一目录）。
- **gRPC 一致性**：`crates/rig-gemini-grpc/tests/integration/`（`streaming_conformance.rs`、
  `history_conformance.rs`、`large_reply.rs`），与 `crates/rig-core/src/test_utils/` 的
  streaming conformance 套件（06-02 篇）同一契约。
- 回放默认无需 key；录制设 `RIG_PROVIDER_TEST_MODE=record` + `GEMINI_API_KEY`，录制会 scrub
  敏感字段（见 08 篇）。

## 7. 边界与坑

- **0.46 起 REST 认证是 `x-goog-api-key` 头，不是 `?key=` query**（mod.rs:97-110）。旧文档/旧基线
  里 `build_uri` 拼 query 的写法已不存在；`GeminiConfig::request` 是唯一请求构造点。
- 流式 URL 必须带 `alt=sse`（GenerateContent 面 completion.rs:200、Interactions 面
  interactions_api/mod.rs:177）；漏掉则拿到非流式 JSON。Interactions 流式还要求请求体 `stream:true`
  （:171-174），两层缺一即错。
- 图像/转录不是独立端点：参数按 `generateContent` part 形状构造（image_generation.rs:198-222、
  transcription.rs:19-74）；语音走 Interactions 端点（audio_generation.rs:387）。
- Gemini 对**字段设两次**零容忍：system instruction / tool choice / `generationConfig` 键
  双设即 `EncodeError`（completion.rs:485-503）；用 cache 句柄的请求自带 system/tools/tool choice
  会被 `with_cached_content` 校验拒绝（completion.rs:122-128 注释）。
- `thoughtSignature` 必须 base64（completion.rs:763-771）；Gemini 3 的 function call 必须带签名
  （重建时发占位 `skip_thought_signature_validator`，:789）。签名重发的 token 成本见
  `ThoughtReplay` 文档（:72-95）。
- 缓存内容不删会持续计费：`CachedContents` 是一等模型（create/get/list/update/delete），
  `Caching` transport 只在会话结束 `book.close(...)` 才回收（client/gemini_caching.rs:50-72）；
  自动缓存只覆盖 REST Developer API，Interactions/Vertex/gRPC 都不覆盖（caching.rs:29-31）。
- 无 rerank、无 audio 独立端点：能力缺失 = 没有对应 wire 构造方法，编译期可见，别找 `client.rerank`。
- 树外传输（gRPC/Vertex）的类型不在 rig-core；REST provider 上找不到它们的 wire。

## 8. 自检问题

1. 0.46 的 Gemini REST 认证落在哪个头？与 0.42 的 `?key=` 写法有何区别？漏掉 `alt=sse` 会怎样？
2. `GenerateContent` 与 `Interactions` 两代协议在请求体、事件流、工具形态上各差在哪？
   `Interactions` 流式为什么同时需要路径 `?alt=sse` 和请求体 `stream:true`？
3. `GenerateContentDecoder` 为什么把结束判定推迟到 EOF 而不是首个 `finishReason`？
   无 finish reason 时 EOF 产什么错误？
4. `ThoughtReplay::CurrentTurn` 与 `All` 各在什么位置删签名？为什么默认是 `All`？
5. gRPC/Vertex 传输如何避免重写 chunk/工具桥逻辑？它们依赖 `completion.rs` 的什么公开面？
6. 修改缓存 TTL / 回收自动缓存分别走哪个模型或 transport？403/404 的缓存句柄访问被转成什么错误？
