# 05-01 · VectorStore trait 与内存实现：查询、写入、LSH

> 同步基线：workspace 0.46.0（2026-11 核对，`version = "0.46.0"`）。
>
> 0.46 里向量检索是两个 trait：**写入面 `InsertDocuments`**（接收已嵌入文档）与**查询面 `VectorStoreIndex`**（接收查询文本，存储自己负责嵌入）。返回值从旧版裸元组 `(f64, String, T)` 升级为结构体 `VectorSearchResult<T>` / `VectorSearchIdResult`；嵌入侧不再有 `EmbeddingModel` trait，而是 `Model<W, T>` / `DynModel<Embedding>` 值的 `embed_text` 方法；检索可直接成为统一 `Tool`（blanket impl）。本文全部对照 `crates/rig-core/src/vector_store/`。

## 1. 定位

```mermaid
classDiagram
    class InsertDocuments {
        <<trait, mod.rs:140>>
        +insert_documents~Doc: Serialize+Embed~(docs) Result
    }
    class VectorStoreIndex {
        <<trait, mod.rs:152>>
        +type Filter: SearchFilter
        +top_n~T~(req) Vec~VectorSearchResult T~
        +top_n_ids(req) Vec~VectorSearchIdResult~
    }
    class VectorSearchResult~T~ {
        <<struct, mod.rs:173>>
        +score: f64
        +id: String
        +document: T
    }
    class VectorSearchIdResult {
        <<struct, mod.rs:184>>
        +score: f64
        +id: String
    }
    class VectorSearchRequest~F~ {
        <<struct, request.rs:23>>
        +query: String
        +samples: u64
        +threshold: Option~f64~
        +filter: Option~F~
    }
    class InMemoryVectorStore~D~
    class InMemoryVectorIndex~D~
    class LSHIndex
    VectorStoreIndex <|.. InMemoryVectorIndex
    VectorStoreIndex <|.. 12 个伴侣 crate
    InsertDocuments <|.. 12 个伴侣 crate
    VectorSearchRequest ..> VectorStoreIndex : top_n/top_n_ids
    InMemoryVectorStore o-- LSHIndex : index_strategy=LSH 时
    InMemoryVectorIndex o-- InMemoryVectorStore
```

rig-core 只提供 trait 契约 + 一个内存实现（`InMemoryVectorStore` + LSH 近似索引）。真正的后端实现放 12 个伴侣 crate（05-02 篇）。

## 2. Why：读写为什么是两个 trait、查询为什么是文本

1. **写入与查询能力不同源**：有的后端只读（外部托管索引），有的可写；分开 impl 避免"必须实现空写入"。
2. **查询入参是文本而非向量**：嵌入发生在存储内部（多数后端支持服务端 embed 或必须用与入库一致的模型），也让索引能直接成为工具（模型给文本即可）。查询路径里 `top_n` 先调 `self.model.embed_text(req.query())` 拿向量再搜（`in_memory_store.rs:414`）。
3. **写入要求"预计算嵌入且非空"**：`insert_documents` 的文档必须实现 `Embed`，入参是 `Vec<(Doc, Vec<Embedding>)>`，调用方负责用 `EmbeddingsBuilder` 预嵌入。注释（`mod.rs:142-144`）解释了为什么实现者不防护空列表——空列表在不同后端行为不同（静默空插入/永不可命中的文档/驱动报错），`EmbeddingsBuilder` 构造上保证非空，只有手写元组能破坏。
4. **Filter 是关联类型**：每家后端的过滤表达式不同（SQL/JSON/Cosmos 式），用 `type Filter: SearchFilter` 表达；canonical `Filter<Value>` 可经 `map_filter`/`try_map_filter` 翻译（`request.rs:64`/`request.rs:79`）。
5. **返回结构化而非裸元组**：`VectorSearchResult<T> { score, id, document }` 让结果可序列化、可反序列化，服务侧 `RetrieveAdapter` 把结果以 JSON 文档形式过 wire，客户端再反序列化为类型化视图。

## 3. What：真实形状

### 3.1 请求类型 — `vector_store/request.rs:23`

```rust
pub struct VectorSearchRequest<F = Filter<serde_json::Value>> {
    query: String,               // 查询文本（存储内部嵌入）
    samples: u64,                // top-N
    threshold: Option<f64>,      // 相似度下限
    filter: Option<F>,           // 元数据过滤
}
// request.rs:36  builder() -> VectorSearchRequestBuilder<F>
// 访问器：query() :41 / samples() :46 / threshold() :51 / filter() :56
```

字段全私有，只能经 builder 构造，避免半成品状态。注意 0.46 **没有** `additional_params` 字段（旧文 0.42 基线曾列）；后端专有参数在各 crate 自有 SearchParams 上表达。

#### Builder 与 Missing/Provided 幻型

```rust
// request.rs:490
pub struct VectorSearchRequestBuilder<F = Filter<serde_json::Value>, Q = Missing, S = Missing> {
    query: Q, samples: S, threshold: Option<f64>, filter: Option<F>,
}
// query(..) :513  -> Q 变 Provided<String>
// samples(..) :526 -> S 变 Provided<u64>
// threshold(..) :536 / filter(..) :542
// build() :550 —— 仅当 Q=Provided<String>, S=Provided<u64> 才编译
```

`Missing`/`Provided<T>` 定义在 `crates/rig-core/src/markers.rs:14`/`:18`。这是类型状态（type-state）模式：忘记 `.query()` 或 `.samples()` 直接编译失败，而非运行时 panic。

### 3.2 两个 trait — `vector_store/mod.rs`

```rust
// mod.rs:140 —— 写入面
pub trait InsertDocuments: WasmCompatSend + WasmCompatSync {
    fn insert_documents<Doc: Serialize + Embed + WasmCompatSend>(
        &self, documents: Vec<(Doc, Vec<Embedding>)>,
    ) -> impl Future<Output = Result<(), VectorStoreError>> + WasmCompatSend;
}

// mod.rs:152 —— 查询面
pub trait VectorStoreIndex: WasmCompatSend + WasmCompatSync {
    type Filter: SearchFilter + WasmCompatSend + WasmCompatSync;
    fn top_n<T: DeserializeOwned + WasmCompatSend>(
        &self, req: VectorSearchRequest<Self::Filter>,
    ) -> impl Future<Output = Result<Vec<VectorSearchResult<T>>, VectorStoreError>> + WasmCompatSend;
    fn top_n_ids(
        &self, req: VectorSearchRequest<Self::Filter>,
    ) -> impl Future<Output = Result<Vec<VectorSearchIdResult>, VectorStoreError>> + WasmCompatSend;
}
```

**关键变化（相对 0.42）**：
- `InsertDocuments::insert_documents` 返回 `Result<(), VectorStoreError>`（旧文误写 `Result<Vec<String>, …>`）；id 由调用方在元组里决定或 `from_documents_with_ids` 传入。
- `top_n` 返回 `Vec<VectorSearchResult<T>>`（结构体），不再是 `Vec<(f64, String, T)>` 裸元组。
- `top_n_ids` 返回 `Vec<VectorSearchIdResult>`（`{ score, id }`），不再是 `Vec<(f64, String)>`。

返回结构体定义：

```rust
// mod.rs:173
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct VectorSearchResult<T> {
    pub score: f64,      // 后端相似度分数，量纲/方向随后端 metric
    pub id: String,
    pub document: T,     // 调用点反序列化
}
// mod.rs:184
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct VectorSearchIdResult {
    pub score: f64,
    pub id: String,
}
```

### 3.3 统一错误 — `VectorStoreError` (`mod.rs:51`)

```rust
pub enum VectorStoreError {
    EmbeddingError(#[from] ProviderError),          // :54 嵌入失败
    JsonError(#[from] serde_json::Error),           // :58
    DatastoreError(Box<dyn Error + Send + Sync>),   // :63 非wasm; wasm版 :72 无 Send+Sync bound
    FilterError(#[from] FilterError),               // :67
    MissingIdError(String),                          // :76
    Http(#[from] crate::http_client::Error),        // :86
    ExternalAPIError(StatusCode, String),            // :90
    SamplesOutOfRange { requested: u64, max: u64 },  // :94
}
// mod.rs:108  fn datastore(e) -> 包装后端错误，处理 wasm/non-wasm bound 差异
```

`VectorStoreError::datastore(e)`（`:108`/`:114`）是一个便捷构造器，一处处理 wasm 与非 wasm 的 `Send + Sync` bound 差异，用法 `.map_err(VectorStoreError::datastore)`。

### 3.4 共享写入样板 — `flatten_embedded` (`mod.rs:125`)

```rust
pub fn flatten_embedded<Doc: Serialize, R>(
    documents: Vec<(Doc, Vec<Embedding>)>,
    mut f: impl FnMut(&Value, Embedding) -> Result<R, VectorStoreError>,
) -> Result<Vec<R>, VectorStoreError>
```

每个文档序列化为 JSON 一次，对每个 `(document, embedding)` 对调 `f` 构造一条后端记录——多数 `InsertDocuments` 实现都是这个形状（见 05-02 篇各伴侣 crate）。

### 3.5 检索即工具（blanket Tool impl）— `mod.rs:191`

```rust
// mod.rs:191
impl<T, F> Tool for T
where
    F: SearchFilter<Value = serde_json::Value>
        + WasmCompatSend + WasmCompatSync + serde::de::DeserializeOwned,
    T: VectorStoreIndex<Filter = F>,
{
    const NAME: &'static str = "search_vector_store";   // :199
    type Error = VectorStoreError;                       // :200
    type Args = VectorSearchRequest<F>;                  // :201
    type Output = Vec<VectorSearchResult<Value>>;        // :202
    // description() :204 / parameters() :208 (JSON schema, required: query+samples)
    async fn call(&self, _: &mut ToolContext, args: Self::Args)
        -> Result<Self::Output, Self::Error> { self.top_n(args).await }  // :231
}
```

条件：filter 的值类型是 `serde_json::Value` 且可反序列化。满足的后端（lancedb/qdrant/neo4j/postgres/sqlite/vectorize/helixdb）可直接 `.tool(index)` 注册给 agent；mongodb(`Bson`)/scylladb(`CqlValue`)/surrealdb/s3vectors(`Document`)/milvus(`MilvusValue`) 不满足，需另包一层。统一 `Tool` trait 在 `crates/rig-core/src/tool/contextual.rs:32`。

### 3.6 嵌入侧：embed_text（Model/DynModel 双份）— `embeddings/embedding.rs`

0.46 **没有 `EmbeddingModel` trait**。嵌入是一个 `operation::Embedding`（`crates/rig-core/src/operation/modality.rs:142`，`request: Vec<String>`，`response: EmbeddingResponse`），由 `Model<W, T>` 值执行：

```rust
// embedding.rs:24 —— Model<W, T>（W: Wire<Op = Embedding>）
impl<W, T> crate::driver::Model<W, T> { pub async fn embed_text(&self, text: &str) -> Result<Embedding, ProviderError> }

// embedding.rs:31 —— DynModel<Embedding>（擦除版）
impl crate::driver::DynModel<crate::operation::Embedding> {
    pub async fn embed_text(&self, text: &str) -> Result<Embedding, ProviderError>
}
```

两份实现都走 `last_embedding`（`:37`）：发一批一条，取最后一个向量；空回复报 `ProviderError::Response`。

- 向量 `Embedding { document: String, vec: Vec<f64> }`（`:107`；`PartialEq` 只比 `document`，`:115`）。
- 响应 `EmbeddingResponse`（`:48`）：`embeddings: Vec<Embedding>`（输入顺序）+ `usage` + `provider/model/response_id/provider_request_id/raw`。

### 3.7 批量嵌入 — `EmbeddingsBuilder` (`embeddings/builder.rs:29`)

```rust
pub struct EmbeddingsBuilder<T> { model: DynModel<EmbeddingOp>, documents: Vec<(T, Vec<String>)> }
// :36  new(impl Into<DynModel<EmbeddingOp>>)
// :44  document(T) -> 入队时即提取文本
// :55  documents(impl IntoIterator<Item = T>)
// :81  build() -> 按capabilities().max_documents分并发批，保序返回 Vec<(T, Vec<Embedding>)>
```

入队时即调 `TextEmbedder`（`embed.rs:47`）提取文本；`build()` 按 wire capabilities 的 `max_documents`（`wire.rs:373`）分 `chunks`，`buffer_unordered` 并发但结果按序号排序，保证插入顺序。文档无文本时报 `ProviderError::Response`（`:111`）。文档类型需 impl `Embed`。

### 3.8 Embed derive 与取文本 — `embeddings/embed.rs:39`

```rust
pub trait Embed {
    fn embed(&self, embedder: &mut TextEmbedder) -> Result<(), EmbedError>;
}
// embed.rs:59  to_texts(impl Embed) -> Vec<String>
```

`#[derive(Embed)]` 宏在 `crates/rig-derive/src/lib.rs:22`（`#[proc_macro_derive(Embed, attributes(embed))]`），字段级 `#[embed]` 标记要嵌入的字段。内置 impl 覆盖 `String`/`&str`/数值/`bool`/`serde_json::Value`/`Vec<T>`/`&T`（`embed.rs:65-106`）。

### 3.9 距离度量 — `VectorDistance` (`embeddings/distance.rs:17`)

```rust
pub trait VectorDistance {
    fn dot_product(&self, other: &Self) -> f64;                        // :19
    fn cosine_similarity(&self, other: &Self, normalized: bool) -> f64; // :24
    fn angular_distance(&self, other: &Self, normalized: bool) -> f64 { // :29 默认实现
        self.cosine_similarity(other, normalized).clamp(-1.0, 1.0).acos() / PI
    }
    fn euclidean_distance(&self, other: &Self) -> f64;    // :38
    fn manhattan_distance(&self, other: &Self) -> f64;    // :41
    fn chebyshev_distance(&self, other: &Self) -> f64;    // :44
}
```

`impl VectorDistance for Embedding` 在 `:60`。固定 256 元素分块、从左到右求和（`pair_sum`，`:53`；`CHUNK=256`，`:49`），保证浮点结果可复现。`dot`/`magnitude` 是 crate 内函数（`:91`/`:96`），内存库评分用它们。

## 4. How：请求与过滤（request 模块全貌）

### 4.1 SearchFilter — tagless final 的过滤式 (`request.rs:119`)

```rust
pub trait SearchFilter {
    type Value;
    fn eq(key: impl AsRef<str>, value: Self::Value) -> Self;
    fn gt(key: impl AsRef<str>, value: Self::Value) -> Self;
    fn lt(key: impl AsRef<str>, value: Self::Value) -> Self;
    fn and(self, rhs: Self) -> Self;
    fn or(self, rhs: Self) -> Self;
}
```

规范形态 `Filter<V>`（`request.rs:362`：`Eq/Gt/Lt/And/Or`，serde lowercase 标签），可序列化、运行期检查与跨后端转换。

### 4.2 Filter 的 interpret/satisfies

```rust
// request.rs:410  interpret<F>() -> F  把 canonical filter 转成后端 filter（值不变）
// request.rs:419  interpret_with(conv)  每个叶子值经 conv 换算
// request.rs:431  try_interpret(conv)  可失败版
// request.rs:452  Filter<serde_json::Value>::satisfies(&value) -> bool
```

`Filter<serde_json::Value>::satisfies`（`:452`）在本地对 JSON 文档求值：查 top-level 字段，数字跨类型比较（`5` 匹配 `5.0`），`And`/`Or` 短路。内存库与 JSON 值 filter 的后端用它。

### 4.3 SqlCondition (`request.rs:138`) 与 DynamicSearchFilter (`request.rs:309`)

- `SqlCondition<P>`（`:138`）：渲染好的 SQL 式条件 + 位置绑定参数，构造器 `binary`(`:156`)/`list`(`:165`)/`range`(`:180`)/`between`(`:192`)/`raw`(`:203`)，组合 `and`(`:212`)/`or`(`:217`)/`not`(`:222`)；`render_placeholders(|i| …)`（`:271`）按后端方言改写占位符（Postgres `$i+1` 等）。postgres/scylladb 用它。
- `DynamicSearchFilter` trait（`:309`）：`from_dynamic_filter(Filter<Value>) -> Result<Self, FilterError>`（`:311`）+ `normalize_dynamic_document(Value) -> Value`（`:318`，默认不变；JSON blanket 版递归剪掉长度 >400 的数组，`:331`）。JSON 值 filter 自动有 blanket impl（`:323`，`filter.interpret()`）。agent 侧 `RetrieveAdapter` 用它把 wire 上的规范 filter 折回后端类型。
- `FilterError`（`:96`）：`Expected`/`TypeError`/`MissingField`/`Must`/`Serialization`。

## 5. How：内存实现

### 5.1 InMemoryVectorStore — `in_memory_store.rs:41`

```rust
pub struct InMemoryVectorStore<D: Serialize> {
    embeddings: HashMap<String, Stored<D>>,   // id → Stored
    index_strategy: IndexStrategy,            // 默认 BruteForce
    lsh: Option<LSHIndex>,                    // 首个非空嵌入的宽度决定
}
// :53  struct Stored<D> { doc: D, embeddings: Vec<Embedding>, magnitudes: Vec<f64> }
```

构造族（id 规则各异）：

| 方法 | 行号 | id 来源 |
|------|------|---------|
| `from_documents` | `:78` | 自动 `doc{n}`，n=文档索引 |
| `from_documents_with_ids` | `:85` | 元组里显式传入 |
| `from_documents_with_id_f` | `:95` | 回调 `f(&D) -> String` |
| `add_documents` | `:222` | `doc{n}`，从当前文档数起，**跳过已占用 id，不覆盖既有文档** |
| `add_documents_with_ids` | `:236` | 显式 |
| `add_documents_with_id_f` | `:247` | 回调 |

`add_documents` 的不覆盖逻辑（`:223-232`）：从 `self.embeddings.len()` 起编号，`while contains_key` 就 `index += 1`，保证现有文档永不被覆盖。

Builder（`:71`）→ `InMemoryVectorStoreBuilder`（`:269`）：

```rust
// :289  index_strategy(..) —— 切换策略时重灌已有文档（take + insert）
// :300  documents(..) / :306  documents_with_ids(..)
// :315  build()
```

### 5.2 评分逻辑 — `vector_search` / `rank`

```rust
// :140  fn vector_search(prompt_embedding, n, filter, threshold) -> EmbeddingRanking
//   LSH 模式：lsh.query(prompt) 取候选 id 再 rank
//   BruteForce：rank(&self.embeddings, …)
// :164  fn rank(candidates, prompt, n, filter, threshold) -> BinaryHeap
```

评分规则（`rank`，`:164-217`）：
1. **未归一化余弦**：`dot(a,b) / (‖a‖·‖b‖)`，每个文档取其**最佳**嵌入的分数（`:188`，`max()`）。
2. **非有限分数排除**：`filter(|d| d.0.is_finite())`（`:189`）。NaN 不能压过有效分数或绕过 threshold——测试 `top_n_excludes_non_finite_similarity`（`in_memory_store/tests.rs:562`）验证零幅嵌入产生 NaN 被排除。
3. **filter 与 threshold 在扫描期间应用**（`:176-180` filter；`:191` threshold），与服务端先过滤再取 top-N 的后端一致，而非返回未过滤的 top-N 再剪。
4. **排序**：分数降序、**同分按 id 升序**（`ranked`，`:333`；`RankingItem` 的 `Ord`，`:339`）。结果与 HashMap 迭代顺序无关。

### 5.3 IndexStrategy — `mod.rs:32`

```rust
pub enum IndexStrategy {
    #[default]
    BruteForce,                                       // :35 逐文档评分，精确
    LSH { num_tables: usize, num_hyperplanes: usize }, // :40 只评共享桶候选
}
```

- `BruteForce`：默认，逐文档评分，精确。
- `LSH`：只评共享桶的候选，更快但可能漏（true neighbor 在无共享桶时被错过）。`num_tables` 增大→召回提升（更多表找更多真邻居）；`num_hyperplanes` 增大→桶更小→候选更少更快。`num_tables=0` 等价 brute force（单桶装全部）。

### 5.4 LSH / LSHIndex — `lsh.rs`

```rust
// lsh.rs:22  pub struct LSH { hyperplanes: Vec<f32>, dim, num_hyperplanes }
// :33  new(dim, num_tables, num_hyperplanes) —— 固定 seed 0x5eed_fade_cafe_beef (:15)
//      每表至多 64 超平面（:34 num_hyperplanes.min(64)）
// :54  hash(vector, table_idx) -> u64 —— 每超平面一位，正侧置位

// lsh.rs:73  pub struct LSHIndex { lsh: LSH, tables: Vec<HashMap<u64, Vec<String>>> }
// :83  new(dim, num_tables, num_hyperplanes) —— 0表→(1,0)单桶
// :96  insert(id, &embedding) —— 加入每表的桶
// :105 remove(id, &embedding) —— 撤桶（swap_remove），替换文档时用
// :121 query(&embedding) -> Vec<&str> —— 并集候选，去重，顺序不指定
// :132 clear()
```

固定 seed（`:15` `SEED = 0x5eed_fade_cafe_beef`）保证同一 index 每次运行候选一致。`insert`（`:104`）在 `InMemoryVectorStore::insert`（`:121-123`）里调；替换文档时先 `lsh.remove`（`:118`）撤旧嵌入的桶再 insert 新的。

### 5.5 查询路径：InMemoryVectorIndex — `in_memory_store.rs:378`

store 本身不嵌入；绑定嵌入模型后才成为索引：

```rust
pub struct InMemoryVectorIndex<D: Serialize> {
    model: DynModel<EmbeddingOp>,          // :379
    pub store: InMemoryVectorStore<D>,     // :380
}
// :384  new(model: impl Into<DynModel<EmbeddingOp>>, store)
// :354  InMemoryVectorStore::index(impl Into<DynModel<EmbeddingOp>>) -> InMemoryVectorIndex
```

`impl VectorStoreIndex`（`:404`，`type Filter = Filter<serde_json::Value>`）：

```rust
// :410  top_n<T>: model.embed_text(req.query()) -> store.vector_search(..) -> ranked -> VectorSearchResult
//        文档经 JSON round-trip 反序列化为调用点的 T（:429）
// :435  top_n_ids: 同上但不反序列化文档，返回 VectorSearchIdResult
```

两次 `embed_text` 调用分别在 `:414`/`:439`。

## 6. How：一次 RAG 入库 + 检索（调用流程）

```mermaid
sequenceDiagram
    participant U as 用户
    participant EB as EmbeddingsBuilder
    participant M as DynModel<Embedding>
    participant S as InMemoryVectorStore
    participant I as InMemoryVectorIndex
    U->>EB: EmbeddingsBuilder::new(model).documents([d1,d2]).build()
    EB->>EB: 入队时提取文本（TextEmbedder）
    EB->>M: 按max_documents分批 call(Vec<String>)
    M-->>EB: EmbeddingResponse（保序）
    EB-->>U: Vec<(Doc, Vec<Embedding>)>
    U->>S: from_documents(..) 或 add_documents(..)
    Note over S: insert: 算 magnitudes，LSH 模式建桶
    U->>I: top_n(VectorSearchRequest.builder().query(q).samples(5).build())
    I->>M: model.embed_text(req.query())
    M-->>I: Embedding
    I->>S: store.vector_search(prompt, n, filter, threshold)
    Note over S: rank：余弦评分+filter+threshold，NaN 排除，同分按id升序
    S-->>I: EmbeddingRanking
    I-->>U: Vec<VectorSearchResult<T>>（文档经JSON round-trip反序列化）
```

要点：
- 嵌入发生在 store 内部（`top_n` 里 `embed_text`），agent 每轮只发一个 `VectorSearchRequest`。
- 写入侧要求调用方提供预计算嵌入（通常来自 `EmbeddingsBuilder`）。
- 文档以 JSON 过 wire（serve 侧 `RetrieveAdapter`），类型化视图在客户端反序列化。

## 7. Agent 侧接入（dynamic_context）

0.46 里 agent 侧 RAG **不经过效果总线**（0.45 起 bus 移除）。`AgentBuilder::dynamic_context`（`crates/rig-agent/src/agent/builder.rs:178`）把索引包成 `RetrieveAdapter::new(index)`（`crates/rig-core/src/serve/adapters.rs:585`，`Serve` impl `:612`，handler key `retrieve` 或 `retrieve:<label>`）注册进 agent 的 `Handlers` 表，并挂一个 `DynamicContext` hook（`builder.rs:43`）：

```rust
// builder.rs:178
pub fn dynamic_context<I, F>(self, samples: usize, index: I) -> Self
where I: VectorStoreIndex<Filter = F> + 'static, F: DynamicSearchFilter + …
{ self.dynamic_context_handler(samples, RetrieveAdapter::new(index)) }

// builder.rs:188  dynamic_context_handler(samples, handler) —— key 后缀 retrieve:context#{n}
```

hook 生命周期（`builder.rs:49-98`）：
1. `on_completion_call`（`:50`）取 prompt 的 `rag_text()`（或最近一条带 rag 文本的历史消息）。
2. 构造 `VectorSearchRequest::builder().query(..).samples(..).build()`（`:79`）。
3. 经 `ctx.bind(key)` 解绑出索引，调 `index.top_n::<serde_json::Value>(request)`（`:83`）。
4. 结果以 `RequestPatch::extra_context` 拼进请求（`:84`）；失败则 `stop`（run 报错）。

两种用法（同一机制）：

```rust
// 每轮自动检索 top-5 注入上下文
let agent = client.agent(model).dynamic_context(5, index).build();
// 或作为模型可调用工具（blanket Tool impl）
let agent = client.agent(model).tool(index).build();
```

`.tool(index)` 在 `builder.rs:586`。

### serve 侧 RetrieveAdapter

`RetrieveAdapter::serve`（`adapters.rs:630`）处理 `EffectKind::Retrieve { query }`：
- `RetrieveQuery::TopN { req }`（`effect/mod.rs:751`）→ `req.try_map_filter(F::from_dynamic_filter)` 折回后端 filter → `index.top_n::<Value>(req)` → `Answered::Documents(RetrievedDocuments::Scored(Vec<(f64, String, Value)>))`（`effect/mod.rs:780`/`:815`），文档经 `normalize_dynamic_document` 剪枝。
- `RetrieveQuery::TopNIds { req }`（`:756`）→ `top_n_ids` → `RetrievedDocuments::Ids(Vec<(f64, String)>)`（`:819`）。

直接检索也可以不经 agent：`store.index(model)` 后直接 `top_n::<T>(req).await`。

## 8. 从零实现一个后端的映射

1. 定义文档/行类型与 `SearchFilter`（声明 `Value` 关联类型；值类型是 `serde_json::Value` 才能白得 `DynamicSearchFilter` blanket 与 `search_vector_store` 的 `Tool` blanket）。
2. impl `InsertDocuments`：用 `flatten_embedded`（`mod.rs:125`）序列化文档 + 对每个 `(doc, embedding)` 调 `f` 构造后端记录；返回 `Result<(), VectorStoreError>`。
3. impl `VectorStoreIndex`：`top_n` 内先嵌入 query（或用后端服务端嵌入），执行 ANN + filter + threshold，反序列化文档为 `T`，返回 `Vec<VectorSearchResult<T>>`；`top_n_ids` 是免反序列化的瘦版本，返回 `Vec<VectorSearchIdResult>`。
4. 错误一律 `VectorStoreError`（后端专属错误用 `VectorStoreError::datastore(e)` 包装），不要返回字符串。
5. bound 用 `WasmCompatSend`/`WasmCompatSync`。完整范式见 05-02 篇（rig-sqlite / rig-qdrant）。

## 9. 边界与坑

- 手写 `(doc, embeddings)` 元组必须保证嵌入非空；优先用 `EmbeddingsBuilder`（无文本文档会报错）。
- 查询用**文本**；要直接用向量查询是底层构造（`LSHIndex::query(&[f64])`、内存 store 的 with-id 构造），不是 `VectorSearchRequest`。
- `VectorSearchRequest` **没有** `additional_params` 字段（0.42 旧文曾列，0.46 已移除）；后端专有参数在各 crate 自有 SearchParams 上表达。
- `EmbeddingsBuilder::build` 保序是硬契约（`builder.rs:74` 注释），但 provider 返回顺序**不被检查**（`:75` "this is not checked"），自己实现 wire 时乱序会造成静默脏数据。
- LSH 是近似索引：召回随表数/超平面数变化，需要精确结果用 `BruteForce` 或后端原生 ANN。
- `Filter` 值类型不能表达为 JSON 的后端拿不到"自动成为工具"的 blanket impl，仍可手动包装一层 `Tool`。
- NaN 排除：内存库 `rank` 里 `filter(|d| d.0.is_finite())` 保证零幅嵌入的 NaN 余弦不压过有效分数（测试 `:562`）。
- `IndexStrategy::LSH` 的超平面数上限 64（`lsh.rs:34` `num_hyperplanes.min(64)`），超出被截断。
- `datastore(e)` 在 wasm 下 bound 不含 `Send+Sync`（`mod.rs:114` vs `:108`），写后端时注意 target。

## 10. 自检问题

1. 为什么 `top_n` 的入参不是一个向量？嵌入在哪发生？（答：查询是文本，嵌入在 `InMemoryVectorIndex::top_n` 里 `model.embed_text(req.query())`，`in_memory_store.rs:414`。）
2. `insert_documents` 为什么不检查空嵌入列表？谁来保证？（答：行为后端依赖，`EmbeddingsBuilder` 构造上保证非空，只有手写元组能破坏。）
3. 一个索引要满足什么条件才能 `.tool(index)` 直接给 agent 用？（答：`type Filter` 的 `SearchFilter::Value = serde_json::Value` 且可 `DeserializeOwned`，`mod.rs:191` blanket。）
4. `map_filter` / `try_map_filter` 解决什么实际问题？（答：把 canonical `Filter<Value>` 翻译成后端专属 filter 类型；后者可失败返回 `FilterError`。）
5. LSH 的 `num_tables` 增大时召回/延迟如何变化？（答：更多表找更多真邻居→召回提升但候选集变大→评分更慢。）
6. `VectorSearchResult<T>` 相比旧版裸元组 `(f64, String, T)` 有什么好处？（答：可序列化/反序列化、命名字段、serve 侧过 wire 后客户端反序列化为类型化视图。）
