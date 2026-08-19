"""MAX Engine provider — in-process LLM inference via ``max.pipelines``.

方向二(策略 v1):"AI-Native Web Framework" 的核心差异化 —— 在 Mojo
进程内直接调用 MAX Engine 推理,消除 FastAPI→vLLM 的 IPC 开销。
这里通过 Python interop(与 :mod:`nova.worker` 同模式,同进程、无
IPC)调用 ``max.pipelines`` 高层 API 加载本地模型并生成。

调用链(已在 CPU 上端到端验证)::

    PipelineArgs(model_path=...) → PipelineConfig.from_args()
    → PIPELINE_REGISTRY.retrieve_factory() → factory()
    → pipeline.generate / generate_async

GPU 说明:设备选择由 ``NOVA_LLM_DEVICE`` 环境变量决定(默认
``"cpu"``,会强制 ``CUDA_VISIBLE_DEVICES=""``;设 ``"cuda"`` 即直连
GPU),集成方式不变,仅设备不同。**必须用 shell 环境变量前缀设置
``NOVA_LLM_DEVICE``(启动进程前),不要在 Mojo/Python 代码里
``os.putenv``——``os.putenv`` 只更新 C 层环境,Python 的
``os.environ`` 缓存不随之更新,helper 仍读到默认 ``"cpu"`` 走 CPU
分支**(2026-08-19 实测确认)。本机 GTX TITAN X 驱动 535.309.01 的
``/usr/lib/x86_64-linux-gnu/libcuda.so.1`` 缺少 ``cuFuncGetParamInfo``
符号(MAX 的 ``_core`` 硬依赖,驱动 550+/CUDA 12.1+ 才提供),GPU
分支实测报 ``failed to create device: No supported "gpu" device
available``,因此本机只能走 CPU。注意推理须用 ``mojo build`` 产物
运行,``mojo run`` 的 JIT 环境与 MAX Context 初始化存在 options 冲突。

缓存:Mojo 1.0 无全局可变变量,模型单例缓存在 Python 侧 —— helper
代码首次 exec 时注册为 ``sys.modules["_nova_max_engine_helper"]``,
模型实例与配置 key 存在该模块的模块级变量中,跨调用保留,每进程
恰好一个 pipeline(与 Nova worker 多进程模型天然互补)。首次调用
约 7s(含 JIT 编译),之后复用。

Quick start::

    from nova.llm import MaxEngineProvider, Message, ChatRequest

    var engine = MaxEngineProvider(model_path="/tmp/qwen2.5-0.5b-f32")
    var msgs = List[Message]()
    msgs.append(Message.user("The capital of France is"))
    var resp = engine.chat(ChatRequest(messages=msgs, max_tokens=32))
    print(resp.content)
"""

from std.collections import List, Optional
from std.python import Python, PythonObject

from nova.llm.types import Message, ChatRequest, ChatResponse, StreamChunk
from nova.llm.extra import ChatProvider, Fallbackable
from nova.http.sse import SseChannel, SseEvent


# ══════════════════════════════════════════════════════════════════════════════
# Python helper — max.pipelines 进程内推理(模块级单例缓存)
# ══════════════════════════════════════════════════════════════════════════════


def _py_helper_code() -> String:
    """Return the embedded Python helper source (built lazily per call)."""
    return String(
        """
import os

# 设备选择:默认 CPU(本机驱动 535 缺 cuFuncGetParamInfo,GPU 不可用)。
# 在有完整驱动(CUDA 12.1+)的机器上设 NOVA_LLM_DEVICE=cuda 即走 GPU。
_DEVICE = os.environ.get("NOVA_LLM_DEVICE", "cpu")
if _DEVICE == "cpu":
    os.environ.setdefault("CUDA_VISIBLE_DEVICES", "")

import numpy as np
from max.pipelines import PipelineArgs, PipelineConfig
from max.pipelines.lib.registry import PIPELINE_REGISTRY
from max.pipelines.request import RequestID
from max.pipelines.context import SamplingParams
from max.pipelines.modeling.types.pipeline_variants.text_generation import (
    TextGenerationRequest,
)

# 模块级单例:模型实例每进程一份,配置变化时重建。
_PIPELINE = None
_PIPELINE_KEY = None


def _req(model_name, prompt, max_tokens):
    import uuid
    return TextGenerationRequest(
        request_id=RequestID(uuid.uuid4().hex),
        model_name=model_name,
        prompt=prompt,
        sampling_params=SamplingParams(max_new_tokens=max_tokens),
    )


def build(model_path, quantization_encoding, task):
    global _PIPELINE, _PIPELINE_KEY
    key = (model_path, quantization_encoding, task)
    if _PIPELINE is not None and _PIPELINE_KEY == key:
        return _PIPELINE
    args = PipelineArgs(
        model_path=model_path,
        task=task,
        quantization_encoding=quantization_encoding,
    )
    cfg = PipelineConfig.from_args(args)
    tokenizer, factory = PIPELINE_REGISTRY.retrieve_factory(cfg, task=task)
    _PIPELINE = factory()
    _PIPELINE_KEY = key
    return _PIPELINE


def generate_sync(pipeline, model_name, prompt, max_tokens):
    import asyncio
    out = pipeline.generate([_req(model_name, prompt, max_tokens)])[0]
    text = asyncio.run(
        pipeline.tokenizer.decode(np.asarray(out.tokens, dtype=np.int64))
    )
    return {"text": text, "status": str(out.final_status)}


def generate_stream(pipeline, model_name, prompt, max_tokens):
    import asyncio

    async def _run():
        out = []
        async for step in pipeline.generate_async(
            [_req(model_name, prompt, max_tokens)]
        ):
            for chunk in step:
                text = await pipeline.tokenizer.decode(
                    np.asarray(chunk.tokens, dtype=np.int64)
                )
                out.append(
                    {
                        "text": text,
                        "done": int(chunk.is_done),
                        "status": str(chunk.final_status),
                    }
                )
        return out

    return asyncio.run(_run())
"""
    )


def _get_ns() raises -> PythonObject:
    """Return the helper module, creating and registering it on first use.

    Mojo 无全局可变变量;helper 模块注册进 ``sys.modules`` 后,
    Python 侧模块级状态(模型单例)跨调用保留。
    """
    var ensure = Python.evaluate(
        "lambda code: __import__('sys').modules.get('_nova_max_engine_helper')"
        " or (lambda m: ("
        "exec(code, m.__dict__),"
        "__import__('sys').modules.__setitem__('_nova_max_engine_helper', m),"
        "m)[-1])(__import__('types').ModuleType('_nova_max_engine_helper'))"
    )
    return ensure(PythonObject(_py_helper_code()))


def _helper_attr(ns: PythonObject, name: String) raises -> PythonObject:
    """Fetch a callable from the helper module by attribute (getattr)."""
    var getter = Python.evaluate("lambda m, n: getattr(m, n)")
    return getter(ns, PythonObject(name))


def _get_pipeline(
    model_path: String, encoding: String, task: String
) raises -> PythonObject:
    """Return the process singleton pipeline (built by the Python helper)."""
    var ns = _get_ns()
    var build = _helper_attr(ns, "build")
    return build(model_path, encoding, task)


def _messages_to_prompt(messages: List[Message]) raises -> String:
    """Flatten ``List[Message]`` into a plain prompt for completion models.

    保留 role 前缀以便模型区分系统/用户/助手轮次。
    """
    var out = String(capacity=1024)
    for i in range(len(messages)):
        var m = messages[i].copy()
        var role = m.role
        if role == "":
            role = "user"
        out += role
        out += ": "
        out += m.content
        out += "\n"
    return out


# ══════════════════════════════════════════════════════════════════════════════
# MaxEngineProvider — ChatProvider implementation
# ══════════════════════════════════════════════════════════════════════════════


struct MaxEngineProvider(ChatProvider, Fallbackable, Movable, Copyable):
    """Process-local LLM inference through MAX Engine.

    All provider structs share the per-process model singleton, so the
    struct itself stays trivially copyable and embeddable in
    :class:`FallbackProvider`.

    Args:
        model_path: Local model directory (safetensors + config + tokenizer)
            or Hugging Face id.  For CPU bring-up use a float32 conversion
            of the original bf16 weights.
        quantization_encoding: Weight encoding, ``"float32"`` for CPU,
            ``"int4"``/``"float16"`` etc. for GPU.
        task: Pipeline task, ``"text_generation"`` by default.
    """

    var model_path: String
    var quantization_encoding: String
    var task: String

    def __init__(
        out self,
        model_path: String,
        quantization_encoding: String = "float32",
        task: String = "text_generation",
    ) raises:
        self.model_path = model_path
        self.quantization_encoding = quantization_encoding
        self.task = task

    # ── ChatProvider ─────────────────────────────────────────────────────

    def chat(self, request: ChatRequest) raises -> ChatResponse:
        """Non-streaming chat via ``pipeline.generate``.

        Args:
            request: ``ChatRequest``; ``model`` is passed through as the
                model name, ``messages`` are flattened to a prompt.

        Returns:
            ``ChatResponse`` with the decoded text and a mapped finish
            reason (``"stop"`` / ``"length"``).
        """
        var pipeline = _get_pipeline(
            self.model_path, self.quantization_encoding, self.task
        )
        var prompt = _messages_to_prompt(request.messages)
        var ns = _get_ns()
        var gen = _helper_attr(ns, "generate_sync")
        var res = gen(pipeline, request.model, prompt, request.max_tokens)
        var content = String(res["text"])
        var status = String(res["status"])
        var finish = "stop"
        if status == "MAXIMUM_LENGTH" or status == "MAX_TOKENS":
            finish = "length"
        return ChatResponse(
            content=content, model=request.model, finish_reason=finish
        )

    def chat_stream(self, request: ChatRequest) raises -> List[StreamChunk]:
        """Collect all streamed deltas via ``pipeline.generate_async``.

        Returns:
            ``List[StreamChunk]`` — one chunk per decoded token, with the
            final chunk carrying ``finish_reason="stop"``.
        """
        var pipeline = _get_pipeline(
            self.model_path, self.quantization_encoding, self.task
        )
        var prompt = _messages_to_prompt(request.messages)
        var ns = _get_ns()
        var gen = _helper_attr(ns, "generate_stream")
        var res = gen(pipeline, request.model, prompt, request.max_tokens)
        var chunks = List[StreamChunk]()
        var py_len = Python.evaluate("lambda x: len(x)")
        var n = Int(py=py_len(res))
        for i in range(n):
            var item = res[PythonObject(i)]
            var text = String(item["text"])
            var done = Int(py=item["done"])
            var finish = "stop" if done == 1 else ""
            chunks.append(StreamChunk(content=text, finish_reason=finish))
        return chunks^

    def chat_to_sse(self, request: ChatRequest) raises -> SseChannel:
        """Stream the MAX Engine reply as Nova SSE events.

        Returns an open ``SseChannel`` with content deltas pushed as
        ``SseEvent.message(delta)`` (already closed — no caller
        bookkeeping needed).
        """
        var ch = SseChannel()
        var chunks = self.chat_stream(request)
        for i in range(len(chunks)):
            if chunks[i].content != "":
                ch.push(SseEvent.message(chunks[i].content))
        ch.close()
        return ch^
