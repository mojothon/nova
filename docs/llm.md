# LLM Provider（`nova.llm`）

统一的多厂商 LLM 接入层：单一 `ChatRequest → ChatResponse` 抽象、流式 SSE、结构化输出、成本台账、多 Provider 回退，以及基于 MAX Engine 的本地推理。

## 快速开始

```mojo
from nova.llm import OpenAIProvider, chat_simple, ChatRequest, Message

# api_key 缺省时自动读取 OPENAI_API_KEY 环境变量
var provider = OpenAIProvider()
var reply = chat_simple(provider, "Hello!", system_prompt="You are terse.")
print(reply.content)
```

## 核心类型

| 类型 | 说明 |
|------|------|
| `Message` | 对话消息，`Message.system(text)` / `Message.user(text)` / `Message.assistant(text)` 构造，可带 `tool_calls` |
| `ChatRequest(model, messages, temperature, max_tokens, stream, tools, response_format)` | 一次请求；`stream=True` 时用 `chat_stream` |
| `ChatResponse(content, model, finish_reason, prompt_tokens, completion_tokens, tool_calls)` | 一次回复，含 token 用量 |
| `StreamChunk(content, delta, finish_reason)` | 流式增量块 |

## Provider

### OpenAIProvider

`OpenAIProvider(api_key="", base_url="https://api.openai.com/v1", default_model="gpt-4o", timeout_ms=60_000)`。方法：`chat(request)` 同步；`chat_stream(request)` 返回 `List[StreamChunk]`；`chat_to_sse(chat_id, request)` 把回复编码为 SSE 事件（含 `[DONE]`）；`chat_to_sse_stream(chat_id, request)` 流式 SSE。

### AnthropicProvider

`AnthropicProvider(api_key="", base_url="https://api.anthropic.com", default_model="claude-sonnet-4", api_version="2023-06-01", timeout_ms=60_000)`。方法同上，自动做 OpenAI → Anthropic 消息映射。

### OpenAICompatProvider 与厂商工厂

兼容 OpenAI 协议的服务（DeepSeek、通义千问、Gemini、Ollama 等）用 `OpenAICompatProvider(base_url, api_key="", default_model="")`，只需换 `base_url`。预置工厂：

| 工厂 | 指向 |
|------|------|
| `deepseek_provider(api_key="")` | `https://api.deepseek.com`（无 `/v1`，实测可用），默认 `deepseek-chat`；**已真机联调**（2026-11-05） |
| `qwen_provider(api_key="")` | `https://dashscope.aliyuncs.com/compatible-mode/v1`，默认 `qwen-plus`；**已真机联调**（2026-11-06，经 `DASHSCOPE_BASE_URL` / `_MODEL` 指向企业 MaaS 网关） |
| `gemini_provider(api_key="")` | Gemini REST 端点，默认 `gemini-2.0-flash`；**已真机联调**（2026-11-06，经 `GEMINI_BASE_URL` / `_MODEL` 指向私有网关） |
| `mistral_provider(api_key="")` | `https://api.mistral.ai/v1`，默认 `mistral-large-latest`（未联调，按需搁置） |
| `ollama_provider(base_url="http://localhost:11434/v1")` | 本地 Ollama（默认模型 `llama3.1`；**已真机联调**，见 `tests/test_llm_ollama_live.mojo`） |

四个带 key 的工厂共用一套真机联调测试 `tests/test_llm_extra_live.mojo`（run_tests.sh 节 127）：环境里
有哪家的 key 就真跑哪一家 —— 非流式补全（content / 模型回显 / token usage 全部解析）+ 真流式，且
**不做模型探测**，故意打工厂文档写的默认模型，默认模型下线了就该响。缺 key 打印小写 `skip:` 跳过；
全缺才向 runner 报 `SKIP:`。**DeepSeek 于 2026-11-05、Qwen 与 Gemini 于 2026-11-06 联调通过**
（Qwen / Gemini 走的是 `<前缀>_BASE_URL` / `_MODEL` 覆盖后的私有网关，验的是 OpenAI 兼容协议路径；
Mistral 未跑 —— 设了对应 key 再跑即验）。转卖型网关的共享账号池会间歇报 `502` / `503` /
`All available accounts exhausted`，该测试对这几类**瞬态上游错误重试一次**（15 s 退避），
其余错误（4xx、畸形流）照旧直接红。

私有部署 / 企业 MaaS 工作空间：每个厂支持两个可选环境变量覆盖（`<前缀>` 取 `DEEPSEEK` /
`DASHSCOPE` / `GEMINI` / `MISTRAL`）—— `<前缀>_BASE_URL` 换端点（如企业 MaaS 网关也讲
DashScope 兼容协议）、`<前缀>_MODEL` 换该端点卖的模型 ID。走自定义端点时测试会注明
`[custom base_url: …]`：此时验证的是 **OpenAI 兼容协议路径**，不是工厂默认 URL。端点明确回答
`AccessDenied.Unpurchased`（key 被接受、模型未开通）按 skip 处理 —— 那是账号开通问题不是
provider 的 bug；其余错误（含 401 —— 那意味着 key 根本没上 wire）照常红。

> ⚠️ `ChatRequest.model` 默认是**空串** = 「用 provider 的默认模型」；每个 provider 都把空 model
> 解析到自己的 `default_model`，所以 `deepseek_provider().chat(ChatRequest(messages=...))` 发的就是
> `deepseek-chat`。它曾默认 `"gpt-4o"` —— 那会无声盖掉所有厂商默认，第一家拒绝该模型名的厂商
> （DeepSeek）直接 400，由上面的真机联调测出。

> ⚠️ `ollama_provider()` 的默认模型是 `llama3.1`：本机没装该模型时请求会直接失败，要显式传 `ChatRequest.model`（联调时实测到的第一件事）。`tests/test_llm_ollama_live.mojo` 因此不硬编码模型名，而是依次试探若干常见名、用第一个真正应答的模型 —— 装了什么就测什么，没装则跳过而非失败。

### 便捷函数

`chat_simple(provider, user_message, system_prompt="You are a helpful assistant.", model="")` 与 `chat_simple_stream(...)` 单发文本；`estimate_tokens(text)` / `estimate_request_tokens(messages)` 按 4 字符/token 估算用量。

## 结构化输出

```mojo
from nova.llm import (
    JsonSchema, chat_structured, ChatRequest, Message,
)

# 链式构建 schema（每个 builder 返回新 schema，可左到右组合）
var schema = (
    JsonSchema.object("summary")
    .prop("title", JsonSchema.string().min_length(1))
    .prop("points", JsonSchema.array(JsonSchema.string()))
    .description("Summarize the text")
)

var req = ChatRequest(model="gpt-4o", messages=List[Message](Message.user("Summarize the meeting.")))

# 让模型输出符合 schema 的 JSON，解码为 Mojo struct，非法 JSON 自动自纠正重试
var result = chat_structured[MyStruct](provider, req, schema, max_retries=3)
print(result.value)        # 解码后的 struct（T.from_json_value）
print(result.attempts)     # 1 = 首轮通过，>1 = 自纠触发
```

`chat_structured[T, P](client, request, schema, max_retries=3) -> StructuredResult[T]`：把 *schema* 附加为 `response_format` 调用 `client.chat`，校验输出；不匹配时把 schema 与精确校验错误追加为修正消息重试（最多 `max_retries` 次）。`StructuredResult` 携带 `value`（解码结果）、`response`（原始 `ChatResponse`，供成本/审计）、`attempts`（总调用次数）。跨厂商可用：OpenAI 原生 `response_format`，Anthropic 自动转为强制 `tool_use` 调用，任何 `ChatProvider`（含 `FallbackProvider` / `OpenAICompatProvider`）都支持。`JsonSchema` 提供 `object` / `array` / `string` / `integer` / `number` / `boolean` / `null` / `enum` / `any_of` / `all_of` 构造器与 `prop` / `min_length` / `max_length` / `pattern` / `minimum` / `maximum` / `min_items` / `max_items` / `unique_items` / `description` / `title` 修饰器。

## 成本统计

```mojo
from nova.llm import CostLedger, default_pricing

var ledger = CostLedger()
# record(resp, pricing)：第二个参数是价目表（内置表 default_pricing() 不带参数）
# 返回本次调用的 USD 成本（Float64），不是 CostEntry
var cost = ledger.record(resp, default_pricing())
print(ledger.total_cost(), ledger.call_count())   # 聚合视图都是方法，要带括号
```

`CostLedger.record(resp, pricing)` 依据传入的 `List[ModelPricing]`（内置表 `default_pricing()`，**不带参数**）计算成本，**返回本次调用的 USD 成本**（`Float64`，不是 `CostEntry`）；`total_cost()` / `total_prompt_tokens()` / `total_completion_tokens()` / `call_count()` / `summary()` 提供聚合视图——都是方法，调用要带括号。Provider 每次 `chat` 自动记账，可经 `ledger` 字段读取。

## 回退与本地推理

`FallbackProvider[P0, P1](primary, backup)` 实现多 Provider 回退：主 Provider 抛错时自动切换备用（两者都实现 `ChatProvider` / `Fallbackable`）。

```mojo
from nova.llm import (
    FallbackProvider, OpenAIProvider, AnthropicProvider,
    MaxEngineProvider, ChatRequest, Message,
)

var p0 = OpenAIProvider()
var p1 = AnthropicProvider()
var fb = FallbackProvider[OpenAIProvider, AnthropicProvider](p0, p1)

var req = ChatRequest(model="claude-sonnet-4",
    messages=List[Message](Message.user("hi")), stream=False)
print(fb.chat(req).content)
```

`MaxEngineProvider(model_path, quantization_encoding="float32", task="text_generation")` 提供进程内本地推理：`model_path` 为本地模型目录或 HF id，CPU 起跑用 `"float32"` 权重转换，GPU 可用 `"int4"` / `"float16"`。所有 Provider 共享进程级模型单例。

## 测试

`tests/test_llm_provider.mojo`（OpenAI 路径与 token 统计）、`tests/test_llm_anthropic.mojo`（消息映射）、`tests/test_llm_openai_e2e.mojo`（端到端）、`tests/test_llm_extra.mojo`（成本/回退/结构化）、`tests/test_llm_structured.mojo`（schema 输出），配套的本地 mock 是 `tests/openai_mock_server.py`（OpenAI 兼容路径与端到端）与 `tests/anthropic_mock_server.py`（Anthropic 消息映射）—— 两者都不需要真实凭据或外网访问。
