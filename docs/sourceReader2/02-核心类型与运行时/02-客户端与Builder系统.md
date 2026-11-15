# 02-02 · 客户端与 Builder 系统：Provider 配置 + wire 构造器、Catalog、AgentBuilder

> 同步基线：workspace 0.46.0（2026-11 核对）
>
> 0.45 的模型契约重写删除了泛型 `Client<P,H>` / `ClientBuilder<P,H>` / `Provider` trait /
> `HasCompletion` / `CompletionClient`。0.46 的"客户端侧"是：**每个 provider 一个配置结构**
> （`OpenAIConfig` / `GeminiConfig` / `AnthropicConfig`）+ **`http_client!` 宏**生成的客户端
> （配置挂在 `DynHttpClient` 上，用 `connect`/`client` 接线）+ 每个能力一个 **wire 构造器方法**
> （`client.completion(openai::GPT_5_2) -> Model<OpenAiWire>`）；"按 vendor/model 字符串选模型"
> 走 **catalog**（`Catalog::connect` / `ProviderConfig` / `ConnectOptions` / `Connector`）。
> Agent 侧的 Builder 则是 `AgentBuilder`（builder.rs:526 `new(model)`）与 `ExtractorBuilder`
> （extractor.rs:89）。本篇逐层拆。

## 1. 定位

本篇覆盖两条链：
- **客户端链**（怎么连、怎么选模型、怎么得到 `Model` 值）：
  `配置 + http_client! → client.connect(http) → client.completion(id) → Model<W>`；以及
  `catalog（vendor/model 字符串）→ ProviderConfig → completion_model → DynModel`；
  以及注册表 `Providers/registry`（`ProviderId` / `ProviderConfig` / `ConnectOptions` / `ConnectError`）。
- **Builder 链**（Agent / Extractor 怎么装配）：
  `AgentBuilder::new(model) → 链式配置 → build() → Agent`；
  `ExtractorBuilder::<T>::new(model) → build() → Extractor<T>`。

```mermaid
flowchart LR
    subgraph Client["客户端链：配置 + wire 构造器"]
        Cfg["*Config（OpenAIConfig / GeminiConfig / AnthropicConfig）"]
        ClientStruct["客户端 struct（http_client! 生成）"]
        M["Model<W>"]
        Cfg -- "connect(http)/client()" --> ClientStruct
        ClientStruct -- "completion/responses/chat/embedding/..." --> M
    end
    subgraph Catalog["Catalog 链：vendor/model 字符串"]
        Cat["Catalog::builtin()"]
        PD["ProviderId / ProviderConfig"]
        DM["DynModel<Completion>"]
        Cat -- "connect(\\"anthropic/claude-opus-5-5\\")" --> DM
        Cat -- "resolve → ProviderConfig" --> PD
        PD -- "completion_model(...)" --> DM
    end
    subgraph Builder["Builder 链"]
        AB["AgentBuilder::new(model)"]
        Agent["Agent"]
        EB["ExtractorBuilder::<T>::new(model)"]
        Extractor["Extractor<T>"]
        AB -- "build() → Agent" --> Agent
        EB -- "build() → Extractor" --> Extractor
    end
```

## 2. Why（设计初衷）

1. **不再有"能力 trait 矩阵"**。0.44 用 `HasCompletion` / `CompletionClient` 在编译期表达能力；
   0.46 每个 provider 客户端自己写一个能力方法（`completion` / `embedding` / `rerank`…），
   方法的存在就是能力的存在，签名不再经过 trait 间接层。代价是能力方法在每家重复写（由
   `http_client!` + 手写构造器承担），换来：用户 `client.completion(id)` 的类型直接是
   `Model<OpenAiWire>`，没有 blanket trait 转发。
2. **客户端 = 配置 + 传输，二象性**。`http_client!` 宏（macros.rs:8）生成 `$client { config, http: DynHttpClient }`；
   `$config::connect(http)`（macros.rs:32）把配置放到显式传输上，`$config::client()`（macros.rs:43，reqwest
   特性下）挂到进程共享的 reqwest 客户端。`connect` 把 `impl HttpClientExt` 擦成 `DynHttpClient`，
   所以多个 provider 可以共享同一个连接而无需泛型参数。
3. **配置可序列化，凭证永不落盘**。`OpenAIConfig`（wire.rs:593）字段 `api_key: Secret`（`Secret`
   的 `Serialize` 丢弃值），余下 base_url / dialect / route / api_version / auth / … 全部 `#[serde]`。
   反序列化回来 `Secret` 为空，由宿主用 `with_credential`（registry.rs:833）重新注水。
4. **模型选型从"字符串"进 catalog**。`Catalog::connect("vendor/model")`（registry.rs:1107）
   解析引用 → 从环境取 key → 构配置 → 用 catalog 事实编码与计价。`ProviderConfig` 是显式、
   可序列化的配置（registry.rs:783），`ConnectOptions` 是"缺省即取默认"的接法（registry.rs:968）。
5. **Builder 扁平化**。Agent 装配不再有"类型状态机（Missing → 真传输）"；`AgentBuilder` 就是一个
   结构体，方法就地改 `AgentConfig`，`build()`（builder.rs:462）直接返回 `Agent`（completion.rs:204）。

## 3. What：0.46 的真实形状

### 3.1 `http_client!` 宏 — 每个 provider 客户端的骨架（`crates/rig-core/src/client/macros.rs:8`）

```rust
macro_rules! http_client {
    ($(#[$meta:meta])* $client:ident, $config:ident) => {
        #[derive(Clone, Debug)]
        pub struct $client {
            config: $config,
            http: $crate::http_client::DynHttpClient,
        }
        impl $client {
            pub fn config(&self) -> &$config { &self.config }
            pub(crate) fn model<W>(&self, wire: W) -> $crate::driver::Model<W> {
                $crate::driver::Model::new(wire, self.http.clone())
            }
        }
        impl $config {
            pub fn connect(self, http: impl HttpClientExt + 'static) -> $client {
                $client { config: self, http: DynHttpClient::new(http) }
            }
            #[cfg(feature = "reqwest")]
            pub fn client(self) -> $client { self.connect(rig_reqwest::shared()) }
        }
    };
}
```

宏为 `$client`（如 `OpenAI`）和 `$config`（如 `OpenAIConfig`）各生成：
- 客户端持有 `config: $config` + `http: DynHttpClient`；
- `config()` 取回配置；
- crate 私有的 `model(wire) -> Model<W>`：把 wire 挂到同一传输上（`Model::new(wire, http)`）；
- `$config::connect(http)` / `$config::client()`：接线到显式 / 共享传输。

`$client` 自带的**能力方法**由各 provider 手写在其 impl 里（见 3.2）。`openai_vendor!` / `anthropic_vendor!`
（macros.rs:55/:88）为 OpenAI 形态 / Anthropic 形态的薄包装厂商生成 `from_env()` / `new(api_key)`。

### 3.2 OpenAI 客户端 — `crates/rig-core/src/client/openai.rs`

```rust
http_client!(
    /// An OpenAI-shaped provider: its [`OpenAIConfig`] on a transport.
    OpenAI, OpenAIConfig
);

impl OpenAI {
    #[cfg(feature = "reqwest")]
    pub fn new(api_key: impl Into<crate::wire::Secret>) -> Self { OpenAIConfig::new(api_key).client() }   // +43
    #[cfg(feature = "reqwest")]
    pub fn from_env() -> Result<Self, EnvError> { Ok(OpenAIConfig::from_env()?.client()) }                 // +51

    pub fn completion(&self, model: impl Into<String>) -> Model<OpenAiWire> { self.model(self.config.completion(model)) } // +57
    pub fn responses(&self, model: impl Into<String>) -> Model<Responses> { ... }                          // +62 POST /responses
    pub fn chat(&self, model: impl Into<String>) -> Model<Chat> { ... }                                    // +67 Chat Completions
    pub fn embedding(&self, model: impl Into<String>, ndims: Option<usize>) -> Model<Embeddings> { ... }   // +72
    pub fn rerank(&self, model: impl Into<String>) -> Model<Rerank> { ... }                                // +77
    pub fn transcription(&self, model: impl Into<String>) -> Model<Transcriptions> { ... }                 // +82
    #[cfg(feature = "image")]  pub fn image_generation(...) -> Model<Images> { ... }                       // +89
    #[cfg(feature = "audio")]  pub fn audio_generation(...) -> Model<Speech> { ... }                       // +96
    pub async fn list_models(&self) -> Result<ModelList, ProviderError> { ... }                            // +101
    pub async fn verify(&self) -> Result<(), ProviderError> { ... }                                        // +112 打 VERIFY_PATH 验凭据
}
```

每个能力方法形如：`self.model(self.config.completion(model))` —— 配置先把它自己的 wire 构造出来
（`OpenAIConfig::completion`，wire.rs:823），`http_client!` 的 `model()` 再把它挂到传输上。
模型常量（`openai::GPT_5_2` 等）在 `crates/rig-core/src/providers/openai/mod.rs`。

### 3.3 配置结构 — `OpenAIConfig`（`crates/rig-core/src/providers/openai/wire.rs:593`）

```rust
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OpenAIConfig {
    pub api_key: Secret,          // 从不序列化（Secret 弃值）
    pub base_url: String,
    pub dialect: Dialect,         // OPENAI / AZURE / DEEPSEEK / GROQ / OLLAMA / … 之一
    pub route: Option<Route>,     // completion 走 Responses 还是 Chat
    pub api_version: Option<String>,      // Azure 的 api-version
    pub audio_api_version: Option<String>,
    pub auth: Auth,               // 凭证以何 header 发送
    pub sub_route: Option<SubRoute>,      // Hugging Face 子厂商
    pub account_id: Option<String>,       // ChatGPT-Account-Id
    pub instructions: Option<String>,
    pub identity: Option<CallerIdentity>,
    pub system_instructions: Option<SystemInstructionsPlacement>,
}
```

构造器（wire.rs:640 起）：`new(api_key)`（官方 OpenAI）、`with_key(dialect, key)`（任意 dialect）、
`from_env()` / `from_env_with(dialect)`（读 `OPENAI_API_KEY` + 可选 `OPENAI_BASE_URL`，Azure 还读
`AZURE_API_VERSION`）、`with_base_url` / `with_route` / `with_api_version` / `with_instructions` /
`with_dialect` / `with_system_instructions_placement`。wire 构造器 `completion` / `responses` / `chat`
（wire.rs:823/828/834）各返回对应 wire 值。

Gemini 同构：`GeminiConfig`（`crates/rig-core/src/providers/gemini/mod.rs:67`）更薄（`api_key` + `base_url`），
客户端在 `crates/rig-core/src/client/gemini.rs`（同样 `http_client!` 生成），能力方法
`completion` / `interactions` / `embedding` / `rerank` / `transcription` / `image_generation` /
`audio_generation`。Anthropic 同构：`AnthropicConfig`（`providers/anthropic/wire.rs` 函数：AnthropicConfig 偏移：+329）为 Messages 形态。

### 3.4 环境变量辅助 — `crates/rig-core/src/client/env.rs`

`env::required(name) -> Result<String, EnvError>`（env.rs:38，缺失或非 Unicode 即错）、
`env::optional(name) -> Result<Option<String>, EnvError>`（env.rs:45，缺失 `Ok(None)`，值非法即错）。
`EnvError`（env.rs:15）两个变体：`Variable { name, source: VarError }`（缺失/非 Unicode）、
`Invalid { name, detail }`（值在但不可用）。无凭据的本地 provider（ollama、llamacpp）用 `Secret`
空值；`Client::new` / `from_env` 只在 reqwest 特性下存在（走共享客户端）。

### 3.5 Catalog 选型链 — `crates/rig-core/src/catalog/{mod,connector}.rs` + `providers/registry.rs`

**Catalog**（mod.rs:89）持 `entries: Arc<Vec<Entry>>`（每项 `row` + `spec`）。`Catalog::builtin()`
（mod.rs:133，`include_str!("models.json")` 生成，models.dev 数据）、`resolve(reference) -> Result<Resolved, NotFound>`
（mod.rs:186，`vendor/model` 拆在第一个 `/`）。分层：`builtin` → 可再叠 `with_models_dev` →
`with_overrides`。

**按字符串连模型**（registry.rs:1107，`reqwest` 特性下）：

```rust
#[cfg(feature = "reqwest")]
pub fn connect<'a>(&self, model: impl Into<ModelSelector<'a>>)
    -> Result<DynModel<Completion>, ConnectError> {
    self.connect_with(model, ConnectOptions::new())
}

// Catalog::connect("anthropic/claude-opus-5-5")?  // ANTHROPIC_API_KEY
// Catalog::builtin().connect("deepseek/deepseek-chat")?  // DEEPSEEK_API_KEY
```

`connect_with`（registry.rs:1141）实现：解析引用 → `ProviderId::catalog` 定 vendor → 环境取 key →
`registered.config(...)` / `config_from_env()` → 套 account_id / base_url / http 选项 →
`config.completion_model(model, http, facts)`（registry.rs:897）。`completion_model` 对三族
`ProviderConfig` 分派，返回 `DynModel<Completion>`，并用 catalog 的 `ModelFacts` 编码与计价。

**ProviderConfig**（registry.rs:783）带 family tag 的可序列化配置：

```rust
pub enum ProviderConfig {
    #[serde(rename = "openai")]    OpenAi(openai::wire::OpenAIConfig),
    #[serde(rename = "anthropic")] Anthropic(anthropic::wire::AnthropicConfig),
    #[serde(rename = "gemini")]    Gemini(gemini::GeminiConfig),
}
```

方法：`id()` / `vendor()` / `format()` / `is_unauthenticated()`（`Secret` 序列化后为空）/
`with_credential(api_key)`（registry.rs:833 重新注水）/ `base_url()` / `with_base_url()` /
`completion_model(...) -> DynModel<Completion>`（registry.rs:897）/ `completion_handler(...) -> ErasedHandler`
（registry.rs:874，经 `ModelAdapter` 变成 serve 处理器）。

**ConnectOptions**（registry.rs:968）：`api_key` / `account_id` / `http` / `format` / `base_url` 均可选，
缺省走环境 key / 共享 reqwest / catalog 行的 family / dialect 默认 base URL。`Debug` 脱敏
（registry.rs:1027）。

**ProviderId**（registry.rs:371）：`(vendor, format)` 对，构造/反序列化拒绝未注册组合；
`new` / `catalog` / `declare`（运行时声明新厂商，registry.rs:470）/ `resolve` / `all` /
`requires_credential` / `short_lived_key` / `catalog_priced`。`SelectionError`（registry.rs:733）与
`ConnectError`（registry.rs:1042：`Malformed` / `CatalogOnly` / `NotFound` / `Selection` / `MissingKey` /
`Provider` / `Env` / `NoHttpClient`）。

**Connector**（connector.rs:196）——"应用可用模型 + 如何到达"的运行期容器：`Connector::default()`
（builtin catalog）、`provide(vendor, provider)`（注册 `impl Provide`，connector.rs:272）、
`wrap_http(wrap)`（包装每个 HTTP 客户端）、`add_sign_in` / `provider` / `catalog_mut` /
`connect(reference) -> Result<(Arc<ModelSpec>, ErasedHandler), ConnectError>`（connector.rs:312）。
`SignIn`（connector.rs:23，订阅计划签入）与 `Provide`（connector.rs:54，运行期声明 vendor 如何到达）
是两条扩展面。`ModelStatus`（connector.rs:168）描述模型可用性（`Usable`/`NoTools`/`NoKey`/…），
`Connector::status` / `statuses` / `reachable` 供模型选择器用。

## 4. How：一条调用链的完整走读

### 4.1 客户端构造 → Model → call

```mermaid
sequenceDiagram
    participant U as 用户
    participant CFG as OpenAIConfig
    participant C as OpenAI(client)
    participant M as Model<OpenAiWire>
    participant T as Transport (DynHttpClient)
    U->>CFG: OpenAIConfig::from_env()?   // 读 OPENAI_API_KEY (+BASE_URL)
    U->>C: .client()                     // connect(rig_reqwest::shared())
    U->>C: .completion(openai::GPT_5_2)
    C->>CFG: config.completion(id) -> OpenAiWire
    C->>M: self.model(wire)  // Model::new(wire, http.clone())
    U->>M: call(CompletionRequest::new("Capital of France?"))
    M->>T: wire.encode + transport.send(...)  // driver.rs Transport<W>
    T-->>U: CompletionResponse
```

`OpenAIConfig::from_env()`（wire.rs:681）→ `from_env_with(&OPENAI)`（wire.rs:692）→
`with_key` + 覆写 base_url/auth/azure 版本。`.client()`（macros.rs:43）挂在共享 reqwest。
`.completion(id)`（openai.rs:57）拿 `OpenAiWire` 经 `model()` 挂到同传输。`Model::call` 折叠整条回复
（driver.rs:368），`Model::stream` 开流（driver.rs:389）；`DynModel<Op>`（driver/dyn_model.rs:81）
`Model::erase()` 是擦除入口，`AgentBuilder::new` 直接收 `impl Into<DynModel<Completion>>`。

### 4.2 AgentBuilder 装配 — `crates/rig-agent/src/agent/builder.rs`

```rust
pub struct AgentBuilder { config: AgentConfig, tools: ToolServer, shared: Option<ToolServerHandle>,
    owner: Option<String>, model: DefaultModel, pending: Vec<(String, ErasedHandler)>,
    dynamic_contexts: Vec<...>, recorder, retrieval_indexes: usize, routes: Vec<String> }  // +115

impl AgentBuilder {
    pub fn new(model: impl Into<rig_core::DynModel<rig_core::operation::Completion>>) -> Self  // +526
        { Self::named_model("default", model) }
    pub fn named_model(label, model) -> Self                                                    // +532
    pub fn over_handlers(handlers: Handlers, owner, model: HandlerKey) -> Self                  // +548

    pub fn name(...)          // +135  描述 agent
    pub fn preamble(...)      // +147  系统提示词（也 append_preamble +159 / without_preamble +153）
    pub fn context(doc)       // +166  静态上下文文档
    pub fn dynamic_context(samples, index)  // +178 每轮检索（Retrieve 效果）
    pub fn tool_choice(...)   // +204
    pub fn default_max_turns  // +210
    pub fn temperature(f64)   // +216
    pub fn max_tokens(u64)    // +230
    pub fn additional_params  // +236
    pub fn provider_tool(s)   // +246 厂商托管工具（web search 等）
    pub fn options(GenerationOptions)  // +264
    pub fn stop(...)          // +275
    pub fn provider_options / provider_option  // +289/+303
    pub fn record_content_telemetry  // +315
    pub fn accept_unknown_finish_reasons  // +330
    pub fn output_schema<T>()  // +336  typed，schemars schema_for!
    pub fn output_schema_raw   // +345
    pub fn output_mode         // +351
    pub fn model_route(label, model)  // +358 多模型路由（on_model_select 可切）
    pub fn owner(label)       // +388  key 前缀 `<owner>/model:<label>`
    pub fn memory(store)      // +418  rig-memory store
    pub fn conversation(log)  // +436 会话日志名
    pub fn record_to(recorder) // +447
    pub fn add_hook(hook)     // +453
    pub fn build(self) -> Agent // +462 直接返回 Agent
    pub fn tool_server_handle  // +575 复用共享 registry
    pub fn tool(T)            // +586 注册上下文 Tool
    pub fn dynamic_tool(s)    // +594
    pub fn retrieved_tools(sample, index, toolset)  // +604
}
```

`build()`（builder.rs:462）干四件事：定 owner（显式 > name > 进程级 `agent#<n>`）、把默认模型
（`DefaultModel::Labelled(label, handler)`）注册为 `<owner>/model:default`、登记 pending 的
route / dynamic-context 处理器到 `Handlers`、把 `ToolServer` attach 到 handler 表，返回 `Agent`
（completion.rs:204，值语义，clone 各自保默认模型）。`AgentConfig`（completion.rs:211）是
builder/agent/runner 共享配置。

`ExtractorBuilder<T>`（`crates/rig-agent/src/extractor.rs:89`）：
`new(model)`（extractor.rs:117，`from_agent_builder(AgentBuilder::new(model))`）→ `from_agent_builder`
固定 preamble / `output_schema::<T>()` / `ToolChoice::Required` / `OutputMode::Tool`（extractor.rs:125）→
`retries(n)`（extractor.rs:184）→ `build()`（extractor.rs:190）→ `Extractor<T>`。
`Extractor::extract(text) -> TypedRun<T>`（extractor.rs:78）是输出工具 `submit` 的一次调用，`retries`
预算内失败重试。

### 4.3 凭证与连接

- **`Secret`**（`crates/rig-core/src/wire.rs`）不透明凭证，`Serialize` 弃值、`Debug` 脱敏。
- **`TokenStore` / `FileTokenStore`**（`crates/rig-core/src/providers/internal/auth/store.rs:30/:159`）：
  登录会话凭证的持久化。`TokenStore` 为 `load/save/delete/lock`（`WasmBoxedFuture`）；`MemoryTokenStore`
  （store.rs:109）进程内存；`FileTokenStore`（store.rs:159，native only）`<dir>/<key>.json` 整体写入
  + 文件锁 `<dir>/<key>.lock`，`new(dir)` / `with_lock_wait` / `path(key)`。ChatGPT/Copilot 的
  `Authenticator` 经 `AuthSource`（OAuth/…）读写。
- **`from_env`**：`OpenAIConfig::from_env`（wire.rs:681）/ `GeminiConfig::from_env`（gemini/mod.rs:84）/
  客户端 `OpenAI::from_env`（openai.rs:51）；底层统一走 `client/env.rs` 的 `required/optional`。
- **`ConnectOptions`**（registry.rs:968）是 `Catalog::connect_with` 的接法，`base_url/api_key/http/format/account_id`
  都缺省。

## 5. 边界与坑

- **`Client::new` / `from_env` 只在 reqwest 特性**存在（`client/openai.rs:41/:49`）；不开 reqwest，
  只能 `config.connect(my_http)` 显式接传输，或 `connect_with` 里用 `ConnectOptions::http`。
- **`http_client!` 生成的 `model()` 是 crate 私有的**，外部 provider 想拿 `Model` 只能走它的
  公开能力方法；`OpenAIConfig::completion/responses/chat` 也 crate 私有（wire.rs:823/828/834），
  `chat` 例外公开。
- **`Secret` 序列化后为空**：`ProviderConfig` 经 serde 往返后 `is_unauthenticated()` 为真，
  宿主必须 `with_credential(api_key)` 注水（registry.rs:833）。`ProviderConfig`/`Dialect` 的反序列化
  拒绝未注册或改动的 dialect（`OPENAI_DIALECTS` 表，registry.rs:40）。
- **`Catalog::connect` 依赖 reqwest 共享客户端**；无 reqwest 报 `ConnectError::NoHttpClient`
  （registry.rs:1088），请用 `connect_with` + `ConnectOptions::http`。
- **`ModelStatus` 才判"能用"**：`Connector::status` 会检查 tools / 连接 / sign-in 是否 offer /
  无 key 时列变量。别用 `Catalog::connect` 返回成功当作"可做 agent"。
- **`AgentBuilder::build` 直接返回 `Agent`，无类型状态机**。default model 用 `ModelAdapter` 包成
  `ErasedHandler` 注册为 `<owner>/model:default`；`over_handlers` 时由宿主先注册 completion handler。
- **多个 agent 共享一个 `Handlers` 表**时 owner 必须不同（builder.rs:112），否则互相覆盖绑定。

## 6. 自检问题

1. 不编 reqwest feature，`OpenAI::new("k")` 为何不可用？正确的三种构造方式是？
2. `http_client!` 为 `$client` 和 `$config` 各生成哪些成员？`model(wire)` 为什么是 crate 私有？
3. `Catalog::connect("deepseek/deepseek-chat")` 从字符串到 `DynModel` 走了哪几步？key 从哪读？
4. `ProviderConfig` 序列化往返后为什么 `is_unauthenticated()` 为真？怎么恢复？
5. `AgentBuilder::new(model)` 的 `model` 参数类型是什么？`build()` 返回什么？为什么不再有"类型状态机"？