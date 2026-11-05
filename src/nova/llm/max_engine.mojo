"""MAX Engine provider — in-process LLM inference via ``max.pipelines``.

The core differentiator of the "AI-native web framework": MAX Engine
inference runs inside the Mojo process itself, eliminating the
FastAPI→vLLM IPC hop.  Via Python interop (same pattern as
:mod:`nova.worker`: same process, no IPC) it calls the
``max.pipelines`` high-level API to load a local model and generate.

Call chain (verified end-to-end on CPU and GPU)::

    PipelineArgs(model_path=...) → PipelineConfig.from_args()
    → PIPELINE_REGISTRY.retrieve_factory() → factory()
    → pipeline.generate / generate_async

GPU: device selection is driven by the ``NOVA_LLM_DEVICE`` env var
(default ``"cpu"``, which forces ``CUDA_VISIBLE_DEVICES=""``; set
``"cuda"`` to attach the GPU — integration is otherwise unchanged).
Verified end-to-end on an NVIDIA A100 host (2026-09-02): Qwen2.5-0.5B
with ``quantization_encoding="bfloat16"`` generates correct text under
``NOVA_LLM_DEVICE=cuda``.  The encoding matters: ``"float16"`` is
rejected by the MAX engine ("quantization_encoding of 'float16' not
supported by MAX engine") and ``"int4"/"int8"/"bw4"/"fp8"`` fail
PipelineArgs validation on max 26.5 — ``"bfloat16"`` (the original
weight dtype) is the working GPU path.
The var must be set as a shell environment prefix before launching the
process; do not ``os.putenv`` from Mojo/Python code — ``os.putenv``
only updates the C-layer environment, Python's ``os.environ`` cache is
not refreshed, so the helper still reads the default ``"cpu"`` and
takes the CPU branch.  Embedded-python + MAX runtime needs the pixi env
wired up: ``CONDA_PREFIX``, ``MODULAR_HOME=<env>/share/max``,
``LD_LIBRARY_PATH=<env>/lib``, ``PYTHONHOME=<env>`` and
``MOJO_PYTHON_LIBRARY=<env>/lib/libpython3.14.so.1.0``.  On NVIDIA
drivers older than 580 set ``MODULAR_NVPTX_COMPILER_PATH`` to a system
``ptxas`` (e.g. CUDA 12.1's), and on shared hosts pick a free GPU with
``CUDA_VISIBLE_DEVICES``.  (Dev machines without driver 550+ have no
``cuFuncGetParamInfo`` symbol in libcuda and report ``failed to create
device: No supported "gpu" device available`` — CPU remains the only
option there.)  Inference must run from a ``mojo build`` artifact;
``mojo run``'s JIT environment conflicts with MAX Context
initialization options.

Caching: Mojo 1.0 has no module-level mutable globals, so the model
singleton lives on the Python side — the helper registers itself as
``sys.modules["_nova_max_engine_helper"]`` on first exec, keeping the
model instance and its config key in that module's globals across
calls, exactly one pipeline per process (complementing Nova's
multi-process worker model).  First call takes ~7s (JIT compile
included), later calls reuse it.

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
# Python helper — in-process max.pipelines inference (module-level singleton cache)
# ══════════════════════════════════════════════════════════════════════════════


def _py_helper_code() -> String:
    """Return the embedded Python helper source (built lazily per call)."""
    return String(
        """
import os

# Device selection: default CPU (this machine's driver 535 lacks
# cuFuncGetParamInfo, so GPU is unavailable).  On a host with a full
# driver (CUDA 12.1+) set NOVA_LLM_DEVICE=cuda to use the GPU.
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

# Module-level singleton: one model instance per process, rebuilt when the config key changes.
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

    Mojo has no module-level mutable globals; once the helper module is
    registered in ``sys.modules``, Python-side module state (the model
    singleton) survives across calls.
    """
    # ``modules.get(name) or <build-and-register it>``: a module object is
    # always truthy, so the short-circuit is just a None check.
    var sys = Python.import_module("sys")
    var b = Python.import_module("builtins")
    var name = PythonObject("_nova_max_engine_helper")
    var existing = sys.modules.get(name)
    var is_none = b.id(existing) == b.id(Python.none())
    if Int(py=Python.int(is_none)) == 0:
        return existing
    var mod = Python.import_module("types").ModuleType(name)
    _ = b.exec(PythonObject(_py_helper_code()), mod.__dict__)
    _ = sys.modules.__setitem__(name, value=mod)
    return mod


def _helper_attr(ns: PythonObject, name: String) raises -> PythonObject:
    """Fetch a callable from the helper module by attribute (getattr)."""
    return Python.import_module("builtins").getattr(ns, PythonObject(name))


def _get_pipeline(
    model_path: String, encoding: String, task: String
) raises -> PythonObject:
    """Return the process singleton pipeline (built by the Python helper)."""
    var ns = _get_ns()
    var build = _helper_attr(ns, "build")
    return build(model_path, encoding, task)


def _messages_to_prompt(messages: List[Message]) raises -> String:
    """Flatten ``List[Message]`` into a plain prompt for completion models.

    Keeps the role prefix so the model can distinguish
    system/user/assistant turns.
    """
    var out = String(capacity_bytes=1024)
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
        quantization_encoding: Weight encoding, ``"float32"`` for CPU; on
            GPU use ``"bfloat16"`` (the original weight dtype — ``"float16"``
            is rejected by MAX Engine and the int/fp8 encodings fail
            PipelineArgs validation on max 26.5, verified 2026-09-02).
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
        var n = Int(py=Python.int(res.__len__()))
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
