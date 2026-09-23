# Server-Sent Events（`nova.http.sse`）

Nova 在 flare 的 SSE 原语之上补了一层 Nova handler 用得上的东西：同步产出、心跳、Bearer 鉴权、断线续连、以及跨进程重启的日志回放。

```mojo
from nova.http.sse import (
    SseChannel, SseEvent, stream_sse_response, format_sse_event,
    SseHelper, nova_sse_stream, sync_sse_stream,
    heartbeat_sse_response, SseHeartbeatConfig,
    sse_event_with_id, sse_resume_id, SseReplayBuffer, SseJournal,
)
```

## 三条产出路径

**① 同步产出（有界流）** —— producer 跑完就关流，最适合"生成一批事件然后结束"的场景（LLM 输出、批量进度）：

```mojo
def stream_llm(req: NovaRequest) raises -> Response:
    @parameter
    def produce(mut ch: SseChannel, req: NovaRequest) raises:
        for token in plan_tokens(req):
            ch.push(SseEvent.message(token))
        ch.close()

    return nova_sse_stream(produce, req)
```

`sync_sse_stream(produce, content_type="text/event-stream")` 是内容类型可控的版本——换成 `application/octet-stream` 就是一块普通的 chunked 下载流（同一套机制，不是 SSE 格式）。它是 1.0.0 里从 `background_sse_stream` 改名的：旧名字暗示有后台线程，实际并没有。

**② 后台产出（无界流）** —— handler 返回之后继续往外推，走 `nova.http.streaming.background_stream_response`（Python 生产者线程），详见 [datastar.md](datastar.md) 与 [requests.md](requests.md)。

**③ 手动摆弄通道** —— `SseChannel` 自己 push / `next()` / `close()`，`stream_sse_response(ch)` 包成响应。`SseHelper` 是这一路的静态包装：`send_event(ch, data)`、`send_named(ch, name, data)`、`close_channel(ch)`、`streaming_response(ch)`。

## 事件与线格式

`SseEvent.message(data)` / `SseEvent.named(name, data)` / `SseEvent(...)` 带 `id`；`format_sse_event(ev)` 产出线格式帧（`data:` / `event:` / `id:` 加空行结尾）。**想支持续连就必须给事件带 id**——`sse_event_with_id(event_id, payload)` 就是为此存在的捷径。

## 心跳：别让代理替你断流

空闲连接常被中间层（60s 是常见的空闲超时）悄悄掐掉。`HeartbeatSseChannel` 在通道空的时候按间隔插心跳帧：

```mojo
var cfg = SseHeartbeatConfig(
    interval_ms=15000,        # 默认 15000
    event_name="ping",        # 非空则发 `event: ping`；为空则只发 `: keep-alive` 注释
)
return heartbeat_sse_response(ch, cfg)
```

给了 `event_name`，客户端就能 `addEventListener("ping", …)` 并把"长时间没收到 ping"当成流已死——比不可见的注释帧好用得多。

## 鉴权

浏览器 `EventSource` 不能自定义请求头，所以 Nova 提供 `sse_bearer_ok(req, token)`：同时接受 `Authorization: Bearer <token>` 与 `?token=<token>`，比较用 `constant_time_compare`（固定时长，不做提前退出）。失败时 `sse_unauthorized()` 给出标准 401 响应。

## 断线重连

`sse_resume_id(req)` 先读 `Last-Event-ID` 头（WHATWG §9.2.6 规定浏览器重连时会带），落空再看 `?lastEventId=` 查询参数（给被剥离了头的客户端留的门）。

续连的两级存储，语义不同：

| | `SseReplayBuffer`（内存） | `SseJournal`（文件） |
|---|---|---|
| 覆盖的事 | 断线**重连** | **进程重启**后客户端带着旧 id 回来 |
| 边界 | 本进程内存，FIFO，容量固定（`SseReplayBuffer(capacity=256)`） | 跨进程可读，但**一个文件一个写者** |
| 语义 | 空 resume id 不回放；id 在缓冲区里则从其后回放；id 未知（过期）则整份回放尽力补齐 | 同 `_read_text` / `append` / `events()` / `latest_id()` / `clear()`，`push_and_record(ch, ev)` 一边推一边记 |

无 id 的事件不进回放——它们没法被定位，重连时只能丢。

## 多 worker 的边界

`SseReplayBuffer` 是每进程一份：内核把重连分到另一个 worker 时，那份 worker 的历史更短，回放内容会不一样（见 [worker.md](worker.md)）。要一致就二选一：SSE 端点固定跑单进程，或者每个 worker 用独立的 journal 文件。**别把同一个 journal 文件给多个 worker 写。**

### 多 worker 下的 journal：各写各的，但互相同步

`SseJournal` 要求一进程一文件（两个进程同时 append 一个文件会把记录写坏）。代价是：**每个 journal 只知道它自己那个 worker 见过的事**。客户端重连落到另一个 worker 时，那边的 journal 没听过其余 worker 的事件 —— 重放会静默地少一段，而这恰恰是 journal 存在的意义要避免的。

`SseJournalFanOut` 补上这一环：仍然各写各的文件（没有并发写），但每条记录都会经 `RedisBus` 广播，其他 worker 收下后追加到自己的文件 —— 于是每个文件都收敛成完整事件流，重连落到谁身上都能重放。

```mojo
from nova.events import RedisBus
from nova.http.sse_fanout import SseJournalFanOut

var fanout = SseJournalFanOut(RedisBus("127.0.0.1", 6379), "/tmp/sse-w0.journal")

_ = fanout.record(ev)                    # 本地写一份 + 广播（无 id 的事件两者都不做）
_ = fanout.replay_after(last_id, ch)     # 先把远端补齐，再重放 ← 关键是这个顺序
```

- `replay_after` 会**先 pump 再重放**：先重放再补齐，就是在用一个还不完整的 journal 回答客户端。
- 保留上限（`max_events`）对到达的远端记录一样生效：别指望它是完整历史，它仍然是有上限的兜底。
- 绑定 `RedisBus` 而不是 UDP 那条，原因不是偏好：投递终点要回到一个 **Mojo 对象**（journal），而 `CrossProcessBus` 的接收在 Python 线程里、直接调 Python 回调，没有能把消息交回 Mojo 的环节。
- 仍然是**拉取式**：没人 pump，这个 worker 的文件就一直落后。对 journal 来说这近乎免费 —— 被查询的那一刻正是它该最新的时刻，但一个长期没人重连的 worker 确实会落后到那一刻为止。
- 仍然是 **at-most-once**：worker 宕机期间发出的记录，之后的 pump 也补不回来，那个洞是永久的。

## 相关

- Datastar 超媒体（本页机制的另一个使用面）：[datastar.md](datastar.md)
- LLM 的 token 流也是 SSE：`simulate_llm_tokens(text, delay_ms)` 可以把一段文本切成 token 大小的块做演示。
- MCP over SSE：[mcp.md](mcp.md)
