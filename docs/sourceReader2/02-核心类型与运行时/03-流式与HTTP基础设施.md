# 02-03 · 流式与 HTTP 基础设施：传输契约与流式运行时

> 同步基线：workspace 0.46.0（2026-11 核对）
>
> 0.45 模型契约重写把传输从 rig-core 拆了出去：**传输契约独立为 `rig-http` crate**（`HttpClientExt` / `DynHttpClient` / `WebSocketClientExt` / `WasmCompatSend` / `WasmCompatSync` / `WireFrame` 分帧），rig-core 不再命名任何具体传输（`crates/rig-core/src/lib.rs:54` 仅重导出 `rig_http::http_client`，`:82` 重导出 `wasm_compat`，`:86` 重导出 `ws_client`）。具体传输由 `rig-reqwest`（HTTP）与 `rig-tungstenite`（WebSocket）供给。HTTP 客户端只是 `Transport` 的实现之一——见姊妹库 `docs/sourceReader/01-架构总览.md`。

## 1. 定位

```
┌───────────────────────────────────────────────────────────────────────┐
│  rig-http（传输契约，无实现）crates/rig-http/src/                        │
│  http_client/{mod,framing,erased,middleware,multipart}.rs               │
│  ws_client.rs · runtime.rs · wasm_compat.rs                             │
└──────────────┬──────────────────────────────────────────────────────────┘
               │ 实现：rig-reqwest（ReqwestClient）、rig-tungstenite（TungsteniteClient）
┌──────────────▼──────────────────────────────────────────────────────────┐
│  rig-core 驱动层 driver.rs：Transport trait + http_transport blanket     │
│  Model<W,T> = Wire（纯数据端点）+ Transport（发送载荷）；HTTP 即默认传输  │
└──────────────┬──────────────────────────────────────────────────────────┘
               │ 每帧经 driver.rs 的 read/step：分类 → 解码 → Reassemble 重建 raw
┌──────────────▼──────────────────────────────────────────────────────────┐
│  流式消费者 streaming/：Streamed<Op> · Item<StreamEvent> · StreamRecord  │
└───────────────────────────────────────────────────────────────────────┘
```

```mermaid
flowchart TB
    subgraph TransportImpl["具体传输（独立 crate）"]
        RQ[rig-reqwest: ReqwestClient impl HttpClientExt]
        TG[rig-tungstenite: TungsteniteClient impl WebSocketClientExt]
    end
    subgraph Contract["rig-http 传输契约（crates/rig-http/src/）"]
        H[http_client/mod.rs: HttpClientExt + Error + LazyBody + retryable_status]
        F[http_client/framing.rs: Framing / SseFramer / NdjsonFramer / WireFrame]
        E[http_client/erased.rs: DynHttpClient 类型擦除]
        MW[http_client/middleware.rs: HttpMiddleware]
        MP[http_client/multipart.rs: MultipartForm/Part]
        WS[ws_client.rs: WebSocketClientExt/WebSocketConnection]
        WC[wasm_compat.rs: WasmCompatSend/Sync + WasmBoxedFuture/Stream + timeout]
        RT[runtime.rs: bind/bind_stream tokio 句柄]
    end
    subgraph Driver["rig-core 驱动（crates/rig-core/src/driver.rs）"]
        TR[Transport trait + http_transport blanket impl]
        MD[Model<W,T= DynHttpClient>: stream/call]
        ST[STREAM_IDLE_TIMEOUT:300s + idle_within]
    end
    subgraph Streaming["流式词汇（crates/rig-core/src/streaming/）"]
        STRE[Streamed / Item / StreamEvent / StreamRecord / UnknownPayload]
    end
    RQ --> H
    TG --> WS
    H --> F
    F --> TR
    E -.类型擦除.-> H
    MW -.包装.-> H
    RT --> RQ
    WC -.wasm 约束.-> H
    TR --> MD --> STRE
    ST --> MD
```

## 2. Why

1. **传输与协议分离（0.45 拆 crate 的动机）**：Rig 要支持 reqwest、浏览器 fetch（WASM）、gRPC、用户自研客户端。`HttpClientExt` 只有三个动词（普通 / multipart / 流式发送），SSE/NDJSON 分帧建立在其上。rig-core 只依赖 `rig_http::http_client` 的 trait，具体 `rig-reqwest` 是注入的。换传输不重写协议。
2. **HTTP 客户端只是 Transport 的一种实现**：`Transport<W>`（`driver.rs:212`）抽象"打开一次回复"，而 `HttpClientExt` 经 blanket impl（`driver/http_transport.rs:15`）对每个编码 `Encoded`、读取 `WireFrame` 的 Wire 自动成为传输。Local 运行时、代理、mock 也可以实现 `Transport`。
3. **分帧是一次性的**：`rig-http/src/http_client/framing.rs` 把 SSE 与 NDJSON 都做成增量 push parser（`SseFramer:245`、`NdjsonFramer`、`FRAME_LIMIT`），产出统一 `WireFrame`（`Text`/`Bytes`）。wire 层解码器只消费 `WireFrame`，不碰字节。
4. **无头流式语义（0.46 强化）**：流与 `call()` 走同一个 `Model::open` → 同一 `Operation::fold`，`Streamed::finish()` 把流收束为一次 `call()` 等价响应；`Reassemble`（`wire/document.rs:28`）把流的事件重建为 provider 原始文档（`raw`），与一次性回复对齐。
5. **空闲超时是可配置的数据**：`STREAM_IDLE_TIMEOUT`（`driver.rs:69`）默认 300s，`with_idle_timeout(None)` 关闭，经 `idle_within` 生效——超时抛 `ProviderError::Stalled`（0.46 新增）。

## 3. What：类型清单（均回源码核实）

### 3.1 HttpClientExt — `rig-http/src/http_client/mod.rs:204`

```rust
pub trait HttpClientExt: WasmCompatSend + WasmCompatSync {
    fn send<T, U>(&self, req: Request<T>)
        -> impl Future<Output = Result<Response<LazyBody<U>>>> + WasmCompatSend + 'static
    where T: Into<Bytes> + WasmCompatSend, U: From<Bytes> + WasmCompatSend + 'static;
    fn send_multipart<U>(&self, req: Request<MultipartForm>)
        -> impl Future<Output = Result<Response<LazyBody<U>>>> + WasmCompatSend + 'static
    where U: From<Bytes> + WasmCompatSend + 'static;
    fn send_streaming<T>(&self, req: Request<T>)
        -> impl Future<Output = Result<StreamingResponse>> + WasmCompatSend
    where T: Into<Bytes> + WasmCompatSend;
}
```

- 请求/响应直接重导出 `http` crate（`mod.rs:12`）；body 泛型化。`LazyBody<U>`（`:171`）延迟读取，`StreamingResponse = Response<BoxedStream>`（`:177`）。
- `Error`（`:37`）：`Protocol / InvalidStatusCodeWithDetails{status,body,headers} / InvalidHeaderValue / NoHeaders / StreamEnded / InvalidContentType / Transient(BoxError) / Permanent(BoxError)`。`Transient`/`Permanent` 把"无响应失败是否可重试"交给传输自己分类。
- **`retryable_status`**（`:162`）：唯一的状态→可重试表——408/425/429 与全部 5xx 可重试，其余否。`Error::is_transient`（`:129`）把 `StreamEnded`/`Transient` 与 `retryable_status` 并集。**Retry-After 不在此解析**：注释（`:106`）明示 headers 会随错误进入 rig-core 的 `ErrorReport`，由 `retry_after`（`error.rs:518` 附近）读取。
- `DynHttpClient`（`erased.rs:84`）：`Arc<dyn ErasedHttpClient>` + `Vec<Arc<dyn HttpMiddleware>>`，`impl HttpClientExt`（`:218`），是所有 `Model<W>` 默认 `T`。
- `HttpMiddleware`（`middleware.rs:47`）：`before_request_headers / before_request_body / after_response` 三相位，包装传输做日志/鉴权刷新/指标。

### 3.2 分帧与 SSE — `rig-http/src/http_client/framing.rs`

- `Framing` 枚举（`:36`）：`Sse / Ndjson / Whole`；`Framing::split`（`:75`）把整个 body 切成解码器可读的帧。
- `WireFrame`（`:93`）：`Text(String) / Bytes(Vec<u8>)`——传输层只做字节拆分，解码器绝不拆字节。
- `SseFramer`（`:245`）：增量 WHATWG event-stream push parser，`FRAME_LIMIT=64MiB`（`:20`），超限报 `TooLarge`。data 空白事件是心跳不产出帧。EOF 不派发未完成事件（注释 `framing.rs:2`）。
- `NdjsonFramer`：允许末尾未终止行通过 `finish()`。

### 3.3 Transport 与 HTTP 传输 — `rig-core/src/driver.rs`

- `Model<W, T = DynHttpClient>`（`driver.rs:52`），`pub struct`，wire/transport 两半皆公开。
- `Transport<W>`（`driver.rs:212`）：`fn send(&self, payload, exchange) -> Opening<W::Frame>`；`Opening`/`Opened` 包装"打开一次回复"。交换结构 `Exchange{ mode, extensions }`（`:222`）。
- **http_transport blanket**（`driver/http_transport.rs:15`）：`impl<W: Wire<Payload=Encoded, Frame=WireFrame>, H: HttpClientExt + …> Transport<W> for H`。`send` 分 unary（`unary:73`，`Framing::split` 整帧）与 streaming（`streaming:111`，`Framer::push` 逐 chunk）；非 200 响应 `reject_response`（`:339`，body 截断 `REJECTED_BODY_LIMIT=1MiB`）；错误 content-type 拒绝（`wrong_content_type:291`）。
- **`STREAM_IDLE_TIMEOUT`**（`driver.rs:69`）= 300s，`with_idle_timeout`（`:95`）关闭；`idle_within`（`:582`）只在 Streaming 模式生效，Unary 永不超时。超时→`ProviderError::Stalled`（`error.rs:335`）。

### 3.4 流式词汇 — `rig-core/src/streaming/`

| 文件 | 内容 |
|------|------|
| `mod.rs`（343） | `Streamed<Op>`（公共流，`finish()` 折叠为一次响应）、`Item<Op::Event>`（`Event`/`Unknown`）、`UnknownPayload`、`Relayed`/`StreamEvents`（handler 中继）、`StreamRecord::parse` |
| `event.rs`（410） | `StreamEvent`（`Start{part,kind,name}`/`Text`/`Reasoning`/`Arguments`/`End{content}`）、`Part`、`PartKind`（Text/Reasoning/ToolCall/Image/Opaque）、`SequenceError` |
| `tests.rs`、`unknown_payload_tests.rs` | 流契约与未知帧诊断测试 |

- `Streamed::finish()`（`mod.rs:184`）：读完整个流后用 `Shared::conclude` 折叠。流被 provider 截断（无终态记录）→ `ProviderError::Truncated`；`into_relay`（`:289`）的中继无响应即关闭。
- **0.46 流错误语义**：终态记录只在 provider 明确结束（`response.output_item.done` / 等效）时产出；传输断流（`Transport` 在 `finishReason` 后失败）不再合成为干净结束（`MIGRATING.md` 0.44→0.45 "streams cut off mid-response"）。

### 3.5 传输错误语义——未完成工具调用（0.46 收尾）

`Fold::close_open`（`operation/completion.rs:1029`）在 provider 结束时关闭所有未收束项，把仍未完整的调用记为 `unfinished`（`CompletionResponse::unfinished_calls`：`:344` 字段 / `:455` 迭代器，序列化表示 `CompletionResponseRepr` 持于 `:641`）。判定"被截断"的依据是 `FinishReason::truncated_output`（`request.rs:276`：`Length | ContentFilter`）：

- **一个在 output limit 处被截断的工具调用以"cut off"作答，绝不执行**（`git log 7ac7d3a9a #3300`）：Chat Completions 解码器把被 limit 截断的调用按未完成关闭；`close_item` 现在无论哪条路径关闭都记录未完成调用。
- **一个 provider 流未完成关闭的工具调用是本次回复的未完成调用之一**（`git log 57592e2ae #3298`）；Responses 侧 `response.output_item.done` 带 `"status":"incomplete"` 的调用同样记录。
- **以流事件重述的回复携带畸形调用的原文参数**（`git log 4f3e62265 #3288`）：参数解析失败的调用重述模型发送的原文，无参数文本的调用不重述参数事件。

### 3.6 WebSocket — `rig-http/src/ws_client.rs`

- `Frame`（`:19`：Text/Binary/Ping/Pong/Close）、`CloseFrame`（`:34`）、`ConnectOptions`（`:43`，`with_timeout`）。
- `trait WebSocketClientExt: Clone + …`（`:67`）`connect(request, options) -> BoxedWebSocketConnection`；`trait WebSocketConnection`（`:80`）`send/recv/close`（顺序调用）。`websocket_url`（`:117`）把 HTTP(S) 转 WS(S)。
- 唯一内置实现 `rig-tungstenite`（native only，`lib.rs` 上 wasm 直接 `compile_error!`）。OpenAI Responses 会话为 `responses_api/websocket.rs` 的 `ResponsesWebSocketSession`（`:300`），其 builder 持 `cache_key`（`:211/255`，作为 prompt-cache 路由键）。

### 3.7 WASM 兼容 — `rig-http/src/wasm_compat.rs`

- `WasmCompatSend`（`:39`）/ `WasmCompatSync`（`:64`）：native 上 = `Send`/`Sync`，浏览器 wasm 上为无操作 marker（单线程假设，`:12` 注释）。`compile_error!` 拒绝 threaded wasm（`:19`）。
- `WasmBoxedFuture`/`WasmBoxedStream`：native 带 `+ Send`，wasm 不带。
- `timeout`/`sleep`（`:109/128`）：executor 无关的定时器，native 用 `futures-timer`，wasm 用 `setTimeout` 后端。

### 3.8 运行时绑定 — `rig-http/src/runtime.rs`

`handle()`（`:44`）取当前 tokio runtime，否则惰性启动单线程回退 runtime；`bind`/`bind_stream`（`:59/76`）在每次 poll 进入该句柄，让 Bevy/smol 等宿主直接 poll 而无需 spawn 任务。

## 4. How：一次流式补全的字节旅程

```mermaid
sequenceDiagram
    participant M as Model<W, DynHttpClient>
    participant TR as Transport (http_transport blanket)
    participant HT as HttpClientExt (ReqwestClient)
    participant FR as Framer (SseFramer/NdjsonFramer)
    participant DR as driver::read/step (decoder+Reassemble)
    participant ST as Streamed<Op>
    participant AF as Streaming::finish()
    M->>TR: stream(request) → open(payload, Mode::Streaming)
    TR->>HT: send_streaming(request)
    HT-->>TR: StreamingResponse (BoxedStream<Result<Bytes>>)
    TR->>FR: framer.push(chunk) 逐 chunk → WireFrame
    FR-->>DR: WireFrame (Text/Bytes)
    DR->>DR: classify → triage → decode → reassembler.absorb(event)
    DR-->>ST: 每帧 yield()；空闲超时经 idle_within 报 Stalled
    ST-->>AF: Item<StreamEvent>（Start/Text/Reasoning/Arguments/End）
    AF-->>AF: finish() 用 Shared::conclude 折叠；未收束调用记 unfinished
    AF-->>M: CompletionResponse（与 call() 等价）
```

"从零实现一个新传输"：impl `HttpClientExt` 三个方法即可——SSE、NDJSON、multipart、全部 provider 自动可用。rig-reqwest 与 WASM fetch 传输是仅有的范本。

## 5. 边界与坑

- `PauseControl` 概念在 0.45 起被 `Streamed` 的**原生背压**取代：`Streamed::poll_next` 就是普通 `Stream`，stop-polling 即暂停，drop 即取消（`Streamed` 文档注释 `streaming/mod.rs:93-95`），无需单独 pause 原语。
- `StreamingResponse` 的 body 类型是 `BoxedStream<Result<Bytes>>`（`mod.rs` / `http_client/mod.rs:174`），别在传输边界引入 provider 专用 body 类型。
- 新 provider 的 SSE 不要手写逐行解析：走 `Framing` + 实现 `Wire`/`Decoder`，否则丢掉 `FRAME_LIMIT`、content-type 检查与 unknown-frame 诊断。
- 不要用 serde `#[serde(untagged)]` 吞掉未知 provider 负载——`WireEvent::Unknown`（`wire.rs:522`）刻意分类后 `warn_and_deliver`（`driver.rs:triage`），有 `unknown_payload_tests.rs` 覆盖。
- WASM 上无内置 websocket、无 tungstenite；multipart 能力取决于所选传输。wasm 上 `Send` 约束放宽为 marker，不要因此以为 `Rc` 是线程安全的。
- 流空闲超时（`STREAM_IDLE_TIMEOUT`）管的是**一次流式回复长时间无帧**；429/5xx 重试是 run 层基于 `ErrorReport::retryable` 的另一套（见 07 篇），不要混用。
- 200 OK 但体内是 `{"error":…}`：unary 路径经 `Framing::split` 若分不出帧、或 provider 信封（`ProviderEnvelope`）被识别为失败。

## 6. 自检问题

1. 为什么 SSE 分帧不写在 rig-reqwest，而在 rig-http 的 `framing.rs`？
2. 一个 delta 流凭什么保证 `Streamed::finish()` 与非流式 `call()` 等价？哪些组件参与？
3. provider 在 output limit 处截断一个工具调用，哪一层、用什么判定把它记为 `unfinished` 并"以 cut off 作答"？
4. `DynHttpClient` 相比 0.42 的 `BoxedHttpClient` 多了哪一层（middleware 栈）？`with_middleware` 与 `clone` 的关系是什么？
5. 200 OK 但体内是 provider 错误信封，在哪一层被识别为失败？