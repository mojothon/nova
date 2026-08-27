# Datastar SSE 超媒体（`nova.datastar`）

0.8.0 起，Nova 直接生成 [Datastar 1.0](https://data-star.dev/) 协议的 SSE 事件，一行代码把服务端渲染的 HTML 片段或信号状态推送进页面，免去手写 WebSocket 或客户端轮询。

## 设计

Datastar 是 SSE 上的超媒体协议：服务端发出 `datastar-patch-elements` / `datastar-patch-signals` 事件，客户端 SDK（如 `@sudodevnull/datastar`）按行式协议（`data: 键 值`）解析并打补丁。Nova 侧复用 flare `SseEvent` + `SseChannel`，因此与 SSE 断点续传（`SseReplayBuffer`，见生产工具箱）天然配合。

## 打补丁元素（patch_elements）

`patch_elements` 接收 HTML 片段与可选的 selector / mode 等参数，产出单条 SSE 事件：

```mojo
from nova.datastar import patch_elements, PatchElements

# 用 id 定位（默认 outerHTML 替换）
var ev = patch_elements("<div id='clock'>12:34</div>")

# 显式 selector + 前置插入
var ev2 = patch_elements(
    PatchElements(
        elements="<li>新项</li>",
        selector="#todo-list",
        mode=PATCH_MODE_PREPEND,
    )
)
```

`PatchElements` 字段：`elements`（HTML 片段，可含换行，逐行加 `elements ` 键前缀保持字节精确）、`selector`（空则按片段顶层元素 `id` morph）、`mode`（八态：outer / inner / append / prepend / before / after / remove / text，默认 outer）、`namespace`（`svg` / `mathml`）、`use_view_transition` + `view_transition_selector`（View Transition）。仅输出非默认字段，帧紧凑。

## 打补丁信号（patch_signals）

```mojo
from nova.datastar import patch_signals

# 推送一组信号（JSON 对象）
var ev = patch_signals('{"count": 3, "message": "hi"}')

# 仅当客户端当前无同名信号时才写入
var ev2 = patch_signals('{"theme": "dark"}', only_if_missing=True)
```

`patch_signals(signals, only_if_missing)` 的 `signals` 参数为 JSON 字符串，直接作为 `data: signals <json>` 行输出。

## 与 SSE 通道配合

事件返回 flare `SseEvent`，可直接写入 `SseChannel` 或经 `stream_sse_response` 输出：

```mojo
from nova.http.sse import SseChannel

var ch = SseChannel()
ch.send(patch_elements("<div id='clock'>12:35</div>"))   # 推给所有订阅者
```

配套测试见 `tests/test_datastar.mojo`（10 用例，run_tests.sh 节 64）。
