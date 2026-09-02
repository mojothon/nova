# GPU/MAX end-to-end smoke for `MaxEngineProvider` (nova.llm).
#
# NOT part of the default suite (tests/run_tests.sh): it needs a real GPU
# host, a downloaded model, and the MAX runtime env wired up.  Run it as a
# manual gate whenever the GPU path changes:
#
#   # on the GPU host, from the pixi env (all paths must resolve):
#   export CONDA_PREFIX=<pixi env>
#   export MODULAR_HOME=$CONDA_PREFIX/share/max
#   export LD_LIBRARY_PATH=$CONDA_PREFIX/lib
#   export PYTHONHOME=$CONDA_PREFIX
#   export MOJO_PYTHON_LIBRARY=$CONDA_PREFIX/lib/libpython3.14.so.1.0
#   export NOVA_LLM_DEVICE=cuda                    # "cpu" also works
#   export MODULAR_NVPTX_COMPILER_PATH=<system ptxas>  # driver < 580
#   export CUDA_VISIBLE_DEVICES=<free gpu>             # shared hosts
#   mojo build -I src tests/gpu_smoke.mojo -o gpu_smoke \
#     -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lpython3.14
#   ./gpu_smoke
#
# Change MODEL_PATH below for the local model dir and QUANT_ENCODING to
# "float32" for a CPU host.  Verified 2026-09-02 on an A100 (driver 560 +
# ptxas 12.1): output answered "Paris" with finish_reason=stop.
from std.collections import List
from std.os import abort

from nova.llm import MaxEngineProvider, Message, ChatRequest

comptime MODEL_PATH = "/app/lcl/models/qwen2.5-0.5b-instruct"
comptime QUANT_ENCODING = "bfloat16"


def main() raises:
    var engine = MaxEngineProvider(
        model_path=MODEL_PATH,
        quantization_encoding=QUANT_ENCODING,
    )
    var msgs = List[Message]()
    msgs.append(Message.user("The capital of France is"))
    var resp = engine.chat(ChatRequest(messages=msgs, max_tokens=32))
    var content = resp.content
    print("OUTPUT:", content)
    print("FINISH:", resp.finish_reason)
    if content.byte_length() == 0:
        abort("FAIL: empty generation")
    print("PASS: GPU/MAX generation produced text")
