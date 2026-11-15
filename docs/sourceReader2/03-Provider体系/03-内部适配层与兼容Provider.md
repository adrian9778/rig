# 03-03 · internal 适配层与兼容 Provider：两大方言如何共享一套引擎

> 同步基线：workspace 0.46.0（2026-11 核对）。本文从 0.42 基线全量重写。
> **旧基线描述的 `providers/internal/`（36 文件：adapter.rs sans-IO 帧机、sse_transport.rs、
> openai_chat_completions_compatible.rs、anthropic_compatible.rs、chunk_lifecycle.rs 等）已整体不存在**——
> 0.45/0.46 契约重写后 provider 不再是 trait 实现，而是「**配置 + wire 构造器**」，
> `internal/` 瘦身成 11 个文件的**共享件集合**（帧分类器 / wire_ids / schema / auth / named_dialect）；
> 两大兼容族本体移入 `providers/openai/wire/`（25 个 OpenAI dialect）与
> `providers/anthropic/wire.rs`（8 个 Messages dialect）。
> 事实口径与 00/01/02 篇及姊妹库 05-Provider体系说明.md 一致；行号均回源码核实，漂移以符号名 grep 为准。

## 1. 定位

```mermaid
flowchart TB
    subgraph INTERNAL["providers/internal（共享件，11 文件）"]
        WIRE["wire.rs 帧分类器<br/>classify_tagged_frame:22 等<br/>三态 Known/Unknown/Corrupt"]
        WIDS["wire_ids.rs<br/>WireIds::for_target:28<br/>legal_call_id:99"]
        SCH["schema.rs<br/>sanitize_schema:24<br/>SanitizeOptions:9"]
        AUTH["auth.rs + auth/<br/>Shell/Remembered<br/>TokenStore/FileTokenStore<br/>loopback.rs 登录回环监听"]
        MOD["mod.rs 杂件<br/>object!/set_fields<br/>credential_header<br/>named_dialect:126"]
    end

    subgraph OAW["openai/wire（OpenAI 兼容族本体）"]
        DIA["Dialect 常量<br/>wire.rs:524 / Quirks:303<br/>dialects.rs 25 个常量"]
        CHAT["Chat wire: chat.rs:41<br/>ChatDecoder:1171"]
        RESP["Responses wire:<br/>responses_api/wire.rs:24"]
        MOD2["modality.rs<br/>Embeddings/Transcriptions/<br/>Images/Speech/Rerank/Models/Verify"]
    end

    subgraph ANW["anthropic/wire.rs（Messages 兼容族本体）"]
        ADIA["Dialect:33 / Quirks:53<br/>8 个 dialect 常量"]
        MSG["Messages wire:507<br/>MessagesDecoder:<br/>streaming.rs:265"]
    end

    OAW -->|每个 decoder 的 classify 委托| WIRE
    OAW -->|编码拼 id| WIDS
    OAW -->|结构化输出/strict 工具清洗| SCH
    ANW -->|classify_tagged_frame| WIRE
    ANW -->|schema.rs:1141| SCH

    OAW --> VEND["25 家 OpenAI 族薄包装<br/>deepseek/groq/mistral/…"]
    ANW --> ANVEND["6 家 Messages 族薄包装<br/>zai/minimax/moonshot/…"]
    VEND & ANVEND --> AUTH
    AUTH --> CHATGPT["chatgpt/copilot<br/>订阅登录（FileTokenStore+loopback）"]
```

`internal/` 是**所有 JSON wire 共用的样板集合**，不是「适配器父类」：
每个 `Wire` 的 `Decoder::classify` 把每一帧先交给 `internal::wire::classify_*` 分三态，
编码器用 `WireIds`/`set_fields`/`object!` 拼字节，structured output 走 `internal::schema`，
订阅登录走 `internal::auth` + `loopback`。两大兼容族**不在** `internal/` 里，
而是各自的 wire 目录——「兼容」= 把一家 vendor 注册成一个 `Dialect` 常量，
请求/响应转换、流式解码、错误保留全族共享，vendor 模块只剩「模型常量 + 一行 vendor 宏」。

## 2. Why：internal 层解决的四类重复

1. **帧分类重复**：每个 SSE wire 都要回答「这帧我认不认识？认得就全量类型解码，
   不认就原样透传，坏帧就报错」→ `internal::wire` 的 `classify_*` 只写一次，
   25 家 OpenAI dialect、8 家 Messages dialect、gemini/ollama/cohere/voyageai 共 17 个
   非 internal 文件都委托它（`providers/` 下 grep `internal::wire` 的全部消费者）。
   三态语义硬编码在 `WireEvent`（`crates/rig-core/src/wire.rs:522`）：
   `Known(T)` 过完整类型解码；`Unknown { event_type, value }` 保留原始 payload 透传（非致命）；
   `Corrupt(serde_json::Error)` 不可降级——**已知帧解失败必须报错，不得静默当 Unknown**。
2. **工具调用 id 拼写重复**：各家 wire 对 call id 字母表/长度规则不同（xAI/Bedrock 截 64，
   OpenAI 不限），但「provider 发的 id 原样回、rig 自签的 id 拼 `tool-<n>` 别名」这套
   请求本地别名规划只写一次（`wire_ids.rs`），确定性同字节。
3. **结构化输出清洗重复**：OpenAI 要 `additionalProperties:false` + 全属性 required +
   无 `$ref` 兄弟 + 空 `properties`；Anthropic 不要数字约束——公共核心写一次，
   `SanitizeOptions` 三个 bool 承载两族的 delta。
4. **鉴权/登录重复**：设备码回调、token 存储（内存/文件）、跨进程锁、过期判定、
   loopback 回环监听全部共用（`auth.rs` + `auth/store.rs` + `auth/loopback.rs`），
   ChatGPT/Copilot 只写「登录端点 + 记录格式」。

## 3. What：模块逐个说明

### 3.1 `internal/wire.rs`——帧分类器（300 行）

解码**后**的严格分类，`WireEvent<T>`（`crates/rig-core/src/wire.rs:522`）三态：

| 函数:行 | 职责 |
|---|---|
| `classify_tagged_frame:22` | 按顶层 `type` tag 分帧（Anthropic Messages、Gemini 等 tagged 协议）；未知 tag → `Unknown`（payload 保留透传），非对象 keep-alive → `Unknown`，重复 tag/坏 JSON/已知帧类型解码失败 → `Corrupt` |
| `classify_chat_completions_frame:60` | Chat wire 无 `type` 判别符，用**可辨识性**替代：`"object":"chat.completion.chunk"` 或带 `choices` → 必须过完整类型解码；其余合法 JSON → `Unknown`；`object`/`choices` 出现两次 → `Corrupt` |
| `classify_marker_keyed_frame:84` | 按任意顶层 `marker_keys` 存在性分帧；未命中的合法 JSON → `Unknown`（以顶层 key 列表命名，供 driver warn 日志诊断）；重复 marker 允许 |
| `classify_untyped_line:111` | 无判别符 wire 的单行：整行要么解成 `Known`，要么 `Corrupt`——本族**永不产生 Unknown** |
| `classify_or:124` | `first` 为 `Corrupt` 时再试 `then`：`then` 出 `Known` 用之，出 `Unknown` 保留 `first` 的错（错误优先于宽容） |
| `classify_reply_or_message_envelope:151` | 按 `reply_marker` 认整回包，或认 `{ "message": … }` 错误信封——某些 API **用 HTTP 200 回答错误**（如 xAI，`ResponsesContract::Xai`，wire.rs:193）；信封原样作为 `Err(String)` 交回包，driver 再补 HTTP status |
| `classify_or_untagged:174` | tagged 帧 + 无 tag 一元 body 的兜底：tagged 帧类型解码失败保持 `Corrupt`（不被兜底形态放行），无 tag 的 body 先走兜底、兜底不认再走 tagged 的类型解码 |

底层是单遍 `scan`（:220）+ `Scan` Visitor（:245）：只读目标 key 的首次出现、
其余值 `IgnoredAny` 丢弃，`unique=true` 时第二次出现即报
`duplicate \`{key}\` discriminator key in stream frame`。

### 3.2 `internal/wire_ids.rs`——工具调用 id 拼写（140 行）

- `WireIds<'h>`（:16，`for_target:28` / `of:85` / `spell:91`）：借一个请求的 history，
  为每个 `CallId` 分配线拼写——`CallId::Provider` 原样；`CallId::Local` 按首现顺序拼
  `tool-<n>`，经目标的 `normalize_tool_call_id` 规则，且不与 history 里托管项
  （`ReplayTarget::hosted_pair`）或 provider id 撞号。确定性：同 history 同字节。
- `legal_call_id:99`：任意 id 压进 `[A-Za-z0-9_-]` 字母表、截 `max` 字符（xAI/Bedrock 传 64）。
- `short_hash:114`（pub(crate)）：pi 的 `shortHash`——两个 32 位乘法哈希，base36，
  用于 rig 自签 id 的线别名（`openai/wire/chat.rs:944` 使用）。

### 3.3 `internal/schema.rs`——结构化输出清洗（111 行）

`SanitizeOptions:9` 三 bool + `sanitize_schema:24` 原地递归重写
（`$defs`/`properties`/`items`/`anyOf`/`allOf` 全递归，`remove_preserving_order` 保序）：

| 规则 | OpenAI 族（`openai/mod.rs:58` 分派） | Anthropic 族（`anthropic/completion.rs:1141` 分派） |
|---|---|---|
| `additionalProperties: false` + 全属性 `required` | ✅ | ✅ |
| `strip_ref_siblings`（`$ref` 兄弟删除，停止下探） | ✅ | ❌ |
| `inject_empty_properties`（空对象补 `properties`） | ✅ | ❌ |
| `strip_numeric_constraints`（integer/number 的 minimum/maximum/exclusive*/multipleOf 删除） | ❌ | ✅ |
| `oneOf` → `anyOf` 合并 | ✅ | ✅ |

`openai::sanitize_tool_schema`（`openai/mod.rs:76`）按 `quirks.strict_schema` 分派
（`StrictSchema::OpenAi` → 上面的公共清洗；`StrictSchema::DeepSeek` →
`providers/deepseek.rs:55` 的 `strict_schema`，保留 `$ref` 兄弟、展开 `anyOf` 内 `$ref`、
合并单成员 `allOf`、类型列表拆 `anyOf`、丢弃非五白名单的 string `format`）。

### 3.4 `internal/auth/`——鉴权与登录（4 文件，1538 行）

| 文件:行 | 关键类型 | 职责 |
|---|---|---|
| `auth.rs` | `DeviceCodePrompt:17`、`DeviceCodeHandler:33`（`new:37`、`show:49`）、`AuthError:68`（Message/Io/Json/Http/Reply/Store）、`AuthContext:98`（api_key + account_id + api_base）、`Shell<S>:116`（`new:127`、`hold:150`：先 refresh 锁后 store 锁，跨 clone/进程串行）、`Held:162`、`Remembered:180`（`live:184` 在过期前 skew 秒内直发记忆凭据）、`token_expired:241`、`send_json:214`/`send_bytes:227` | 所有 `Authenticator` 的公共壳：凭据来源 + store + 设备码回调 + 刷新锁 + 记忆凭据 |
| `auth/store.rs` | `TokenStore:30`（load/save/delete/lock 四方法，记录是 JSON 文本、key 由 provider 命名如 `chatgpt`/`copilot`）、`StoreLock:57`（`new:72` 持任意 guard）、`MemoryTokenStore:109`、`FileTokenStore:159`（`new:167`、`with_lock_wait:177`、`path:185`）、`FileStoreError:257`（NotAFile/TooLarge/NotNarrowed/Busy）、`RECORD_LIMIT:296`（64 KiB）、`LOCK_WAIT:358`（默认 2 分钟）、`read_private:304`/`write_private:381`/`load_record:429`/`save_record:440` | 文件 token 存储：`<dir>/<key>.json` 整写（临时文件 rename + Unix 目录 sync）、0600/0700、**load 拒绝符号链接/非常规文件/超 64 KiB**，Unix 下读前收窄为 owner-only；`<dir>/<key>.lock` 文件锁跨进程（`try_lock` 轮询，进程死亡即释放） |
| `auth/loopback.rs` | `LoopbackHost:41`（Ipv4/Localhost）、`LoopbackError:51`（Bind/Io/TimedOut/Refused/Stopped）、`Loopback:74`（`new:87`、`with_app_name:104`、`listen:119`）、`Listener:200`（`redirect_uri:208`、`code:220`）、`Received:228`（`code:235`、`succeeded:240`、`failed:245`）、`parse_callback:268`、`Serving::serve:311` | 浏览器 sign-in 的**一次性回环监听**：绑 127.0.0.1（Localhost 再加同口 IPv6），独立线程 `sign-in-listener`，读 GET 回调、校验 `state`（重复即 mismatch）、收 `code`，浏览器侧等 `succeeded/failed` 出页；端口占用报 `LoopbackError::Bind`（`AddrInUse`）；请求头上限 16 KiB、流超时 10s、token 交换等待 120s |

### 3.5 `internal/mod.rs`——杂件（169 行）

- `object!` 宏（:24）：像 `json!` 但每个值 `Value::from` 移入，不复制。
- `set_fields`（:34）：按出现序拼只含 `Some` 的字段表。
- `credential_header`（:74）：设凭据头并 `set_sensitive(true)`（请求 `Debug` 打码）。
- `session_id`/`request_session_id`（:68/:88）：cache key 作会话头 id，无则新 id。
- `LogTarget`/`trace_json`（:97/:106）：`rig::completions` / `rig::streaming` 两个 TRACE 目标。
- `named_dialect`（:126，`serialize:130` / `deserialize:146`）：**dialect 注册制 serde**——
  序列化只写注册名，未注册或**被改过**的 dialect 持久化即报错（「an unregistered or
  modified … dialect cannot be persisted by name」）；反序列化按名回查家族常量，未知名即错。
  两个家族的 `Dialect` serde 都走它（openai `wire.rs:571`、anthropic `wire.rs:197/204`）。
- `refuse_all`（:44）：把一组选项按 reason 全部拒写（unsupported）。
- `with_query_pairs`（:163）：percent-encoded 追加 query（保 cursor 分隔符、防注入）。

### 3.6 两大兼容族本体（不在 internal/）

**OpenAI 族** = `providers/openai/wire/`：`Dialect`（`wire.rs:524`，字段 name/base_url/
api_key_env/base_url_env/request_id_header/alternate_auth/quirks）+ `Quirks`（`wire.rs:303`，
`#[non_exhaustive]`，约 40 个字段：auth/routing/completion_route/routes_by_catalog/各路径/
supports_tools/strict_tools_prefix/strict_schema/supports_response_format/rewrite/embedding/
rerank/responses/catalog_priced/session_header/…，基线 `Quirks::openai():234`）+
`DialectHooks`（`wire.rs:253`，可执行扩展：default_endpoint/model_route/completion_envelope/
modality_envelope/model_listing，存 `static`，指针相等）+ `OpenAIConfig`（`wire.rs:593`，
`with_key:648`/`from_env_with:692`/`with_route:807`）。wire 本体：`Chat`（chat.rs:41 +
`ChatDecoder:1171`，`classify:1797` 委托 `classify_chat_completions_frame`）、`Responses`
（responses_api/wire.rs:24，decoder `classify:966` 委托 `classify_responses_payload:115`）、
modality.rs 的 `Embeddings:424`/`Transcriptions:680`/`Images:857`/`Speech:1109`/
`Models:1281`/`HookedModels:1392`/`Rerank:1443`/`Verify:1594`（构造器 wire.rs:834、
modality.rs:236-270）、`OpenAiWire` 双路由（route.rs:63，`routed:82`：配置 route →
catalog 行（`routes_by_catalog`）→ 模型 hook → dialect 默认）。

**Anthropic 族** = `providers/anthropic/wire.rs`：`Dialect:33` + `Quirks:53`
（`anthropic():118`：strict_tool_schemas=true/max_tokens ByModel/ToolInputStreaming::Eager；
`gateway():135`：strict_tool_schemas=false/max_tokens Fixed(4096)/cache_ttl_pricing=false——
**两族基线差就落在这**）+ `Auth:88`（ApiKey/OptionalBearer）+ `ToolInputStreaming:105`
+ `Messages` wire（:507，`encode_with:657`，`impl Wire:698`，decoder:746 →
`MessagesDecoder` streaming.rs:265，`classify:665` 委托 `classify_tagged_frame`）+
`Models:42`/`Verify:127`（modality.rs）+ `AnthropicConfig:329`（`with_key:375`/
`from_env_with:394`/`completion:436`）。


## 4. How：薄包装到底有多薄

### 4.1 配方：模型常量 + `PROVIDER_NAME` + 一行 vendor 宏

0.42 时代薄包装是「unit struct + `Provider` impl + `HasCompletion` + profile trait」；
0.46 时代**没有 vendor struct、没有 trait impl**——差异全在 dialect 常量里，
vendor 模块只是把差异挂到共享 wire 上。最薄的 `providers/mira.rs` 全文 19 行：

```rust
pub const PROVIDER_NAME: &str = "mira";

crate::client::macros::openai_vendor!(crate::providers::openai::wire::MIRA, "Mira");
```

`openai_vendor!`（`crates/rig-core/src/client/macros.rs:55`）只生成两个函数：
`from_env()`（`OpenAIConfig::from_env_with(&dialect)?.client()`）与
`new(api_key)`（`OpenAIConfig::with_key(&dialect, api_key).client()`），
都是共享 reqwest 传输上的 `OpenAI` 客户端（`http_client!` 宏，macros.rs:8，生成
`config()`/`connect`/`client`）。于是 `deepseek::from_env()?.chat(..)` 返回的
`Model<Chat>` 与 `OpenAI::from_env()?.chat(..)` 是**同一个类型**，只有配置不同。

全仓 vendor 宏调用点（回源码 grep 核实，共 26 处）：

| 族 | vendor（宏调用位置） |
|---|---|
| OpenAI 22 家 | `azure.rs:49`、`chatgpt/mod.rs:73`、`deepseek.rs:346`、`doubleword.rs:48`、`groq.rs:45`、`huggingface.rs:56`、`hyperbolic.rs:54`、`llamacpp/mod.rs:23`、`minimax.rs:86`、`mira.rs:19`、`mistral/mod.rs:31`、`moonshot.rs:57`、`opencode.rs:47`（Zen）+`:48`（Go）、`openrouter/mod.rs:45`、`perplexity.rs:25`、`together/mod.rs:29`、`venice/mod.rs:38`、`xai/mod.rs:68`、`xiaomimimo.rs:48`、`zai.rs:58` |
| Messages 6 家（`anthropic_vendor!`，macros.rs:88，生成 `Anthropic` 客户端的 `anthropic_from_env`/`anthropic_new`） | `minimax.rs:87`、`moonshot.rs:58`、`opencode.rs:54`+`:60`（Zen/Go）、`xiaomimimo.rs:49`、`zai.rs:59`、以及 ollama（走 `Ollama::anthropic_completion`，见 4.4） |

### 4.2 差异全部住在 `Dialect`/`Quirks` 里（逐家差异点回源码）

OpenAI 族 25 个 dialect 常量（`providers/openai/wire/dialects.rs`，注册表
`registry.rs:40 OPENAI_DIALECTS`，`by_name:562`/`all:567` 反查注册表）：

| dialect:行 | base_url | 关键差异（quirks 摘录） |
|---|---|---|
| `OPENAI:31` | `https://api.openai.com/v1` | `completion_route: Route::Responses`、`request_id_header: x-request-id`、`OutputCap::OpenAiReasoningFamilies` |
| `AZURE:51` | 无（account resource endpoint） | `Auth::ApiKeyHeader` + `alternate_auth: AZURE_TOKEN→Bearer`、`Routing::AzureDeployment`（deployment 进 URL + `api-version` query）、body 无 model 字段、`verify_path: ""`、transcription 走 `/audio/translations`、`AZURE_API_VERSION`/`AZURE_AUDIO_API_VERSION`（默认 2024-10-21 / 2025-04-01-preview，:18-27） |
| `DEEPSEEK:78` | `https://api.deepseek.com` | `strict_tools_prefix: "/beta"` + `root_relative_routes`、`strict_schema: StrictSchema::DeepSeek`、`supports_response_format: false`（走 `json_object`）、`verify_path: /user/balance`、`BodyRewrite::DeepSeek`、`reasoning_field: reasoning_content` |
| `GROQ:102` | `https://api.groq.com/openai/v1` | `request_id_header: x-request-id`、Responses 无 `include` |
| `HYPERBOLIC:120` | `https://api.hyperbolic.xyz` | **无工具**（supports_tools=false）、自有路径 `/v1/…`、自有 image/speech body |
| `MIRA:145` | `https://api.mira.network` | **无工具**、拒 `stream_options`、可回裸 JSON 字符串（`accepts_bare_string_reply`）、`BodyRewrite::Mira`（content part 拍平成字符串）、`verify_path: /user-credits` |
| `PERPLEXITY:168` | `https://api.perplexity.ai` | **无工具**、`BodyRewrite::Perplexity`（text-only content 拍平）、`verify_path: ""`（无免费验凭证端点） |
| `TOGETHER:186` | `https://api.together.xyz`（裸 host） | 路径自带 `/v1`、无 response_format（per-model，schema 丢弃告警）、embedding 不收 `usage`/`encoding_format`/`user` |
| `HUGGINGFACE:212` | `https://router.huggingface.co` | chat 在 `/v1` 下但 verify/transcription/image 根相对 → `model_is_modality_path: true`（端点 = `/{model}`）、`ImageBody::HuggingFace`（回图像字节非 JSON 信封）、`SubRoute` 子路由（wire.rs:53：HFInference/Together/SambaNova/Fireworks/Hyperbolic/Nebius/Novita/Custom，`with_sub_route` wire.rs:756） |
| `LLAMACPP:237` | `http://localhost:8080/v1`（`LLAMACPP_API_BASE_URL`） | `Auth::OptionalBearer`（本地 daemon 无 key 时不带 Authorization）、`verify_path: /props`、8 条根相对管理路由、`BodyRewrite::LlamaCpp`、**族内唯一 rerank**（`/rerank`，max_documents 1024）、embedding 不收 width（`DimensionsField::Ignored`） |
| `MISTRAL:284` | `https://api.mistral.ai`（裸 host） | `request_id_header: mistral-correlation-id`、`later_system: Leading`、`stream_include_usage: false`、`BodyRewrite::Mistral`、embedding `dimensions: OutputDimension`（Codestral Embed 用 `output_dimension`） |
| `OPENROUTER:316` | `https://openrouter.ai/api/v1` | `native_finish_reason: true`（转发上游 finish reason）、`response_format_with_tools: true`、不收 file id、`BodyRewrite::OpenRouter`、transcription 走 JSON body（`TranscriptionBody::InputAudioJson`）、Responses system 走 input 消息 |
| `VENICE:347` | `https://api.venice.ai/api/v1`（`VENICE_BASE_URL`） | 自有图像端点 `/image/generate` + `ImageBody::Venice`（width/height + base64 payload） |
| `DOUBLEWORD:365` | `https://api.doubleword.ai/v1` | embedding widths + `refuse_zero_width`、`reliable_reasoning_count: false`、Responses 无 ciphertext |
| `ZAI:396` / `ZAI_CODING:413` | `https://api.z.ai/api/paas/v4` / `…/coding/paas/v4`（`ZAI_API_BASE`） | 额外 finish reason：`model_context_window_exceeded→Length`、`sensitive→ContentFilter`；coding 端点 = 同 dialect 换 base |
| `MINIMAX:419` / `MINIMAX_CHINA:441` | `https://api.minimax.io/v1` / `https://api.minimax.cn/v1` | 自有 image `/image_generation`、audio `/t2a_v2` + MiniMax image/speech body |
| `MOONSHOT:447` / `MOONSHOT_CHINA:471` | `https://api.moonshot.ai/v1` / `https://api.moonshot.cn/v1` | 拒 `json_schema`、`BodyRewrite::Moonshot`、Responses 用 `developer` role 收 system、`include` 只收 web search 字段 |
| `XIAOMIMIMO:477` | `https://api.xiaomimimo.com/v1`（`XIAOMI_MIMO_API_BASE`） | `reasoning_field: reasoning_content`（每条 assistant 都回） |
| `COHERE:494` | `https://api.cohere.ai/compatibility/v1` | 纯 `Dialect::gateway`（零 quirk 覆盖） |
| `OLLAMA:503` | `http://localhost:11434/v1`（`OLLAMA_API_BASE_URL`） | `Auth::OptionalBearer`、`base_url_env_path: "/v1"`（env 给 daemon 根）、`BodyRewrite::Ollama`（拒 `num_ctx`/`options`，只有原生路由能发）、`catalog_priced: false` |
| `OPENCODE:524` / `OPENCODE_GO:550` | `https://opencode.ai/inference`（`OPENCODE_BASE_URL`）/ `…/go` | `routes_by_catalog: true`（哪个模型走哪个 API 由 catalog 行定）、chat `/openai/v1/chat/completions`、responses `/openai/v1/responses`、models `/v1/models`、`verify_path: ""`；Go 加 `session_header: x-opencode-session`（cache key 路由会话） |

注册表外的 3 个 `Dialect`：`xai::DIALECT`（`providers/xai/mod.rs:44`：
`completion_route: Responses`、`ResponsesContract::Xai`（成功回包用错误信封体、
完成工具调用在 `output_item.done`）、`image_body: Xai`、`verify_path: /v1/api-key`）、
`chatgpt::DIALECT`（`providers/chatgpt/mod.rs:40`，见 §5.1）、
`copilot::wire::DIALECT`（`providers/copilot/wire.rs:36`，见 §5.2）——
三者也都在 `OPENAI_DIALECTS` 注册表内（registry.rs:40 末三位），named_dialect 持久化同样生效。

Messages 族 8 个 dialect（`anthropic/wire.rs`，`const ALL:173`，`by_name:191`）：
`ANTHROPIC:163`（base `https://api.anthropic.com`、`x-api-key` 头、`request-id` 头、
quirks `anthropic():118`）+ 7 个兼容（`compatible():211` 工厂 = `Quirks::gateway():135` +
`request-id` 头）：`ZAI:239`（`ZAI_ANTHROPIC_API_BASE`）、`MINIMAX:247`
（`MINIMAX_ANTHROPIC_API_BASE`）、`MOONSHOT:256`（**`unsigned_thinking: true`**——
Kimi 的 thinking 无签名）、`XIAOMIMIMO:270`、`OLLAMA:282`（`Auth::OptionalBearer`、
unsigned_thinking、`supports_output_format: false`、catalog_priced: false）、
`OPENCODE:302`、`OPENCODE_GO:311`（加 session 头）。

### 4.3 registry 视角：vendor 如何被注册/连接

- `Format`（registry.rs:72）三族：OpenAi/Anthropic/Gemini；`ProviderId(Kind)`（:371）
  = `(vendor, format)`，构造/反序列化**拒绝未注册 pair**。
- `ProviderId::all():394`：25 OpenAI dialect + 8 Messages dialect + Gemini = 34 个选择；
  `catalog():428`（目录 vendor → 注册选择）、`declare():470`（运行时声明无预置网关/
  本地服务，registry 无法配置它）。
- **双注册 vendor 的主族**（registry.rs:683 `primary()`）：minimax → Anthropic；
  zai/moonshot/xiaomimimo/ollama/opencode/opencode-go → OpenAi。
- catalog-only（registry.rs:308 `CATALOG_ONLY`，5 家）：`aws_bedrock`/`vertexai`/
  `gemini-grpc`/`candle`/`voyageai`——registry 只能「指路」：connect 报
  `ConnectError::CatalogOnly` 说明由哪个 crate 服务。
- `ProviderConfig`（registry.rs:783）：`OpenAi(OpenAIConfig)/Anthropic(AnthropicConfig)/
  Gemini(GeminiConfig)` 可序列化；序列化丢凭据（`Secret`），`with_credential:833` 回填、
  `with_base_url:862` 改端点、`completion_model:897` 产出 `DynModel<Completion>`。
- `ConnectOptions`（:968）/`ConnectError`（含 CatalogOnly/Selection/Unknown/MissingKey）。
- `api_key_envs():595`：按「dialect 自身 → 替代凭据（如 `AZURE_TOKEN`）」给出尝试顺序；
  `requires_credential():607` 判本地 daemon 可免（Ollama/llama.cpp 的 OptionalBearer）。

### 4.4 非薄包装的「准独立」provider（仍复用 internal 共享件）

| provider | 形态 |
|---|---|
| **ollama**（`providers/ollama/` + `ollama.rs`，客户端 `client/ollama.rs`） | 三补全路由：`completion()`（共享 Chat wire，`OLLAMA` OpenAI dialect，client/ollama.rs:46）、`native_completion()`（自家 `/api/chat` wire，`ollama/chat.rs` `Chat:52`，唯一能发 `num_ctx` 等 options）、`anthropic_completion()`（`OLLAMA` Messages dialect，:53）；另有 `/api/embed`（`embedding.rs` `Embeddings:73`）与 `/api/tags`（`model_listing.rs` `Models`）；decoder 用 `internal::wire` 分类 |
| **cohere**（`providers/cohere/`，客户端 `client/cohere.rs`） | `COHERE` OpenAI dialect 共享 chat wire + 自家 `NativeChat`（带引用 citations，chat.rs）+ 自家文本/图像嵌入 `/v1/embed`（embeddings.rs）；streaming.rs 用 `internal::wire` 分类 |
| **voyageai**（`providers/voyageai/`，客户端 `client/voyageai.rs`） | 纯独立 wire（`wire.rs` `VoyageAiConfig` + embedding/rerank 端点，`POST /embeddings` max 1024 docs、`POST /rerank` max 1000 docs），**只做 embedding + rerank**；catalog-only（registry.rs:308）；用 `internal::{credential_header,set_fields}` |
| **gemini**（`providers/gemini/`，客户端 `client/gemini.rs`） | 第三种 wire 形态：GenerateContent + Interactions API 双 wire + cachedContents + 自动缓存 transport（详见 03-02 篇）；decoder 同样走 `internal::wire::classify_tagged_frame` |

### 4.5 vendor 接入流程图（新增一家「OpenAI 兼容」的最短路径）

```mermaid
flowchart LR
    A[在 openai/wire/dialects.rs 加<br/>pub const MYVENDOR: Dialect<br/>（name/base_url/key_env + quirks 差量）] --> B[在 registry.rs:40<br/>OPENAI_DIALECTS 注册 &MYVENDOR]
    B --> C[建 providers/myvendor.rs：<br/>PROVIDER_NAME + 模型常量<br/>+ openai_vendor!(&MYVENDOR, \"MyVendor\")]
    C --> D[providers/mod.rs 挂 pub mod myvendor]
    D --> E{双方言?}
    E -->|是| F[anthropic/wire.rs 加兼容 dialect<br/>（compatible() 工厂 + 差量 quirks）<br/>+ ALL 注册 + anthropic_vendor!<br/>（minimax/moonshot/zai/… 模式）]
    E -->|否| G[done]
    F --> G
    G --> H{能力超出共享 wire?}
    H -->|是| I[在 wire/modality.rs 用<br/>Quirks 的 path/body 字段表达，<br/>或新写 wire + http_client! 客户端<br/>（voyageai/ollama 模式）]
    H -->|否| J[cassette 回归：<br/>crates/rig-cassette/tests/providers/myvendor/<br/>+ fixtures/cassettes/myvendor/]
    I --> J
    J --> K[（可选）models.json 挂 ModelSpec<br/>ProviderId::catalog 自动解析]
```

要点：**named_dialect 注册制是硬约束**——dialect 不加进 `OPENAI_DIALECTS`/`ALL`，
`OpenAIConfig`/`AnthropicConfig` 序列化该 dialect 即报错（mod.rs:126 `named_dialect::serialize`），
宿主不能把别人的 base URL 伪装成注册名。

## 5. 订阅登录类（chatgpt / copilot）

### 5.1 chatgpt：ChatGPT plan sign-in（`providers/chatgpt/`，1811 行）

- **dialect**（mod.rs:40）：base `https://chatgpt.com/backend-api/codex`（`CHATGPT_API_BASE`），
  key `CHATGPT_ACCESS_TOKEN`；`completion_route: Responses` + `ResponsesContract::Codex`
  （**永远流式**，省略 sampling 控制/storage/结构化输出）、`identity: rig`（originator/
  user-agent，`CHATGPT_ORIGINATOR`/`CHATGPT_USER_AGENT`）、`session_header: session-id`、
  `account_id_env: CHATGPT_ACCOUNT_ID`（→ `ChatGPT-Account-Id` 头）、
  `default_instructions`（`CHATGPT_DEFAULT_INSTRUCTIONS`）、`catalog_priced: false`（订阅计费）。
- **auth**（`chatgpt/auth/`）：`AuthSource:73`（`AccessToken{token, account_id}` / `OAuth`）+
  `Authenticator:97`（包 `internal::auth::Shell` + native `BrowserSignIn`），
  `auth_context:147` 解析（OAuth 在 WASM 上不可用）。native（native.rs，658 行）：
  - **浏览器流优先**：`SignInMethod::detect:104`（非 SSH + 图形会话 → Browser），
    `browser::loopback:49`（native/browser.rs）= `internal::loopback::Loopback::new("ChatGPT",
    LoopbackHost::Ipv4, [1455, 1457], "/callback")`——回环监听即 §3.4 的共享件；
    端口被占 → 回退设备码（native.rs:194-223）。
  - **设备码流**：`auth.openai.com/api/accounts/deviceauth/usercode|token`（native.rs:25-26），
    `DeviceCodeHandler::show` 展示，轮询到 token；OAuth 撤销走 RFC 7009（native.rs:31）。
  - 记录存 `FileTokenStore`（key = `chatgpt`，mod.rs:26 `STORE_KEY`），`AuthContext`
    （api_key + account_id）每次请求现读（`Remembered::live` 直发未过期凭据）。
- **模型接入**：`chatgpt::signed_in_config:102` 把 `AuthContext` 变成 `OpenAIConfig`
  （from_env_with_credential）；`client/signed_in.rs` 的 `SignedInModel:72`（`CredentialSource:22`
  trait、`new:89`）让 **catalog 模型每次请求现读刷新凭据**，长会话活过 access token 生命周期
  （chatgpt 的 spec 经 `chatgpt_models.rs` 挂入 `Catalog`）。

### 5.2 copilot：GitHub 会话 token（`providers/copilot/`，2042 行）

- **dialect**（wire.rs:36）：base `https://api.githubcopilot.com`
  （`GITHUB_COPILOT_API_BASE`，alias `COPILOT_BASE_URL`），key `GITHUB_COPILOT_API_KEY`；
  `short_lived_key: true`（会话 token 小时级过期）、`routes_by_catalog: true` +
  模型 hook `routes_through_responses:112`（model id 含 `codex` → Responses，否则 Chat）+
  `hooks.default_endpoint: base_url_from_token`（auth/mod.rs:30——从 token 的
  `proxy-ep=` 段解析 REST base，仅信 `*.githubcopilot.com` host，`proxy.` → `api.`）；
  `strict_tools_by_default: true`、Responses system 走 input。
- **编辑器身份头**（mod.rs:97 `default_headers`）：`copilot-integration-id`、
  `editor-version`、`editor-plugin-version`、`user-agent`、`openai-intent`、
  `x-github-api-version: 2025-04-01`、`X-Initiator`（`agent`/`user` 按请求内容，mod.rs:130）
  等 10+ 头，经 `DialectHooks::completion_envelope`（wire.rs:88）在编码时盖章。
- **auth**（auth/）：`AuthSource`（ApiKey / GitHubAccessToken / OAuth）+
  `Authenticator:97`（包 Shell）；设备流走 `github.com/login/device/code` +
  `login/oauth/access_token`（native.rs:11-12，client_id 硬编码），换得 GitHub token 后
  打 `api.github.com/copilot_internal/v2/token`（mod.rs:22）换 Copilot 会话，两者都存
  `FileTokenStore`（key = `copilot`）。**copilot 不走 loopback**——纯设备码
  （grep 无 loopback 引用）；浏览器回环监听是 chatgpt 与 §3.4 共享件的关系，
  copilot 只用 `DeviceCodeHandler`。
- 直接用法：`OpenAIConfig::with_key(&copilot::DIALECT, session_token)`（mod.rs 头部示例，
  会话 token 以 `tid=…` 形态给入）；`SignedInModel` 接入同 chatgpt（§5.1）。

```mermaid
sequenceDiagram
    participant U as 宿主
    participant A as Authenticator（internal::auth::Shell）
    participant L as internal::loopback::Loopback
    participant S as FileTokenStore（<dir>/chatgpt.json）
    participant W as OpenAiWire（Responses/Chat）
    U->>A: sign_in()
    A->>L: listen(state, deadline)（端口 1455/1457）
    A-->>U: SignInPrompt::Browser(authorize_url)
    U->>L: 浏览器打开 provider，回调 /callback?code&state
    L-->>A: Received.code()（state 已校验）
    A->>A: 换 token（auth.openai.com/oauth/token）
    A->>S: save("chatgpt", record)（0600 + 文件锁）
    L-->>U: succeeded()（浏览器出「Signed in」页）
    Note over A,W: 每次请求：Remembered::live 直发；<br/>过期则 hold(lock) 刷新回写
    U->>A: auth_context(http)
    A->>S: load（必要时刷新）
    A-->>W: AuthContext{api_key, account_id}
```

## 6. 边界与坑

- **internal 的 `pub` 是有意的接缝**：`internal::wire`、`internal::wire_ids`、
  `internal::auth::{TokenStore,FileTokenStore,…}`、`internal::loopback` 是 `pub mod`，
  树外 crate 确实在用——`rig-bedrock`（`src/request.rs:19` 用 `WireIds`、
  `src/completion.rs:425` 用 `legal_call_id`）；但它**不是稳定用户 API**，
  0.45/0.46 重写已把 36 文件砍到 11 文件，重命名/收缩随时发生。
- **帧分类纪律**：已知帧解失败必须 `Corrupt`，禁止降级 `Unknown` 静默吞；
  新增负载类型走 `classify_*` 的显式分类（`classify_or`/`classify_or_untagged` 组合），
  不要用 untagged enum 猜帧。
- **dialect 持久化 = 只写注册名**：改了 `Quirks` 字段值再序列化 → 报错
  （`by_name(name) == Some(self)` 失败）。要改行为走 `OpenAIConfig::with_base_url/
  with_route/with_sub_route` 等配置覆盖，不要复制一份 dialect。
- **OptionalBearer 的陷阱**：Ollama/llama.cpp 本地 daemon 无 key 时**不带**
  Authorization 头（`wire/auth.rs:128`：`OptionalBearer + 空 key → 不发`）；
  但 `llama-server` 没开 `--api-key` 时**拒绝**带 Authorization 头的请求
  （dialects.rs:240 注释）。
- **FileTokenStore 安全面**：只读非常规文件、拒符号链接、64 KiB 上限、
  Unix 读前收窄 0600（`read_private:304`）；跨进程靠 `<key>.lock` 文件锁，
  默认等 2 分钟（`LOCK_WAIT:358`），超时 `FileStoreError::Busy`——宿主
  并发刷新超时会失败，不是死锁。
- **copilot 的 token 路由**：base URL 从 token 的 `proxy-ep=` 段解析（auth/mod.rs:30），
  只信任 `*.githubcopilot.com`；自定义非 GitHub host 必须显式 `with_base_url`。
- **xAI 的错误信封**：`ResponsesContract::Xai`（wire.rs:193）——成功 HTTP 体可能是
  错误信封，解码器经 `classify_reply_or_message_envelope` 处理（§3.1）。
- **venice 的图像是自有端点**：`image_generation_path: /image/generate` +
  `ImageBody::Venice`（dialects.rs:347），不是 OpenAI 的 `/images/generations`；
  转录/语音同理走方言路径。

## 7. 自检问题

1. 0.46 的 `providers/internal/` 还剩几个文件？它们各管什么？（答：11 个：
   wire 分类器 / wire_ids / schema / auth×4 / mod 杂件；帧机、SSE transport、
   compat 引擎已全部不存在。）
2. 一个厂商说「OpenAI Chat + SSE」但 finish reason 词表不同（如 ZAI），
   差异写在哪、怎么不碰共享 `ChatDecoder`？（答：`Dialect.quirks.finishes`
   映射表，`Quirks:303` 字段，dialects.rs:396。）
3. `internal::wire::classify_chat_completions_frame` 为什么不能只看 `type` 字段？
   它用什么判「这是 chunk」？（答：Chat wire 无判别符，用
   `object: chat.completion.chunk` 或 `choices` 存在性作可辨识性代理。）
4. ChatGPT 的浏览器 sign-in 与 Copilot 的设备码登录分别用了 internal 的哪些件？
   谁不用 loopback？（答：chatgpt 用 `loopback` + `FileTokenStore` + `Shell` +
   `DeviceCodeHandler`；copilot 只用 `FileTokenStore` + `Shell` +
   `DeviceCodeHandler`，不用 loopback。）
5. 把 `MOONSHOT` 的 Quirks 改一个值后序列化 `OpenAIConfig` 会发生什么？为什么？
   （答：`named_dialect::serialize` 报「unregistered or modified dialect cannot
   be persisted by name」——`by_name(name) == Some(self)` 按值比较失败。）
6. `WireIds::for_target` 遇到 history 里一个托管项的 `hosted_pair` id，
   别名规划如何避让？（答：先收集托管 pair 的 wire id 进 `used` 集合，
   `tool-<n>` 别名循环跳过已用 id，wire_ids.rs:41-45、71-77。）
