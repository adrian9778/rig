# 05-02 · 向量库伴侣 crate 模式：以 rig-sqlite / rig-qdrant 为范本

> 同步基线：workspace 0.46.0（2026-11 核对）。

> 相对 0.42 基线的主要变化（均回源码核对）：
> - **嵌入模型不再是 trait**：`EmbeddingModel` 在 0.45 删除。store 构造时持有的是 `Model<W,T>` 值，落到 `DynModel<operation::Embedding>`；查询用 `model.embed_text(query)`（`crates/rig-core/src/embeddings/embedding.rs`，`embed_text` 偏移 +24/+31）。
> - **返回结构化**：`top_n`/`top_n_ids` 返回 `Vec<VectorSearchResult<T>>`（score/id/document）与 `Vec<VectorSearchIdResult>`（score/id），不再是裸元组（`crates/rig-core/src/vector_store/mod.rs`，`VectorSearchResult` 偏移 +173、`VectorSearchIdResult` 偏移 +184）。
> - **InsertDocuments 覆盖全部 12 个后端**：`InsertDocuments`（mod.rs 偏移 +140）由 12 个向量库伴侣 crate 全部实现；**LanceDB 的实现是 0.46 新增**（`202c35e5d` / `#3117`，位于 `crates/rig-lancedb/src/lib.rs:395`）。

向量库后端不放进 rig-core：每家客户端依赖体积大、发布节奏不同。12 个后端各是一个伴侣 crate，依赖 `rig-core` 的两个 trait（`InsertDocuments` + `VectorStoreIndex`），通过 facade 的同名 feature 暴露为 `rig::sqlite`、`rig::qdrant` 等。本篇用两个真实实现讲清"加一个后端"的标准范式。

## 1. 定位

```mermaid
flowchart LR
    App[应用] -->|"rig = { features=['sqlite'] }"| Facade[rig facade companion_modules!]
    Facade --> CS[rig-sqlite]
    Facade --> CQ[rig-qdrant]
    CS & CQ -->|path + version 依赖| Core[rig-core: InsertDocuments / VectorStoreIndex / SearchFilter / Embed]
    CS --> Back1[(rusqlite + sqlite-vec + tokio-rusqlite)]
    CQ --> Back2[(qdrant-client)]
    CS & CQ -.feature 门.-> ST[test-support/service-tests: testcontainers 集成测试]
```

12 个向量 crate 与 facade 模块（`src/lib.rs:217-243`，feature 名=模块名，经 `companion_modules!` 宏 :187 展开）：

`helixdb`（:230）、`lancedb`（:231）、`milvus`（:232）、`mongodb`（:233）、`neo4j`（:234）、`postgres`（:235）、`qdrant`（:236）、`s3vectors`（:237）、`scylladb`（:238）、`sqlite`（:239）、`surrealdb`（:240）、`vectorize`（:241）。每行形如 `sqlite = rig_sqlite ["sqlite"]`，把 `rig-sqlite` 的 `pub use` 重导出为 `rig::sqlite`。

## 2. 范式总览（两个范本对比）

| 维度 | rig-sqlite（嵌入式，2148 行） | rig-qdrant（服务式，205 行） |
|---|---|---|
| Cargo 依赖 | `rig-core { path, version="0.46.0", default-features=false }`（不写 derive，`Embed` derive 由根 facade 的 `derive` feature 转发）；rusqlite / sqlite-vec / tokio-rusqlite | `rig-core` 同版本路径依赖，**default-features=false**；qdrant-client、uuid(v4) |
| store 类型 | `SqliteVectorStore<T>`（lib.rs:368，`T: SqliteVectorStoreTable:125`） | `QdrantVectorStore`（lib.rs:33） |
| 构造 | `new(conn, ndims):435`（**不再收模型，收向量宽度 ndims**）、`with_distance_metric:446`；无独立 builder | `new(client, model, query_params: QueryPoints):42`；无 builder |
| index 类型 | `SqliteVectorIndex<T>`（:1611，`new:1620`），由 `store.index(model):571` 产出 | store 即 index（直接 impl trait） |
| Filter | `SqliteSearchFilter:778`（`type Value = serde_json::Value`，impl `SearchFilter:932`） | `QdrantFilter(serde_json::Value)`（filter.rs:15，`type Value = serde_json::Value`，impl `SearchFilter`，`interpret:137`） |
| 写入 | `impl InsertDocuments for SqliteVectorStore`:734，`insert_documents<Doc: Serialize+Embed>:742` → `add_rows:715` / `add_rows_with_txn:578` | `impl InsertDocuments`:111，`insert_documents:112` upsert `PointStruct` |
| 查询嵌入 | index 内 `embed_text(req.query())` | `generate_query_vector:65` |
| trait impl | `impl VectorStoreIndex for SqliteVectorIndex`:2018，`top_n:2021`、`top_n_ids:2085` | `impl VectorStoreIndex`:163，`top_n:168`、`top_n_ids:189` |

**观察**：嵌入式后端把"建表/事务/行映射"写厚（T 是用户表类型，`SqliteVectorStoreTable` 描述列与元数据，`Column::indexed` 标记可过滤列），服务式后端薄到只有"请求翻译 + 响应映射"。两端的 trait 形状完全一致。

## 3. What：每个伴侣 crate 的固定组成

1. **Cargo.toml**：`rig-core` 用 `path + version` 双写（workspace 内开发、发布后按版本解析），`default-features = false` 避免拉入 reqwest 等。`Embed`/`Serialize` derive 由根 facade 的 `derive` feature（`Cargo.toml:515` `derive = ["dep:rig-derive", "rig-core/derive", ...]`）统一转发；qdrant 只在 example 上 `required-features = ["rig-core/derive"]`。
2. **Store（写侧）**：持有连接/客户端与嵌入模型；`new(..)` 配置，初始化后端专有结构（sqlite-vec 虚表、collection、keyspace/table）。
3. **Index（读侧）**：可与 store 同类型（qdrant/milvus/postgres/scylladb/s3vectors/vectorize/helixdb/surrealdb）或分开（sqlite 的 `store.index(model)`、mongodb 的 `MongoDbVectorIndex`、neo4j 的 `Neo4jVectorIndex`），持有查询所需模型。
4. **Filter**：一个后端专有类型 impl `SearchFilter`；canonical JSON 过滤在此翻译为 SQL 谓词串 / Qdrant `Filter`（`interpret`）/ BSON / CQL / surreal `Value` / S3 `Document`。
5. **两个 trait impl**：
   - `insert_documents<Doc: Serialize + Embed + WasmCompatSend>`：从 `(Doc, Vec<Embedding>)` 取嵌入（构造保证非空）+ 序列化文档 → 行/点；返回 `Result<(), VectorStoreError>`。
   - `top_n::<T: DeserializeOwned + WasmCompatSend>(VectorSearchRequest<Self::Filter>)`：嵌入 query（库内模型）→ ANN 查询 → 阈值/过滤/`samples` → `Vec<VectorSearchResult<T>>`；`top_n_ids` 免文档反序列化返回 `Vec<VectorSearchIdResult>`。
6. **错误**：用 rig-core 的 `VectorStoreError`（后端错误包进 `datastore(e)`，`mod.rs` 偏移 +108；嵌入失败经 `#[from] ProviderError`；缺 id 用 `MissingIdError`），不自定义字符串错误。
7. **模块挂载**：根 `src/lib.rs` 顶部 `companion_modules!` 加一行 `xxx = rig_xxx ["xxx"]`。
8. **examples/**：每个 crate 自带最小可跑示例（qdrant 的 `qdrant_vector_search`）。

## 4. How：一次跨层查询的路径（qdrant）

```mermaid
sequenceDiagram
    participant A as Agent/用户
    participant I as QdrantVectorStore（impl VectorStoreIndex）
    participant E as DynModel&lt;Embedding&gt;（构造时持有）
    participant Q as qdrant-client
    A->>I: top_n(VectorSearchRequest{query,samples,threshold,filter})
    I->>I: QdrantFilter.interpret(json)（filter.rs:137）
    I->>E: generate_query_vector(query)（lib.rs:65）
    E-->>I: 向量
    I->>Q: QueryPoints（vector + limit + score_threshold + filter）
    Q-->>I: Vec&lt;ScoredPoint&gt;
    I-->>A: Vec&lt;VectorSearchResult&lt;T: DeserializeOwned&gt;&gt;
```

sqlite 路径同构，差别是查询在 `SqliteVectorIndex` 的候选搜索里走 SQL + sqlite-vec 距离（`sqlite-vec` KNN 上限 `SQLITE_VEC_MAX_K = 4096`，lib.rs:43，超出回退到 brute-force `vec_distance_*` 标量全扫），事务写入走 `add_rows_with_txn`（:578）。注意 sqlite 的 store 不持有模型——它构造时只收 `ndims` 向量宽度，绑定模型发生在 `store.index(model)` 时刻，强制"入库与查询同模型"由调用方保证。
## 5. 伴侣 crate 对照表（0.46 名录）

下表逐 crate 核对自源码；核心类型列给出 impl `VectorStoreIndex` 的类型，`InsertDocuments` 列给出 impl 位置。

| crate | 核心类型（impl VectorStoreIndex） | `type Filter`（值类型） | `InsertDocuments` impl |
|---|---|---|---|
| `rig-qdrant` | `QdrantVectorStore`（src/lib.rs:33；impl :163） | `QdrantFilter`（src/filter.rs:15，`serde_json::Value`） | lib.rs:111 |
| `rig-milvus` | `MilvusVectorStore`（src/lib.rs:29；impl :244） | `Filter(String)`（src/filter.rs:123，`MilvusValue`） | lib.rs:203 |
| `rig-sqlite` | `SqliteVectorIndex<T>`（src/lib.rs:1611；impl :2018）；存储 `SqliteVectorStore<T>`（:368） | `SqliteSearchFilter`（:778，`serde_json::Value`） | 在存储上：`SqliteVectorStore` :734 |
| `rig-lancedb` | `LanceDbVectorIndex`（src/lib.rs:51；impl :466） | `LanceDBFilter`（:114，SQL 谓词串，`serde_json::Value`） | lib.rs:395（**0.46 新增**，`202c35e5d`/#3117） |
| `rig-mongodb` | `MongoDbVectorIndex<C>`（src/lib.rs:138；impl :416） | `MongoDbSearchFilter(Document)`（:337，`Bson`） | lib.rs:469 |
| `rig-neo4j` | `Neo4jVectorIndex`（src/vector_index.rs:23；impl :205） | `Neo4jSearchFilter(String)`（src/lib.rs:71，`serde_json::Value`） | vector_index.rs:252 |
| `rig-postgres` | `PostgresVectorStore`（src/lib.rs:34；impl :400） | `PgSearchFilter(SqlCondition<serde_json::Value>)`（:93，JSON 值） | lib.rs:369 |
| `rig-surrealdb` | `SurrealVectorStore<C>`（src/lib.rs:33；impl :329） | `SurrealSearchFilter(String)`（:145，surreal `Value`） | lib.rs:110 |
| `rig-scylladb` | `ScyllaDbVectorStore`（src/lib.rs:38；impl :445） | `ScyllaSearchFilter(SqlCondition<CqlValue>)`（:100，`CqlValue`） | lib.rs:409 |
| `rig-s3vectors` | `S3VectorsVectorStore`（src/lib.rs:131；impl :322） | `S3SearchFilter(aws_smithy_types::Document)`（:38，S3 `Document`） | lib.rs:231 |
| `rig-helixdb` | `HelixDBVectorStore`（src/lib.rs:165；impl :302） | `HelixDBFilter`（:170，类型别名 = `Filter<serde_json::Value>`） | lib.rs:266 |
| `rig-vectorize` | `VectorizeVectorStore`（src/lib.rs:56；impl :109） | `VectorizeFilter(Value)`（src/client/filter.rs:19，`serde_json::Value`） | lib.rs:153 |

- **存储/索引分离的变体**：sqlite 把「存储」（`SqliteVectorStore<T>`，建表/写嵌入，实现 `InsertDocuments`）与「索引」（`SqliteVectorIndex<T>`，搜索）拆开，`SqliteVectorStore::index(model)`（:571）产索引；mongodb 把 `SearchParams { exact, num_candidates }`（:308）挂在 index 上，`MongoDbVectorIndex::new`（:271）查询时用 `$vectorSearch` 阶段；neo4j 的 `Neo4jVectorIndex` 单独一文件 `src/vector_index.rs`。
- **filter 的两类落法**：JSON 值 filter（qdrant / lancedb / neo4j / postgres / sqlite / vectorize / helixdb）自动获得 `DynamicSearchFilter` blanket 与 `search_vector_store` 的 `Tool` blanket impl（`mod.rs` 偏移 +191）；原生值 filter（milvus `MilvusValue` / mongodb `Bson` / scylladb `CqlValue` / surrealdb surreal `Value` / s3vectors S3 `Document`）各写一次 `SearchFilter` + `from_dynamic_filter`。
- **记忆会话存储复用**：`rig-sqlite` 的 `memory` feature 提供 `SqliteSessionStore`（src/memory.rs:61），`rig-postgres` 提供 `PostgresSessionStore`（src/memory.rs:67），把 rig-memory 会话存进同一数据库；facade 的 `memory` feature 会连带打开（根 `Cargo.toml:501` `memory = ["dep:rig-memory", "rig-postgres?/memory", "rig-sqlite?/memory"]`）。
- 服务型后端的集成测试在 `test-support/service-tests/integrations.rs`（Docker 驱动，CI 慢车道）：以 `#[path = "../../tests/integrations/..."]` 挂载 **lancedb / mongodb / neo4j / postgres / qdrant / scylladb / sqlite / vectorize** 八个后端（由对应 feature 门控）。

## 6. 从零加一个向量后端：清单

1. `cargo new --lib crates/rig-<backend>`，加 workspace（自动，members=`crates/*`）。
2. Cargo.toml 依赖 rig-core（path+version、`default-features=false`、按需 derive）与后端客户端。
3. 定义 store（+ 可选 index）、后端 filter 并 impl `SearchFilter`（指定 `type Value`）。
4. impl `InsertDocuments` 与 `VectorStoreIndex`（含 `top_n_ids`，两者都要）；bound 用 `WasmCompatSend/WasmCompatSync`。
5. 错误映射到 `VectorStoreError`（后端错误走 `datastore(e)`）；写 `src/tests.rs` 兄弟测试（mock 嵌入模型）+ 一个 per-crate example。
6. 根 facade `companion_modules!` 加 feature/模块；Cargo features 矩阵与文档同步（`Cargo.toml` 的 `[dependencies]` + `[features]` 两处）。
7. 服务测试：在 `tests/integrations/<backend>.rs` 写 testcontainers 用例，在 service-tests 的 `integrations.rs` 挂 feature。

## 7. 边界与坑

- 版本双写（path+version）不能漏，否则发布到 crates.io 后解析失败。
- `top_n` 的文档反序列化是泛型 `T`，后端只能存/取 JSON；用户文档字段改名是破坏性数据迁移，与 crate 无关。
- 查询嵌入必须用**与入库相同的模型**（维度一致）：嵌入式后端（sqlite）在 `store.index(model)` 时绑定模型，服务式后端在 `new(client, model, ..)` 时绑定。
- 不要把服务测试放进伴侣 crate 的 `#[cfg(test)]`：CI 无容器时会红；走 service-tests feature。
- sqlite 这类嵌入式后端注意文件锁与 tokio 运行时（tokio-rusqlite），别在 async 里阻塞调用 rusqlite；sqlite-vec 的 KNN 上限 4096 超出要回退全扫。
- `LanceDBFilter` 的列名与数组边界是**逐字拼接**进 SQL 谓词的，不能带不可信输入；字符串值做引号转义。

## 8. 自检问题

1. 为什么 qdrant crate 只要 205 行而 sqlite 要 2148 行？差异集中在哪？
2. 新增后端时，什么情况下需要 rig-core 的 `derive` feature？0.46 里它是怎么转发的？
3. Filter 从模型侧 JSON 到后端表达式的翻译函数在两个范本里分别叫什么？
4. 为什么集成测试不放在伴侣 crate 自己的 tests/ 里？
5. facade 上启用 `rig::qdrant` 需要改哪两处？
