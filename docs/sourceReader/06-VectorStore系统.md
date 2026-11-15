# 06-VectorStore 系统

> 同步基线：workspace 版本 **0.46.0**（2026-11 核对）。

向量库为 Agent 提供语义检索（RAG）底座：嵌入模型把文本变向量，`VectorStoreIndex` 在后端找出最相似的 N 条，`InsertDocuments` 写入预嵌入的文档。Rig 的设计是：trait 在 rig-core，实现放伴侣 crate，记忆策略在 rig-memory。

> 相对 0.44 基线的主要变化（均已回源码核对）：
> - **嵌入模型不再是 trait**：`EmbeddingModel` 在 0.45 起删除（`MIGRATING.md`「0.44 → 0.45」）。嵌入能力就是 `Model<W, T>`（W 为 embedding wire）/ `DynModel<Embedding>`；便捷方法 `embed_text`（`crates/rig-core/src/embeddings/embedding.rs` 函数：embed_text 偏移：+24/+31），批量嵌入用 `EmbeddingsBuilder`。
> - **返回结构化**：`top_n`/`top_n_ids` 返回 `Vec<VectorSearchResult<T>>`（score/id/document）与 `Vec<VectorSearchIdResult>`（score/id），不再是裸元组（`crates/rig-core/src/vector_store/mod.rs` 函数：VectorSearchResult 偏移：+173、VectorSearchIdResult 偏移：+184）。
> - **InsertDocuments 覆盖全部 12 个后端**：`InsertDocuments`（mod.rs 函数：InsertDocuments 偏移：+140）由 12 个向量库伴侣 crate 全部实现；LanceDB 的实现是 `202c35e5d`（#3117）。
> - **检索可以是 Tool**：对 JSON 值 filter 的索引有 blanket `Tool` 实现（mod.rs 偏移：+191，NAME `search_vector_store`，偏移：+199），可直接注册为模型可调用的检索工具。
> - **检索不再是 bus 上的效果**：0.45 起效果总线被移除（01 篇口径），`EffectKind::Retrieve` 仍是 serve 协议数据（`crates/rig-core/src/effect/mod.rs` 函数：RetrieveQuery 偏移：+749），处理方是 rig-core serve 层的 `RetrieveAdapter`（`crates/rig-core/src/serve/adapters.rs` 函数：RetrieveAdapter 偏移：+585）；agent 侧 `dynamic_context` 改走 `Handlers` 表 + `AgentHook`（`crates/rig-agent/src/agent/builder.rs` 函数：DynamicContext 偏移：+43）。
> - **记忆不再是效果**：`EffectKind::Memory`/`MemoryOp` 删除，rig-core 里也没有 `ConversationMemory` trait（`crates/rig-core/src/memory.rs` 不存在）；持久化是 `rig-memory` store 的普通操作（与 01 篇一致）。

---

## 🧱 接口定义（当前签名）

```rust
// File: crates/rig-core/src/vector_store/mod.rs 函数：VectorStoreIndex 偏移：+152
pub trait VectorStoreIndex: WasmCompatSend + WasmCompatSync {
    /// 该后端的过滤类型
    type Filter: SearchFilter + WasmCompatSend + WasmCompatSync;

    /// Top N 最相似文档，最相似在前
    fn top_n<T: DeserializeOwned + WasmCompatSend>(
        &self,
        req: VectorSearchRequest<Self::Filter>,
    ) -> impl std::future::Future<Output = Result<Vec<VectorSearchResult<T>>, VectorStoreError>>
    + WasmCompatSend;

    /// Top N 最相似文档 ID，最相似在前
    fn top_n_ids(
        &self,
        req: VectorSearchRequest<Self::Filter>,
    ) -> impl std::future::Future<Output = Result<Vec<VectorSearchIdResult>, VectorStoreError>>
    + WasmCompatSend;
}
```

要点：

- 两个方法都要实现。仓库规则（`AGENTS.md`「Vector Store Changes」）：向量库存放伴侣 crate；同时实现带文档与仅 ID 两个搜索方法；用后端专属 filter 类型；返回 `VectorStoreError` 变体而非临时字符串错误；bound 用 `WasmCompatSend/Sync`。
- 返回结构体（mod.rs 函数：VectorSearchResult 偏移：+173）：

```rust
pub struct VectorSearchResult<T> {
    pub score: f64,      // 后端相似度分数，量纲/方向随后端 metric
    pub id: String,
    pub document: T,     // 调用点反序列化
}
// 函数：VectorSearchIdResult 偏移：+184 —— { score, id }
```

- 统一错误 `VectorStoreError`（mod.rs 函数：VectorStoreError 偏移：+51）：`EmbeddingError`（准备向量查询/插入时嵌入失败，`#[from] ProviderError`）、`JsonError`、`DatastoreError`（后端专属，用 `VectorStoreError::datastore(e)` 包装，函数：datastore 偏移：+108，处理 wasm/非 wasm 的 bound 差异）、`FilterError`、`MissingIdError`、`Http`、`ExternalAPIError(StatusCode, String)`、`SamplesOutOfRange { requested, max }`（偏移：+94）。
- `type Filter` 不再是「后端私有实现」的同义词：每个后端把 rig-core 的 `SearchFilter` 落进自己的表达（JSON 文档、SQL 条件串、SQL 条件对象、BSON、CQL、S3 document……），见下文各 crate 名录。

### InsertDocuments — 预嵌入文档的插入

```rust
// File: crates/rig-core/src/vector_store/mod.rs 函数：InsertDocuments 偏移：+140
pub trait InsertDocuments: WasmCompatSend + WasmCompatSync {
    /// 插入每个文档的预计算嵌入（每文档至少一个 embedding）
    fn insert_documents<Doc: Serialize + Embed + WasmCompatSend>(
        &self,
        documents: Vec<(Doc, Vec<Embedding>)>,
    ) -> impl std::future::Future<Output = Result<(), VectorStoreError>> + WasmCompatSend;
}
```

共享样板 `flatten_embedded`（mod.rs 函数：flatten_embedded 偏移：+125）：文档序列化为 JSON 一次，对每个 `(document, embedding)` 对调 `f` 构造一条后端记录——多数 `InsertDocuments` 实现都是这个形状。**12 个向量库伴侣 crate 全部实现该 trait**（含 0.46 新增的 LanceDB，git `202c35e5d`/#3117），impl 位置见下文名录。

### 检索即工具（blanket Tool impl）

```rust
// File: crates/rig-core/src/vector_store/mod.rs 偏移：+191
impl<T, F> Tool for T
where
    F: SearchFilter<Value = serde_json::Value>
        + WasmCompatSend + WasmCompatSync + serde::de::DeserializeOwned,
    T: VectorStoreIndex<Filter = F>,
{
    const NAME: &'static str = "search_vector_store";   // 偏移：+199
    type Args = VectorSearchRequest<F>;
    type Output = Vec<VectorSearchResult<Value>>;
    fn call(&self, _: &mut ToolContext, args: Self::Args) -> ...
        { self.top_n(args).await }                       // 偏移：+231
}
```

条件：filter 的值类型是 `serde_json::Value`。lancedb / qdrant / neo4j / postgres / sqlite / vectorize / helixdb 的 filter 满足，可直接作为 0.45 起统一 `Tool` trait（`crates/rig-core/src/tool/contextual.rs` 函数：Tool 偏移：+32）注册给模型；mongodb（`Bson`）、scylladb（`CqlValue`）、surrealdb、s3vectors（`aws_smithy_types::Document`）、milvus（`MilvusValue`）不满足，可另包一层工具。

---

## 📦 请求与过滤（request 模块）

`crates/rig-core/src/vector_store/request.rs`：

```rust
// 函数：VectorSearchRequest 偏移：+23
pub struct VectorSearchRequest<F = Filter<serde_json::Value>> {
    query: String,              // 查询文本，由存储侧内部嵌入
    samples: u64,               // 最多返回条数
    threshold: Option<f64>,     // 最低相似度分数
    filter: Option<F>,          // 后端专属过滤式
}
```

- 构造走 `VectorSearchRequest::builder()`（函数：builder 偏移：+36）→ `VectorSearchRequestBuilder`（函数：VectorSearchRequestBuilder 偏移：+490），用 `Missing`/`Provided` 幻型约束：`query(..)`（偏移：+513）与 `samples(..)`（偏移：+526）都提供后 `build()`（偏移：+550）才可调用；另有 `threshold(..)`（偏移：+536）与 `filter(..)`（偏移：+542）。
- 取值 `query()/samples()/threshold()/filter()`（偏移：+41/+46/+51/+56）；`map_filter`（偏移：+64）/`try_map_filter`（偏移：+79）把规范 filter 换成后端 filter（后者可失败，返回 `FilterError`）。
- `FilterError`（函数：FilterError 偏移：+96）：Expected/TypeError/MissingField/Must/Serialization。

### SearchFilter — tagless final 的过滤式

```rust
// 函数：SearchFilter 偏移：+119
pub trait SearchFilter {
    type Value;
    fn eq(key: impl AsRef<str>, value: Self::Value) -> Self;
    fn gt(key: impl AsRef<str>, value: Self::Value) -> Self;
    fn lt(key: impl AsRef<str>, value: Self::Value) -> Self;
    fn and(self, rhs: Self) -> Self;
    fn or(self, rhs: Self) -> Self;
}
```

- 规范形态 `Filter<V>`（函数：Filter 偏移：+362：`Eq/Gt/Lt/And/Or`），可 serde（lowercase 标签），用于序列化、运行期检查与跨后端转换：`interpret`（偏移：+410）/`interpret_with`（偏移：+419）/`try_interpret`（偏移：+431）把每个叶子值换算到后端 `Value`；`Filter<serde_json::Value>::satisfies(&value)`（偏移：+452）在本地对 JSON 文档求值（内存库与 JSON 值 filter 的后端用它）。
- `SqlCondition<P>`（函数：SqlCondition 偏移：+138）：渲染好的 SQL 式条件 + 位置绑定参数，`binary/list/range/between/raw`（偏移：+156/+165/+180/+192/+203）与 `and/or/not`（偏移：+212/+217/+222），`render_placeholders(|i| …)`（偏移：+271）把占位符按后端方言改写（Postgres 用 `$i+1` 等），postgres/scylladb 用它。
- `DynamicSearchFilter`（函数：DynamicSearchFilter 偏移：+309）：`from_dynamic_filter(Filter<Value>)` 一次实现规范 JSON filter → 后端 filter 的换算；JSON 值 filter 自动有 blanket impl（偏移：+323，`filter.interpret()`），其 `normalize_dynamic_document`（偏移：+318）递归剪掉长度 >400 的数组。agent 侧检索（`RetrieveAdapter`）就靠它把 wire 上的规范 filter 折回后端类型。

---

## 💾 内存实现（rig-core 内置）

### InMemoryVectorStore

`crates/rig-core/src/vector_store/in_memory_store.rs`，文档类型 `D: Serialize`：

```rust
// 函数：InMemoryVectorStore 偏移：+41
pub struct InMemoryVectorStore<D: Serialize> {
    embeddings: HashMap<String, Stored<D>>,  // id → (doc, embeddings, magnitudes)
    index_strategy: IndexStrategy,
    lsh: Option<LSHIndex>,                   // 首个非空嵌入的宽度决定
}
```

- 构造：`from_documents`（函数：from_documents 偏移：+78，id 自动生成 `doc{n}`）、`from_documents_with_ids`（偏移：+85）、`from_documents_with_id_f`（偏移：+95，回调逐文档产 id，可捕获/修改状态）；增量 `add_documents`（偏移：+222，id 从当前文档数起并跳过已占用的 id，不覆盖既有文档）/`add_documents_with_ids`（偏移：+236）/`add_documents_with_id_f`（偏移：+247）。
- builder（函数：builder 偏移：+71）→ `InMemoryVectorStoreBuilder`（函数：InMemoryVectorStoreBuilder 偏移：+269）：`.index_strategy(..)`（偏移：+289，切换策略时重灌已有文档）/`.documents(..)`（偏移：+300）/`.documents_with_ids(..)`（偏移：+306）/`.build()`（偏移：+315）。
- 评分：未归一化余弦 `dot/‖a‖·‖b‖`，每个文档取其**最佳**嵌入的分数；非有限分数直接排除（NaN 不能压过有效分数或绕过 threshold）；filter 与 threshold 在扫描期间应用（与服务端先过滤再取 top-N 的后端一致，`vector_search` 函数：偏移：+140、`rank` 函数：偏移：+164）；排序为分数降序、同分按 id 升序（`ranked`，偏移：+333），结果与 HashMap 迭代顺序无关。
- `iter()`（偏移：+359）返回 `(id, &D, &[Embedding])`；`len/is_empty`（偏移：+365/+369）。

### 索引策略与 LSH

```rust
// File: crates/rig-core/src/vector_store/mod.rs 函数：IndexStrategy 偏移：+32
pub enum IndexStrategy {
    #[default]
    BruteForce,                              // 逐文档评分，精确
    LSH { num_tables: usize, num_hyperplanes: usize },  // 只评共享桶的候选，更快但可能漏
}
```

随机投影 LSH（`crates/rig-core/src/vector_store/lsh.rs`，固定 seed，同一 index 每次运行候选一致）：

```rust
pub struct LSH { /* hyperplanes: Vec<f32>, dim, num_hyperplanes */ }   // 函数：LSH 偏移：+22
LSH::new(dim, num_tables, num_hyperplanes);        // 函数：new 偏移：+33；每表至多 64 超平面
lsh.hash(&vector, table_idx) -> u64;               // 函数：hash 偏移：+54；每超平面一位

pub struct LSHIndex { lsh: LSH, tables: Vec<HashMap<u64, Vec<String>>> }  // 函数：LSHIndex 偏移：+73
LSHIndex::new(dim, num_tables, num_hyperplanes);   // 函数：new 偏移：+83；0 表 = 单桶（等价 brute force）
index.insert(id, &embedding);                      // 函数：insert 偏移：+96
index.remove(id, &embedding);                      // 函数：remove 偏移：+105；替换文档时撤桶
index.query(&embedding) -> Vec<&str>;              // 函数：query 偏移：+121；借出 id
index.clear();                                     // 函数：clear 偏移：+132
```

### 查询路径：InMemoryVectorIndex

store 本身不嵌入；绑定嵌入模型后才成为索引：

```rust
// 函数：InMemoryVectorIndex 偏移：+378
pub struct InMemoryVectorIndex<D: Serialize> {
    model: DynModel<EmbeddingOp>,
    pub store: InMemoryVectorStore<D>,
}
// InMemoryVectorStore::index(impl Into<DynModel<Embedding>>)   函数：index 偏移：+354
```

`impl VectorStoreIndex`（偏移：+404，`type Filter = Filter<serde_json::Value>`）的 `top_n`/`top_n_ids` 各先 `self.model.embed_text(req.query())` 嵌入查询（偏移：+414/+439），再 `store.vector_search(..)`，文档经 JSON round-trip 反序列化为调用点的 `T`。

---

## 🗃️ 伴侣 crate 名录（全部实现 `VectorStoreIndex`）

12 个向量库后端 crate（均在 `crates/` 下，经根 facade `companion_modules!`（`src/lib.rs` 函数：companion_modules 偏移：+187，调用偏移：+217）按同名 feature 暴露）：

| crate | 核心类型（`impl VectorStoreIndex`） | `type Filter`（值类型） | `InsertDocuments` impl |
|---|---|---|---|
| `rig-qdrant` | `QdrantVectorStore`（src/lib.rs 偏移：+33；impl 偏移：+163） | `QdrantFilter`（src/filter.rs 偏移：+15，JSON 值） | lib.rs 偏移：+111 |
| `rig-milvus` | `MilvusVectorStore`（src/lib.rs 偏移：+29；impl 偏移：+244） | `Filter`/`MilvusValue`（src/filter.rs 偏移：+8，值偏移：+126） | lib.rs 偏移：+203 |
| `rig-sqlite` | `SqliteVectorIndex<T>`（src/lib.rs 偏移：+1611；impl 偏移：+2018）；存储 `SqliteVectorStore<T>`（偏移：+368） | `SqliteSearchFilter`（偏移：+778，JSON 值） | 在存储上：`SqliteVectorStore`（偏移：+734） |
| `rig-lancedb` | `LanceDbVectorIndex`（src/lib.rs 偏移：+51；impl 偏移：+466） | `LanceDBFilter`（偏移：+166，SQL 谓词串，JSON 值） | lib.rs 偏移：+395（0.46 新增，`202c35e5d`/#3117） |
| `rig-mongodb` | `MongoDbVectorIndex<C>`（src/lib.rs 偏移：+138；impl 偏移：+416） | `MongoDbSearchFilter(Document)`（偏移：+337，`Bson` 值） | lib.rs 偏移：+469 |
| `rig-neo4j` | `Neo4jVectorIndex`（src/vector_index.rs 偏移：+23；impl 偏移：+205） | `Neo4jSearchFilter(String)`（src/lib.rs 偏移：+71，JSON 值） | vector_index.rs 偏移：+252 |
| `rig-postgres` | `PostgresVectorStore`（src/lib.rs 偏移：+34；impl 偏移：+400） | `PgSearchFilter(SqlCondition<Value>)`（偏移：+93，JSON 值） | lib.rs 偏移：+369 |
| `rig-surrealdb` | `SurrealVectorStore<C>`（src/lib.rs 偏移：+33；impl 偏移：+329） | `SurrealSearchFilter(String)`（偏移：+145，surreal `Value`） | lib.rs 偏移：+110 |
| `rig-scylladb` | `ScyllaDbVectorStore`（src/lib.rs 偏移：+38；impl 偏移：+445） | `ScyllaSearchFilter(SqlCondition<CqlValue>)`（偏移：+100，`CqlValue`） | lib.rs 偏移：+409 |
| `rig-s3vectors` | `S3VectorsVectorStore`（src/lib.rs 偏移：+131；impl 偏移：+322） | `S3SearchFilter(Document)`（偏移：+38，S3 `Document`） | lib.rs 偏移：+231 |
| `rig-helixdb` | `HelixDBVectorStore`（src/lib.rs 偏移：+165；impl 偏移：+302） | `HelixDBFilter`（偏移：+170，类型别名 = `Filter<serde_json::Value>`） | lib.rs 偏移：+266 |
| `rig-vectorize` | `VectorizeVectorStore`（src/lib.rs 偏移：+56；impl 偏移：+109） | `VectorizeFilter`（src/client/filter.rs 偏移：+19，JSON 值） | lib.rs 偏移：+153 |

结构细节示例（rig-lancedb）：`LanceDbVectorIndex::new(table, model: impl Into<DynModel<Embedding>>, id_field, search_params)`（偏移：+62）；`SearchParams`（偏移：+341：`distance_type/search_type/nprobes/refine_factor/post_filter/column`，`SearchType::Flat|Approximate` 偏移：+153）；`LanceDBFilter` 除 `SearchFilter` 五法外还有 `in_values/like/ilike/is_null/is_not_null/array_has_any/array_has_all/array_length/between`（偏移：+252~+331）与 `into_inner/not`（偏移：+243/+247）；`top_n` 投影出全部列（含嵌入列）、`top_n_ids` 只投影 id 列（偏移：+497/+521）。

- **存储/索引分离的变体**：sqlite 把「存储」（`SqliteVectorStore<T>`，建表/写嵌入，实现 `InsertDocuments`）与「索引」（`SqliteVectorIndex<T>`，搜索）拆开，`SqliteVectorStore::index(model)` 产索引；mongodb 则把 `SearchParams { exact, num_candidates }`（偏移：+308）挂在 index 上。
- **filter 的两类落法**：JSON 值 filter（qdrant/lancedb/neo4j/postgres/sqlite/vectorize/helixdb）自动获得 `DynamicSearchFilter` blanket 与 `search_vector_store` 的 `Tool` blanket impl；原生值 filter（milvus/mongodb/scylladb/s3vectors/surrealdb）各写一次 `SearchFilter` + `from_dynamic_filter`。
- **记忆会话存储复用**：`rig-sqlite` 的 `memory` feature 提供 `SqliteSessionStore`（src/memory.rs 偏移：+61），`rig-postgres` 提供 `PostgresSessionStore`（src/memory.rs），把 rig-memory 会话存进同一数据库；facade 的 `memory` feature 会连带打开（根 `Cargo.toml`：`memory = ["dep:rig-memory", "rig-postgres?/memory", "rig-sqlite?/memory"]`）。
- 服务型后端的集成测试在 `test-support/service-tests`（Docker 驱动，CI 慢车道）：`integrations.rs` 挂载 lancedb / mongodb / neo4j / postgres / qdrant / scylladb / sqlite / vectorize（偏移：+12~+35）。

### 嵌入与推理伴侣（非 VectorStoreIndex）

- `rig-fastembed`：本地嵌入的**嵌入模型**伴侣（`rig::fastembed`，facade feature `fastembed`/`fastembed-hf-hub`/`fastembed-ort-download-binaries`）。0.46 起它不再是独立 API，而是 rig-core 的 wire+transport：`text_embeddings(model, ndims)`（src/lib.rs 函数：text_embeddings 偏移：+67，产出 `Local<Embedding>` wire，`Local` 在 `crates/rig-core/src/driver/local.rs` 函数：Local 偏移：+41）+ `Fastembed` transport（函数：Fastembed 偏移：+89，`Transport<Local<Embedding>>` impl 偏移：+135，在调用进程内嵌入）。用法：`Fastembed::load(&FastembedModel::AllMiniLML6V2Q)?`（偏移：+97）→ `.embedding(&m, ndims)?`（偏移：+112）→ `Model<Local<Embedding>, Fastembed>`，可 `.erase()` 成 `DynModel<Embedding>` 喂给任意 store。native-only，不 target wasm32。
- `rig-candle`：本地 CPU 推理（Llama/SmolLM2 与原生可工具化的 Qwen3、YOLOv8 姿态估计，facade feature `candle`），与向量库并列但不同 trait。

---

## 🧠 嵌入能力（0.46 的表达方式）

`EmbeddingModel` trait 不存在了：嵌入就是一个 `Model<W, T>`，W 为 embedding wire（`Operation = Embedding`，`crates/rig-core/src/operation/modality.rs`，`impl Operation` 宏生成，偏移：+48；Response=`EmbeddingResponse`，偏移：+263-+264）。

```rust
// File: crates/rig-core/src/embeddings/embedding.rs
// 函数：embed_text 偏移：+24 —— Model<W, T>（W: Wire<Op = Embedding>）
// 函数：embed_text 偏移：+31 —— DynModel<Embedding>
pub async fn embed_text(&self, text: &str) -> Result<Embedding, ProviderError>
// 单次嵌入：发一批一条，取最后一个向量；空回复报 ProviderError::Response
```

- 响应 `EmbeddingResponse`（函数：EmbeddingResponse 偏移：+48）：`embeddings: Vec<Embedding>`（输入顺序，一条/文本）+ `usage` + `provider/model/response_id/provider_request_id/raw`。
- 向量 `Embedding { document: String, vec: Vec<f64> }`（函数：Embedding 偏移：+107；相等性只比 `document`）。
- 批量嵌入 `EmbeddingsBuilder<T: Embed>`（`crates/rig-core/src/embeddings/builder.rs` 函数：EmbeddingsBuilder 偏移：+29）：`new(impl Into<DynModel<Embedding>>)` → `.document(s)(..)`（偏移：+44/+55，入队时即提取文本）→ `.build().await`（偏移：+81）按 wire capabilities 的 `max_documents` 分并发批，保持插入顺序返回 `Vec<(T, Vec<Embedding>)>`；文档无文本时报错（偏移：+110）。
- 「取文本」由 `Embed` derive 承载（trait：`crates/rig-core/src/embeddings/embed.rs` 函数：Embed 偏移：+39，宏在 `crates/rig-derive/src/lib.rs` 偏移：+22，字段级 `#[embed]`；`to_texts`，embed.rs 偏移：+59）；`TextEmbedder` 累加文本片段（偏移：+47）。
- 距离度量 `VectorDistance`（`crates/rig-core/src/embeddings/distance.rs` 函数：VectorDistance 偏移：+17）：`dot_product`（+19）/`cosine_similarity(.., normalized)`（+24）/`angular_distance`（+29）/`euclidean_distance`（+38）/`manhattan_distance`（+41）/`chebyshev_distance`（+44）；固定 256 元素分块、从左到右求和，保证浮点结果可复现。
- 工具描述嵌入 `ToolSchema { name, context, embedding_docs }`（`crates/rig-core/src/embeddings/tool.rs` 函数：ToolSchema 偏移：+21，`Embed` impl 偏移：+27）供工具检索场景使用。

---

## 🔌 Agent 侧接入（dynamic_context）

0.46 里 agent 侧 RAG 不再经过效果总线：`AgentBuilder::dynamic_context(samples, index)`（`crates/rig-agent/src/agent/builder.rs` 函数：dynamic_context 偏移：+178）把索引包成 `RetrieveAdapter::new(index)`（`crates/rig-core/src/serve/adapters.rs` 函数：RetrieveAdapter 偏移：+585，`Serve` impl 偏移：+612，handler key `retrieve`/`retrieve:<label>`）注册进 agent 的 `Handlers` 表，并挂一个 `DynamicContext` hook（builder.rs 函数：DynamicContext 偏移：+43）：

- hook 在每次 completion 调用前（`on_completion_call`，偏移：+50）取 prompt 的 `rag_text()`（或最近一条带 rag 文本的历史消息），构造 `VectorSearchRequest::builder().query(..).samples(..)`，经 `ctx.bind(key)` 解绑出索引调 `top_n::<serde_json::Value>(request)`（偏移：+83），把结果以 `RequestPatch::extra_context` 拼进请求（偏移：+84）；失败则 `stop`（run 报错）。
- 另有 `dynamic_context_handler(samples, handler)`（偏移：+188）：用任意 retrieve 家族 handler（例如 `RetrieveAdapter::labelled(..)`，adapters.rs 偏移：+599）走同一生命周期，key 后缀 `retrieve:context#n`（偏移：+195）。
- serve 侧（`RetrieveAdapter::serve`，adapters.rs 偏移：+630）处理 `EffectKind::Retrieve { query }`：`RetrieveQuery::TopN/TopNIds { req }`（`crates/rig-core/src/effect/mod.rs` 函数：RetrieveQuery 偏移：+749）用 `req.try_map_filter(F::from_dynamic_filter)` 折回后端 filter，调 `top_n/top_n_ids`，应答 `Answered::Documents(RetrievedDocuments::Scored/Ids)`（effect/mod.rs 函数：Answered 偏移：+765、RetrievedDocuments 偏移：+815；文档经 `normalize_dynamic_document` 剪枝）；wire 上传的是 JSON 文档，类型化视图在客户端反序列化。
- 直接检索也可以不经 agent：`store.index(model)` 后直接 `top_n::<T>(VectorSearchRequest::builder().query(..).samples(..).build()).await`，或把索引当 `Tool` 注册（blanket impl，见上）。
- 检索效果的观察/门控：agent hook 的 `RetrieveDispatch`（`on_dispatch`/`on_outcome`，`crates/rig-agent/src/agent/hook.rs` 偏移：+576-+579，retrieve 效果默认 observe-only）。

---

## 🧠 记忆与会话（rig-memory，不再是效果）

0.44 文档里的 `ConversationMemory` trait、`.memory(backend)` 接 effect bus 的说法已失效：`EffectKind::Memory`/`MemoryOp` 删除，rig-core 中无 memory 模块（与 01 篇口径一致）。会话持久化是 `rig-memory`（facade feature `memory`，重导出 `rig::memory`）里 store 的普通操作：

- 存储契约（`crates/rig-memory/src/store.rs`）：`Files`（函数：Files 偏移：+53，按名读写文件）→ `Store`（函数：Store 偏移：+76，`logs/read_log/append_log/replace_log/destroy`；append 带读时长度条件，一步检查+写入，`LogWriteError::Changed` 拒绝第二个写者）→ `AsyncStore`（函数：AsyncStore 偏移：+131，异步版；每个 `Store` 自动是 `AsyncStore`，偏移：+171）。实现：`MemoryStore`（内存，偏移：+374）、`DirStore`/`DirFiles`（feature `fs`，src/dir.rs 偏移：+36/+45）。
- 会话 I/O（`crates/rig-memory/src/session.rs`）：`load(store, log)`（函数：load 偏移：+647）/`save(store, log, conversation)`（偏移：+695）及其异步版 `load_async`/`save_async`（`Session`，函数：Session 偏移：+20）；会话是 rig-core 的 `Conversation`（`crates/rig-core/src/conversation/mod.rs` 函数：Conversation 偏移：+88），单一格式 `FORMAT`（`crates/rig-memory/src/format.rs`），读严格：异格式或读不完整的会话拒收且不写。
- 窗口策略族（旧文的 `SlidingWindowMemory`/`TokenWindowMemory`/`PolicyMemory`/`CompactingMemory` 已不存在），现在是纯函数/纯结构：
  - `Recent`（`crates/rig-memory/src/recent.rs` 函数：Recent 偏移：+25，"一次请求发最近哪些消息"）：`LastMessages(n)`（偏移：+33，按条数）、`TokenBudget { max_tokens }`（偏移：+45，按 `HeuristicTokenCounter` token 预算）；`view(messages, &recent)`（偏移：+76）把起点向后移过被截断的 tool call，保证保留的结果都有对应调用。
  - `CompactionPolicy`（`crates/rig-memory/src/compaction.rs` 函数：CompactionPolicy 偏移：+256）：`summarizer`（`Summarizer`，偏移：+988，默认 `Summarizer::DEFAULT` 偏移：+997）+ `tracked: Vec<TrackArgument>`（偏移：+59，跟踪成功工具调用的字符串参数）+ `keep_recent: Option<usize>`（偏移：+266，自动压缩保留 token，None = 20k、至多输入上限 1/4）+ `keep_asked`（偏移：+269）+ `clearing: ClearToolOutputs`（偏移：+1321，先清旧工具输出再要摘要，默认保留最近 20k、<500 token 不清）+ `near_window: NearWindow`（偏移：+300）。切点由 `cut`（偏移：+407，`CompactReason::Asked/Threshold/Overflow` 偏移：+217）决定；摘要请求 `Summarizer::request(..)`（偏移：+1074，读 `ModelSpec` 的 input/output limit 算预算），`apply_summary`/`undo_summary`（偏移：+565/+683）把摘要拼进 `Conversation` 替换旧消息；`SummaryState`（偏移：+38）携带摘要与跟踪集，`estimate_tokens`（lib.rs 重导出）用 `HeuristicTokenCounter` 估算。
  - token 计算（`crates/rig-memory/src/tokens.rs`）：`TokenCounter`（偏移：+21）、`HeuristicTokenCounter`（偏移：+47）、`request_estimate`（偏移：+245）、`output_room`（偏移：+319）、`fits`（偏移：+329）。
- 接入：agent 侧 `.memory(store: impl rig_memory::AsyncStore + WasmCompatSend/Sync + 'static)`（`crates/rig-agent/src/agent/builder.rs` 函数：memory 偏移：+418）+ `.conversation(log: impl Into<String>)`（偏移：+436，默认 agent 名或 `agent`）：run 前 `load_async`、成功后一次 `save_async`（`crates/rig-agent/src/agent/memory.rs`，失败以 `PromptError::Memory` 失败 run，两个同读同长的写者第二个被 `SessionError::Changed` 拒）；示例见 builder.rs doc（偏移：+404-+416）。rig-ecs 侧是 `SessionLogPlugin`/`session_log`（`crates/rig-ecs/src/session_log.rs`，`SessionStore` 资源）增量保存每个 agent 一条 log，启动 `restore` 读回并结算崩溃遗留（01 篇口径）。编码 Agent 的压缩交互在 `plugins/rig-basics/src/compaction.rs`（基于 `CompactionPolicy` + `Summarizer`）。
- 会话改写/历史：`rewrite`（`crates/rig-memory/src/rewrite.rs`，`Rewrite` 偏移：+48，`RewrittenLog` 偏移：+425）、`history`/`as_of`（session.rs 偏移：+809/+860）、`SessionMeta`/`read_conversation`（src/meta.rs 偏移：+32、src/listing.rs 偏移：+20）、store 一致性契约测试 `conformance`（feature `test-utils`）。

---

## 🔄 向量检索调用流程

```mermaid
graph TD
    subgraph 写入侧
        DOC[文档 Vec of T, T: Embed] --> BLD[EmbeddingsBuilder.build<br/>按 max_documents 分批发嵌入请求]
        BLD --> PAIRS["Vec of (T, Vec Embedding)"]
        PAIRS --> INS[InsertDocuments::insert_documents<br/>12 后端皆实现, flatten_embedded 样板]
    end
    subgraph 查询侧
        Q[查询文本] --> EMB[store 内部 embed_text<br/>DynModel Embedding]
        EMB --> REQ[VectorSearchRequest<br/>query samples threshold filter]
        REQ --> TN[top_n T 或 top_n_ids]
        TN --> OUT["Vec VectorSearchResult T<br/>score id document"]
    end
    subgraph agent 接入
        OUT --> ADP[RetrieveAdapter<br/>Serve, key retrieve 或 retrieve label]
        ADP --> AGT[AgentBuilder.dynamic_context samples index<br/>DynamicContext hook 每轮 patch extra_context]
        INS -.->|或作为工具| TOOL[blanket Tool search_vector_store<br/>JSON 值 filter 的后端]
    end
    INS --> OUT
```

要点：嵌入发生在 store 内部（`top_n` 里 `embed_text(req.query())`）；agent 每轮只发一个 `VectorSearchRequest`，文档以 JSON 过 wire，类型化视图在客户端反序列化；写入侧的 `InsertDocuments` 要求调用方提供预计算嵌入（通常来自 `EmbeddingsBuilder`）。

---

## 🧩 总结

- 契约集中：一个检索 trait（`top_n` + `top_n_ids` 双方法）+ 一个插入 trait（`InsertDocuments`，12 后端全实现）+ 统一 `VectorStoreError` + `VectorSearchRequest` 结构体；filter 用 tagless-final 的 `SearchFilter` 按后端落型（JSON 值 / 原生值），JSON 值后端白得 `DynamicSearchFilter` blanket 与 `search_vector_store` 工具 blanket impl。
- 嵌入是 `Model<DynModel<Embedding>>` 值：provider 侧 `client.embedding(model, ndims)`，本地侧 `rig-fastembed`（`Local<Embedding>` wire + `Fastembed` transport），批量走 `EmbeddingsBuilder`，"取文本"由 `Embed` derive 承载。
- 检索与记忆都不再走效果总线：检索在 rig-agent 的 `Handlers` 表 + `AgentHook`（serve 协议里仍是 `EffectKind::Retrieve` 数据，`RetrieveAdapter` 处理）；记忆是 rig-memory store 的普通 load/save/append（`Recent` 窗口 + `CompactionPolicy` 压缩为纯函数/纯结构）。
- 内存实现（BruteForce / LSH）零依赖可测试；服务型后端的真实验证在 `test-support/service-tests`（Docker 驱动，CI 慢车道）。
