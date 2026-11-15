# 05-Provider 体系说明

> 同步基线：workspace 版本 **0.46.0**（2026-11 核对）。本文从 0.44 基线全量重写：0.45 起 provider 不再是 `CompletionModel`/`EmbeddingModel` 等 trait 实现，而是「**配置 + wire 构造器**」，产出 `Model<W, T>` 值（`crates/rig-core/src/driver.rs`）；client 由 catalog / registry `connect`。旧文讲的 `Provider` 值类型 + `Has*` 能力 trait 家族**已整体删除**（`client/mod.rs` 的 `Provider`/`Client<P,H>`/`ClientBuilder` 没了）。事实口径与 01/02/03/04 篇一致。

Rig 把「哪家模型服务、什么鉴权、什么 URL 形状、支持哪些能力」封装进 provider 模块。业务层拿到的不是 trait 对象，而是 **`Model<W, T>` 值**——纯数据的 `Wire`（端点 + 编码器 + 解码器）配上 `Transport`（发送方）。换 provider = 换一个配置/构造器，业务代码零改动；provider 缺哪种能力 = 没有那个 wire 构造方法，编译期可见。

---

## 🌐 为什么需要 Provider 系统

- **无 vtable、无运行时探测**：每个操作（completion/embedding/rerank/…）是 `Operation` 标记类型（`crates/rig-core/src/operation/`），同一操作在所有 provider 之后擦除为 `DynModel<Op>` 可互换；缺能力是"没有构造该 wire 的方法"，编译器把关。
- **凭据不打码即泄**：所有配置结构里的 key 都是 `crate::wire::Secret`（`crates/rig-core/src/wire/secret.rs` struct：Secret 偏移：+15）——`Debug` 与序列化恒为 `[redacted]`，反序列化 `[redacted]` 得空凭据，宿主重新回填。
- **请求/响应转换在 wire 里**：Rig 归一化请求 → 该家 wire 字节；回包按帧解码为块模型事件，**不要添加真实 API 不存在的字段**（仓库规则）。

---

## 🧱 编写模型：配置 + wire 构造器 + `Model<W, T>`

一个 provider 由三块组成（0.46 现状，`crates/rig-core/src/providers/` 所有内置 provider 都是这个形状）：

1. **一个配置结构**（可序列化，凭据不打码即丢）：OpenAI 族的 `OpenAIConfig`（`crates/rig-core/src/providers/openai/wire.rs` struct：OpenAIConfig 偏移：+593）、Anthropic 族的 `AnthropicConfig`（`anthropic/wire.rs` struct：AnthropicConfig 偏移：+340）、Gemini 的 `GeminiConfig`（`gemini/mod.rs` struct：GeminiConfig 偏移：+67）。配置持有 `api_key: Secret` + `base_url` + `dialect`（端点方言常量）+ 该族专属字段（Azure 的 `api_version`、Copilot 的 `account_id`/`identity`…）。`from_env()`/`from_env_with(&dialect)` 读环境变量（辅助 `env::required/optional`，`crates/rig-core/src/client/env.rs`）。
2. **一个客户端**（配置挂在传输上）：由 `http_client!` 宏生成（`crates/rig-core/src/client/macros.rs` macro：http_client 偏移：+10）——`struct OpenAI { config: OpenAIConfig, http: DynHttpClient }`，提供 `config()`、`Config::connect(self, http)`（宏内 +32，挂任意 `HttpClientExt`）与 `Config::client()`（宏内 +43，reqwest feature 下共享 `rig_reqwest::shared()`）。各 provider 在宏旁手写构造器与能力方法，见 `crates/rig-core/src/client/{openai,anthropic,gemini,ollama,cohere,voyageai}.rs`。
3. **一族 wire 构造器**：每个能力一个方法，产出 `Model<W>`（`T` 默认擦除的 `DynHttpClient`，`driver.rs` struct：Model 偏移：+52）。以 OpenAI 客户端为例（`client/openai.rs`，行号即偏移）：

```rust
let client = OpenAI::new("sk-...");                       // +43 共享 reqwest 传输
let client = OpenAI::from_env()?;                         // +51 OPENAI_API_KEY / OPENAI_BASE_URL
let client = OpenAIConfig::from_env()?.connect(http);     // 任意自定义传输（http_client! 宏）

let model: Model<OpenAiWire>     = client.completion(openai::GPT_5_2);   // +57 按配置/目录路由 Chat|Responses
let responses: Model<Responses>  = client.responses(openai::GPT_5_2);    // +62 POST /responses
let chat: Model<Chat>            = client.chat(openai::GPT_5_2);         // +67 Chat Completions
let embedding: Model<Embeddings> = client.embedding("text-embedding-3-small", None); // +72
let rerank: Model<Rerank>        = client.rerank(openai::GPT_5_2);       // +77
let transcription: Model<Transcriptions> = client.transcription("whisper-1"); // +82
let image: Model<Images>         = client.image_generation("dall-e-3");  // +89（feature image）
let speech: Model<Speech>        = client.audio_generation("gpt-4o-mini-tts"); // +96（feature audio）
client.list_models().await?;                            // +101 模型列表
client.verify().await?;                                 // +112 打 VERIFY_PATH 验凭据
```

调用面（详见 02/03 篇）：`model.call(CompletionRequest::new("..."))` → `CompletionResponse`（`driver.rs` +368）；`model.stream(..)` → `Streamed<Op>`（+389，可 `finish()` 折叠）；`model.erase()` → `DynModel<Op>`（`driver/dyn_model.rs` struct：DynModel 偏移：+81，erase 偏移：+91）供 `AgentBuilder::new` 与 catalog 使用。流式 300 秒无帧失败为可重试 `ProviderError::Stalled`（`STREAM_IDLE_TIMEOUT`，driver.rs:69，`with_idle_timeout` 可改）。

### OpenAI 族的路由 wire：`OpenAiWire`

`OpenAI::completion(model)` 不是单端点：`OpenAiWire`（`openai/wire/route.rs` enum：OpenAiWire 偏移：+63）是 Chat/Responses 二选一，选择序（`OpenAiWire::routed`，route.rs struct 内方法 偏移：+89）：

1. 配置 `with_route`（`OpenAIConfig::with_route`，wire.rs:807）显式指定；
2. dialect `routes_by_catalog`（OpenCode/Copilot）时读 catalog 行（`ModelSpec` 的 npm/shape，models.dev 数据）；
3. dialect 的 model hook（Copilot 按模型 id 前缀选路由，`copilot/wire.rs` HOOKS）；
4. dialect 默认 `completion_route`（OpenAI/xAI/ChatGPT 是 `Route::Responses`，其余兼容网关是 `Chat`，dialects.rs:45）。

### 端点方言：`Dialect` 常量

每家的 base URL、key 变量、路径、quirk 全在一个 `pub const Dialect`（`openai/wire/dialects.rs`，`anthropic/wire.rs`，`copilot/wire.rs` 等）里，**注册制**：`Dialect::serialize` 只写注册名（`internal/mod.rs` named_dialect 模块，mod.rs:126 起），未注册或被改的 dialect 持久化即报错——宿主不能把别人的 base URL 伪装成 `deepseek`。OpenAI 族 25 个 dialect（`registry.rs` const：OPENAI_DIALECTS 偏移：+40：OPENAI/AZURE/DEEPSEEK/GROQ/HYPERBOLIC/MIRA/PERPLEXITY/TOGETHER/HUGGINGFACE/LLAMACPP/MISTRAL/OPENROUTER/VENICE/DOUBLEWORD/ZAI/ZAI_CODING/MINIMAX/MINIMAX_CHINA/MOONSHOT/MOONSHOT_CHINA/XIAOMIMIMO/COHERE/OLLAMA/OPENCODE/OPENCODE_GO，外加 xai/chatgpt/copilot 三家的 `DIALECT`）；Messages 族 8 个（`anthropic/wire.rs` const：ALL 偏移：+178：ANTHROPIC/ZAI/MINIMAX/MOONSHOT/XIAOMIMIMO/OLLAMA/OPENCODE/OPENCODE_GO）。

```mermaid
graph LR
    subgraph provider 模块
        DIALECT[Dialect 常量<br/>base_url/key_env/quirks] --> CFG[Config 结构<br/>api_key:Secret + base_url + dialect]
        ENV[环境变量<br/>env::required/optional] --> CFG
        CFG -- connect(http)/client() --> CLIENT[客户端<br/>http_client! 宏]
        CLIENT -->|completion/embedding/…<br/>wire 构造器| M[Model W,T<br/>wire + transport]
    end
    subgraph 选择层
        M --> DYN[erase: DynModel Op]
        DYN --> AG[AgentBuilder]
        REF[vendor/model 字符串] --> CAT[Catalog::connect<br/>registry: ProviderId/ProviderConfig]
        CAT --> ADP[ModelAdapter handler]
    end
```

---

## 📦 内置 Provider 名录（`crates/rig-core/src/providers/mod.rs` +13-+41）

`providers/mod.rs` 共 29 个 `pub mod`：**27 个 provider 模块 + `internal`（共享适配层）+ `registry`（数据连接层）**。旧文"26 个内置"已不准确：0.46 新增 `opencode`（Zen/Go）、`copilot`、`mira`、`hyperbolic`、`doubleword`、`xiaomimimo`、`zai`、`venice`。按连接方式分三组：

### ① 自带专用 wire / 原生客户端的 provider

| provider | 模块 | wire / 说明 |
|---|---|---|
| OpenAI | `openai` | Chat Completions + Responses 双路由（`OpenAiWire`）、websocket 会话（`responses_api/websocket`）、embedding/rerank/transcription/image/audio |
| Anthropic | `anthropic` | Messages 族本体：`Messages` wire、`MessagesDecoder` 流解码（`streaming.rs` struct：MessagesDecoder 偏移：+265）、模型列表/验凭据 |
| Google Gemini | `gemini` | GenerateContent + Interactions API 双 wire（`completion/GenerateContent`、`interactions_api/Interactions`）、cachedContents 显式缓存、`Caching` 自动缓存 transport（`caching.rs`）、embedding/transcription/image/audio；gRPC 版在 rig-gemini-grpc |
| Ollama | `ollama` | 自家 `/api/chat`/`/api/embed`/`/api/tags`（`ollama/wire.rs` 的 `Chat`/`Embeddings`/`Models`）+ OpenAI 兼容 `/v1`（走 openai `OLLAMA` dialect）+ Anthropic 兼容 `/v1/messages` |
| Cohere | `cohere` | 原生 `/v1/embed`（文本/图像嵌入）+ OpenAI 兼容（`COHERE` dialect）+ 原生 chat（`chat/NativeChat`，带引用） |
| VoyageAI | `voyageai` | 只做 embedding + rerank（`voyageai/wire.rs`）；**catalog-only**，registry 无法配置（`CATALOG_ONLY`，registry.rs +287） |
| xAI | `xai` | 自己的 `DIALECT`，走 Responses 端点（`xai/mod.rs` +44） |

### ② 薄包装 `openai`/`anthropic` wire 的「方言」provider

**OpenAI 族**（client 由 `openai_vendor!` 宏生成，`client/macros.rs`）：`azure`（`AZURE` dialect，deployment-in-URL + `api-version`）、`deepseek`（`DEEPSEEK`，strict tools 走 `/beta`，自带 `strict_schema`）、`groq`、`huggingface`（router + `SubRoute` 子路由）、`hyperbolic`（无工具）、`mira`（无工具）、`llamacpp`（`LLAMACPP`，本地 `llama-server`，`Auth::OptionalBearer`，含 rerank）、`mistral`、`openrouter`、`perplexity`、`together`、`venice`（自带图像/语音 wire）、`doubleword`（含 embedding/Responses）、`xiaomimimo`、`zai`（含 `ZAI_CODING` 编程端点）、`moonshot`、`minimax`（global/china 双端点）、`opencode`（Zen/Go 双 dialect，三路由）、`copilot`（会话 token，`GITHUB_COPILOT_API_KEY` 小时级过期）。

**Anthropic 族**（client 由 `anthropic_vendor!` 宏生成）：`zai`、`minimax`、`moonshot`、`xiaomimimo`、`ollama`、`opencode`（Zen/Go）——这些 vendor **双注册**（OpenAI 族 + Messages 族各一个 dialect），`ProviderId::primary` 声明主族（`registry.rs` fn：primary 偏移：+666：minimax→Anthropic，zai/moonshot/xiaomimimo/ollama/opencode/opencode-go→OpenAi），catalog-only 的 vendor 还有 `aws_bedrock`/`vertexai`/`gemini-grpc`/`candle`。

### ③ 订阅 / OAuth 登录的 provider

- **ChatGPT**（`chatgpt`）：订阅后端，Responses 端点，`CHATGPT_ACCESS_TOKEN`；`auth::Authenticator` 浏览器/设备流 OAuth（`chatgpt/auth/`，`AuthSource::OAuth`），`FileTokenStore` 持久化 token。
- **Copilot**（`copilot`）：GitHub 会话 token，`auth::Authenticator` 设备码登录 + 刷新；`SignedInModel`（`crates/rig-core/src/client/signed_in.rs`）让 catalog 模型每次请求现读刷新凭据，长会话活过 access token 生命周期。

### 独立发布（伴侣 crate，门面 feature 暴露，registry 只能指路）

| crate | 内容 |
|---|---|
| `rig-bedrock`（feature `bedrock`） | AWS Bedrock，SDK 凭据 |
| `rig-vertexai`（feature `vertexai`） | Vertex AI 的 GenerateContent + Claude（Anthropic 族） |
| `rig-gemini-grpc`（feature `gemini-grpc`） | Gemini gRPC 传输 |
| `rig-typesafeai`（feature `typesafeai`） | TypeSafe Jev 类型化判断（非模型 provider，列入门前置说明） |

---

## 🧩 共享适配层 `providers/internal/`（0.46 仍为两大兼容族 + 共享件）

`crates/rig-core/src/providers/internal/`（mod.rs）不是"适配器父类"，而是**共享样板集合**，被所有 JSON wire 的编码器/解码器引用：

| 件 | 路径 / 内容 |
|---|---|
| `wire.rs` — 帧分类器 | `classify_tagged_frame`（+22，按 `type` tag）、`classify_chat_completions_frame`（+60，OpenAI chat 帧：`object:chat.completion.chunk` 或带 `choices`）、`classify_marker_keyed_frame`（+84）、`classify_untyped_line`（+111）、`classify_or`（+124）、`classify_reply_or_message_envelope`（+151，HTTP 200 错误信封 `{message}`）等；分 `Known/Unknown/Corrupt` 三态，已知帧必须通过完整类型解码（未知非致命、损坏即错） |
| `wire_ids.rs` — 工具调用 id 拼写 | `WireIds::for_target`（wire_ids.rs +30）把 rig 本地 `CallId` 拼成 `tool-<n>` 别名，过目标 id 规则（`normalize_tool_call_id`），确定性同字节；`legal_call_id`（+141）、`short_hash`（+165） |
| `schema.rs` — 结构化输出清洗 | `sanitize_schema`（schema.rs +27）+ `SanitizeOptions`：`additionalProperties:false`、全属性 required、`$ref` 兄弟删除、`oneOf`→`anyOf` 合并；OpenAI（strip_ref_siblings+inject_empty_properties）与 Anthropic（strip_numeric_constraints）的 delta 在此分派 |
| `auth.rs` + `auth/` — 鉴权 | `TokenStore` trait（`auth/store.rs` +30）/`MemoryTokenStore`（+109）/`FileTokenStore`（+159，文件持久化 + `lock` 跨进程）、`DeviceCodeHandler`（auth.rs +79，设备流回调）、`loopback`（`internal/mod.rs` re-export，登录回环监听，OpenAI 族与 Claude 共用） |
| `mod.rs` 杂件 | `object!` 宏、`set_fields`（保持出现序的字段表）、`credential_header`（打敏感标记的头）、`session_id`、`trace_json`、`named_dialect`（dialect 注册制 serde，+126）、`refuse_all`（选项拒写） |

**两大兼容族本身不在 `internal/`，而是各自的 `wire` 目录**：OpenAI 兼容族 = `providers/openai/wire/`（`Chat` wire：`chat.rs` struct：Chat 偏移：+41、`ChatDecoder` +1171；`Responses` wire：`responses_api/wire.rs`；`OpenAiWire` 路由；dialects + Quirks）；Anthropic 兼容族 = `providers/anthropic/wire.rs`（`Messages` wire + `MessagesDecoder`）。每个兼容服务 = 一个 `Dialect` 常量挂在注册表里，请求/响应转换、错误保留、流式解码全族共享。

```mermaid
graph TD
    INTERNAL[providers/internal 共享件]
    INTERNAL --> WCLASS[wire.rs 帧分类器<br/>classify_*]
    INTERNAL --> WID[wire_ids.rs 工具调用 id 拼写]
    INTERNAL --> SCH[schema.rs 结构化输出清洗]
    INTERNAL --> AUTH[auth: TokenStore/FileTokenStore/loopback]
    INTERNAL --> DIAL[named_dialect 注册制 serde]

    OAW[openai/wire<br/>OpenAiWire: Chat|Responses<br/>+ 25 dialects] --> INTERNAL
    ANW[anthropic/wire<br/>Messages wire<br/>+ 8 dialects] --> INTERNAL

    OAW --> OAPROV[deepseek/groq/mistral/<br/>openrouter/… 薄包装 provider]
    ANW --> ANPROV[zai/minimax/moonshot/<br/>xiaomimimo/ollama/opencode]
    OAW -. 经 Responses .-> CG[chatgpt/copilot 订阅登录]
```

---

## 🧩 请求/响应转换与错误保留

- **归一化请求 → wire 字节**：`Operation::prepare`（校验/改写）+ `Wire::encode`（`crates/rig-core/src/wire.rs` trait：Wire 偏移：+706，encode 在 trait 里）把 `CompletionRequest` 编成该家 `Body`（`Body::Json`/`Multipart` 等）。各 wire 读**自己的方言**：请求体的 `top-level` 合并序是 `additional_params` → 映射过的 generation options → 该 route 的 provider-option section → 顶层方言字段（`providers/openai/wire/modality.rs` 构造器）。Typed 每 provider 选项经 `ProviderExtension`（`crates/rig-core/src/completion/provider_options.rs` trait：ProviderExtension 偏移：+27，key 是 `PROVIDER` 常量名）挂到 `CompletionRequest::provider_option`。
- **回复解码**：每个 `Wire` 命名自己的 `Decoder<'id>`（`wire.rs` trait：Wire 偏移：+706 的 `type Decoder`）。解码器先经 `internal::wire::classify_*` 把每帧分为 `Known/Unknown/Corrupt`：**未知帧保留为 Unknown 透传（不致命），已知帧必须过完整类型解码，损坏即 `Corrupt` 错误**；`Internal Server Error`/`ProviderError` 等的 provider 原始 body 原样保留。
- **错误保留**：provider 错误响应保存在 `ProviderResponseError`（`crates/rig-core/src/provider_response.rs` struct：ProviderResponseError 偏移：+15，字段含 `status/body/provider_request_id/headers/code/transient/refusal/route`）——旧文的 status/body/headers/request-id 都在，0.46 还加 `code`（gRPC/AWS 机器码）、`transient`（非成功状态无已知 code 时的传输重试提示）、`refusal`（内容拒绝，恒不可重试）、`route`（诊断）；`ProviderError::ProviderResponse`/`InvalidAuthentication`（`crates/rig-core/src/error.rs` enum：ProviderError 偏移：+282）携带它。序列化省略 headers/route。
- **流式**：SSE 帧 → `StreamEvent` 块模型（BlockStart/Delta/End + `BlockId`）；openai `Chat`/`Responses` 与 anthropic `Messages` 各有一个流解码器（`ChatDecoder`/`ResponsesDecoder`/`MessagesDecoder`），实现 `Decoder<'id, Completion>`，重新连接网关会重放已接受块（anthropic `streaming.rs` 的 `started/replayed` 簿记）。
- **鉴权三型**（在 `Auth`/`Quirks` 里）：`ApiKeyHeader`（Azure 的 `api-key` 头）、`Bearer`（默认 Authorization）、`OptionalBearer`（本地 daemon：有凭据才发）；query-string key（Gemini `x-goog-api-key` 头）；token 交换/设备流（`auth::Authenticator` + `FileTokenStore`，ChatGPT/Copilot）。

---

## 🔌 registry 与 catalog：模型即数据的连接层

provider 也能**从数据连接**（`vendor/model` 字符串、目录行、可序列化配置），核心在 `crates/rig-core/src/providers/registry.rs` + `crates/rig-core/src/catalog/`：

- **`ProviderId`**（registry.rs struct：ProviderId 偏移：+371）：`(vendor, format)` 身份（`vendor/openai|anthropic|gemini`）。`ProviderId::all()`（+288）枚举本 build 注册的每个选择（25 OpenAI dialect + 8 Messages dialect + Gemini）；`catalog(vendor)`（+470 附近）解析目录 vendor；`declare(vendor)`（+470，运行时声明无预置的公司网关/本地服务，registry 无法配置它）；`api_key_envs()`（+595）按「dialect 自身 → 替代凭据（如 `AZURE_TOKEN`）」返回尝试顺序，空值算未设，`requires_credential()`（+597）判断本地 daemon 可免。
- **`ProviderConfig`**（registry.rs enum：ProviderConfig 偏移：+783）：`OpenAi(OpenAIConfig)/Anthropic(AnthropicConfig)/Gemini(GeminiConfig)` 的可序列化配置——序列化**丢弃凭据**（`Secret` 省略，`is_unauthenticated` +823 判空），宿主用 `with_credential`（+833）回填；`with_base_url`（+862）改端点；`completion_handler`（+874）/`completion_model`（+897）绑定 model/http/facts 产出 `DynModel<Completion>` 或 `ErasedHandler`。
- **`ConnectOptions`**（registry.rs struct：ConnectOptions 偏移：+968）：`api_key`/`account_id`（ChatGPT `ChatGPT-Account-Id`）/`http`/`format`/`base_url`，未设取默认（key 读环境、共享 reqwest、catalog 行的族、dialect base）。`ConnectError`（+1042）含 `Malformed/NotFound/CatalogOnly/Selection/MissingKey/Env/NoHttpClient`——`CatalogOnly` 告知"其模型由 `rig-bedrock` 等伴侣 crate 服务"，`MissingKey` 列出所有尝试过的变量。
- **`Catalog::connect`**（`crates/rig-core/src/providers/registry.rs` fn：connect 偏移：+1107，`Catalog` 的 impl 在 registry.rs 借 `connect_with`）：`vendor/model` → `ModelSelector`（+927：`Spec(&ModelSpec)` / `Reference(&str)`）→ 解析 vendor 的 `ProviderId` → `ProviderConfig::completion_model`。catalog 行提供 `ModelFacts`（`crates/rig-core/src/catalog/facts.rs`），wire 以其编码、定价（output_limit/ReasoningSupport/Pricing）。
- **`Catalog::builtin()`**（`crates/rig-core/src/catalog/mod.rs` fn：builtin 偏移：+133）：由 models.dev 数据（`models.json` + `generated_at`）生成，`with_models_dev`（宽松）+ `with_overrides`（严格，错误给近邻建议）叠层；`Catalog::insert` 可加未列表模型。
- **`Connector`**（`crates/rig-core/src/catalog/connector.rs` struct：Connector 偏移：+196）：给模型目录装配运行时——`provide(vendor, impl Provide)`（+272，注册每个 vendor 的连接器，如一个网关/一个 base URL）、`add_sign_in(impl SignIn)`（+248，订阅登录回退）、`wrap_http`（+233，包裹每个 HTTP client，如记录/轮换 key）、`connect`（+312，返回 `(Arc<ModelSpec>, ErasedHandler)`）、`status`（+376，`ModelStatus`：NoKey/Unconfigured/NoTools/…）、`reachable`（+408）。解析序：**注册的 provider → 环境 key → 第一个 sign-in**（`Connector::handler`，connector.rs +330 附近）。`Transport`（connector.rs struct：Transport 偏移：+132）是 client 包裹栈。

```mermaid
flowchart LR
    REF[vendor/model 字符串] --> MS[ModelSelector<br/>Spec 或 Reference]
    MS --> ID[ProviderId: vendor+format<br/>registry.rs +371]
    ID --> CFG[ProviderConfig<br/>OpenAi|Anthropic|Gemini<br/>registry.rs +783]
    OPT[ConnectOptions<br/>api_key/http/format/base_url] --> CFG
    CAT[Catalog::builtin<br/>models.dev 数据] --> FACTS[ModelFacts<br/>output_limit/Reasoning/Pricing]
    CFG --> COMP[completion_model<br/>registry.rs +897]
    COMP --> DYN[DynModel Completion]
    CONN[Connector<br/>catalog/connector.rs +196] -->|provide/sign_in/wrap_http| DYN
    CONN --> ADP[ModelAdapter handler<br/>serve/adapters.rs]
```

---

## 🔨 新增一个 Provider 的步骤（0.46 模式）

1. **读最接近的现有实现**：OpenAI 兼容 → `providers/openai/wire/` 看 `Dialect`/`Chat`；Anthropic 兼容 → `providers/anthropic/wire.rs` 看 `Messages`；纯本地/原生 → `ollama`/`gemini`；全新一家自带 wire 的独立服务 → `voyageai`。
2. **在 `providers/` 建模块**：
   - OpenAI 兼容：在 `openai/wire/dialects.rs` 加一个 `Dialect`（命名 + base_url + `api_key_env`/`base_url_env` + quirks），在 `registry.rs` 的 `OPENAI_DIALECTS` 注册它，然后用 `openai_vendor!` 宏生成 `from_env`/`new`（`client/macros.rs`）；Anthropic 兼容同理走 `anthropic::wire::compatible` + `anthropic_vendor!`。
   - 独立 wire：写配置结构 + `http_client!` 客户端 + 每个能力的 wire 类型（实现 `Wire`）+ 构造器。
3. **请求/响应转换 + 流式 + 错误保留**：编码器用 `internal::object`/`set_fields`/`WireIds`，解码器用 `internal::wire::classify_*` 分帧，错误走 `ProviderResponseError`（保 status/body/headers/request-id/code/refusal），遥测 span 与 `ProviderResponseExt` 遵循现有 GenAI 约定（`internal::trace_json`）。
4. **模型目录接入**（可选，供 `vendor/model` 选）：在 `models.json` 数据 + `Catalog::insert` 挂 `ModelSpec`；`ProviderId::catalog` 会自动解析已注册 dialect 的 vendor。
5. **cassette 回归**：`crates/rig-cassette/tests/providers/<provider>/`（`cassette/` 录的 yaml + `support.rs`）+ `crates/rig-cassette/fixtures/cassettes/<provider>/`。回放默认无需 key；录制设 `RIG_PROVIDER_TEST_MODE=record`（`crates/rig-cassette/src/http/mod.rs`，README 有命令），记录会 scrub 敏感字段。
6. **根 README / crate 文档名录若有维护，随 PR 更新**。

---

## 🌍 环境变量约定（`ProviderId::api_key_envs` / dialect）

每个 provider 有 `<PREFIX>_API_KEY`（必需，本地 daemon 可选）与 `<PREFIX>_BASE_URL`（可选）或方言专属 base 变量。完整表见 04 篇"环境变量一览"。要点：

- **OpenAI 族**（`openai/wire/dialects.rs` 的 `Dialect::gateway` 各设 `api_key_env`）：`OPENAI_API_KEY`/`OPENAI_BASE_URL`；`AZURE_API_KEY`/`AZURE_TOKEN`（替代凭据 Bearer）/`AZURE_ENDPOINT`/`AZURE_API_VERSION`/`AZURE_AUDIO_API_VERSION`；`DEEPSEEK_API_KEY`、`GROQ_API_KEY`、`HYPERBOLIC_API_KEY`、`MIRA_API_KEY`、`PERPLEXITY_API_KEY`、`TOGETHER_API_KEY`、`HUGGINGFACE_API_KEY`、`LLAMACPP_API_KEY`/`LLAMACPP_API_BASE_URL`、`MISTRAL_API_KEY`、`OPENROUTER_API_KEY`、`VENICE_API_KEY`/`VENICE_BASE_URL`、`DOUBLEWORD_API_KEY`/`DOUBLEWORD_BASE_URL`、`ZAI_API_KEY`/`ZAI_API_BASE`、`MINIMAX_API_KEY`/`MINIMAX_API_BASE`、`MOONSHOT_API_KEY`/`MOONSHOT_API_BASE`、`XIAOMI_MIMO_API_KEY`/`XIAOMI_MIMO_API_BASE`、`COHERE_API_KEY`、`OLLAMA_API_KEY`/`OLLAMA_API_BASE_URL`（本地 daemon 无凭据）、`OPENCODE_API_KEY`/`OPENCODE_BASE_URL`、`OPENCODE_GO_BASE_URL`。
- **Anthropic 族**：`ANTHROPIC_API_KEY`/`ANTHROPIC_BASE_URL`；ZAI/MiniMax/Moonshot/XiaomiMiMo/Ollama/OpenCode 的 Messages 端另有 `*_ANTHROPIC_API_BASE`（`OPENCODE_*_ANTHROPIC_BASE_URL` 等，见 04 篇）。
- **Gemini**：`GEMINI_API_KEY`（`gemini/mod.rs` const：API_KEY_ENV 偏移：+60）。**ChatGPT**：`CHATGPT_ACCESS_TOKEN` + `CHATGPT_API_BASE`（别名 `OPENAI_CHATGPT_API_BASE`）+ `CHATGPT_ACCOUNT_ID` + `CHATGPT_DEFAULT_INSTRUCTIONS` + `CHATGPT_ORIGINATOR` + `CHATGPT_USER_AGENT`。**Copilot**：`GITHUB_COPILOT_API_KEY`/`GITHUB_COPILOT_API_BASE`（别名 `COPILOT_BASE_URL`，token 小时级过期）。**xAI**：`XAI_API_KEY`（`xai/mod.rs` DIALECT）。**VoyageAI**：`VOYAGE_API_KEY`。

---

## 🧩 总结

- **模型即值，provider 即「配置 + wire 构造器」**：`Config` → `http_client!` 客户端 → `.completion/.embedding/…` → `Model<W, T>`；能力缺失 = 无该构造方法，编译期可见，无 vtable、无运行时探测。
- **兼容族复用**：OpenAI（Chat+Responses）与 Anthropic（Messages）两大 wire 族 + `internal/` 共享件（帧分类、id 拼写、schema 清洗、TokenStore、named_dialect）；兼容服务只加一个 `Dialect` 常量，一处修复全线受益。
- **模型即数据的连接**：`registry`（`ProviderId`/`ProviderConfig`/`ConnectOptions`）+ `catalog`（`Catalog::connect`/`Connector`）让 `vendor/model` 字符串、订阅登录、自定义网关都能产模型，`ModelFacts` 把 output limit/reasoning/价格带进 wire。
- **行为由 cassette 固化**：provider 回归默认回放录制流量（`RIG_PROVIDER_TEST_MODE=record` 录制），录制发现的 wire 缺陷按 provider 落修复 + 回归测试。