"""Multi-agent parallel orchestration — decompose, fan out, aggregate.

方向一 (Agent protocol stack) 的最后一块: 多智能体编排。 单个
``AgentPipeline`` step 可以做并行 fan-out, 但缺少两个编排层:

- **decompose** — 把一个复合任务拆成若干子任务(LLM planner 或静态规则)
- **aggregate** — 把各子智能体的结果合并成一份汇总(LLM 总结或简单拼接)

``MultiAgentOrchestrator`` 把这三步串成 ``run(task)``:

1. ``decompose(task)`` — 有 planner 时由 planner 产出子任务列表并按子智能体
   映射; 无 planner 时同一任务分发给所有子智能体(多专业视角)。
2. 并行执行 — 每个子智能体 handler 在 ``ThreadPoolExecutor`` 上并发运行。
3. ``aggregate(results)`` — 有 aggregator 时调用它; 否则 dump 成 JSON 对象
   ``{"<name>": "<output>"}``。

子智能体 handler 就是普通的 Python callable ``(input: str) -> str``(与
``AgentPipeline`` / ``Skill.handler`` 同一约定), 因此把 ``Agent.run`` 或
``A2AClient`` 调用包一层即可编排真实 LLM 智能体::

    from nova.agent import MultiAgentOrchestrator, split_task_planner

    var orch = MultiAgentOrchestrator(
        planner=split_task_planner("\\n"),
        max_workers=4,
    )
    orch.register("research", py_research)
    orch.register("write", py_write)
    var final = orch.run("gather facts\\ncompose answer")
    print(orch.decomposed())      # {"research": "gather facts", "write": "compose answer"}
    print(orch.aggregate_json())  # {"research": "...", "write": "..."}

Quick start::

    from nova.agent import MultiAgentOrchestrator

    var orch = MultiAgentOrchestrator()
    orch.register("a", Python.evaluate("lambda s: s.upper()"))
    orch.register("b", Python.evaluate("lambda s: s + '!'"))
    var out = orch.run("hi")
    # out == '{"a":"HI","b":"hi!"}'
"""

from std.collections import Optional
from std.python import Python, PythonObject


# ══════════════════════════════════════════════════════════════════════════════
# Planner / aggregator factories
# ══════════════════════════════════════════════════════════════════════════════


def split_task_planner(delimiter: String = "\n") raises -> PythonObject:
    """Return a planner that splits *task* on *delimiter* into subtasks.

    The returned callable maps ``str -> list[str]`` (blank segments
    dropped).  Coupled with ``MultiAgentOrchestrator.run``, subtask *i*
    is routed to sub-agent *i* (truncated at the shorter side).
    """
    # Closure factory: `(lambda d: (lambda t: ...))(d)` — plain
    # `functools.partial(inner, d)` would bind *d* to the first
    # positional parameter (`t`), corrupting the call signature.
    return Python.evaluate(
        "lambda d: (lambda t: [p for p in t.split(d) if p.strip()])"
    )(PythonObject(delimiter))


def text_concat_aggregator(sep: String = "\n") raises -> PythonObject:
    """Return an aggregator that joins ``name: output`` lines with *sep*."""
    return Python.evaluate(
        "lambda s: (lambda r: s.join(k + ': ' + v for k, v in r.items()))"
    )(PythonObject(sep))


# ══════════════════════════════════════════════════════════════════════════════
# Parallel executor
# ══════════════════════════════════════════════════════════════════════════════


def _execute_plan(subagents: PythonObject, plan: PythonObject, max_workers: Int) raises -> PythonObject:
    """Run ``{name: input}`` concurrently; return ``{name: output}``.

    One worker per plan entry (or *max_workers* when > 0).  A raising
    handler propagates through ``future.result()``, aborting the group.
    """
    var code = String(
        "def _go(subagents, plan, max_workers):\n"
        "    from concurrent.futures import ThreadPoolExecutor\n"
        "    if not plan:\n"
        "        return {}\n"
        "    mw = max_workers if (not (max_workers is None) and max_workers > 0) else len(plan)\n"
        "    ex = ThreadPoolExecutor(max_workers=mw)\n"
        "    futs = {n: ex.submit(subagents[n], inp) for n, inp in plan.items()}\n"
        "    try:\n"
        "        return {n: f.result() for n, f in futs.items()}\n"
        "    finally:\n"
        "        ex.shutdown(wait=True)\n"
    )
    var ns = Python.dict()
    _ = Python.evaluate("lambda ns, c: exec(c, ns)")(ns, PythonObject(code))
    return Python.evaluate("lambda ns: ns['_go']")(ns)(subagents, plan, PythonObject(max_workers))


def _aggregate_json(results: PythonObject) raises -> String:
    """Default aggregator: compact JSON object ``{name: output}``."""
    var json_mod = Python.import_module("json")
    return String(
        Python.evaluate(
            "lambda j, r: j.dumps(r, ensure_ascii=False, separators=(',', ':'))"
        )(json_mod, results)
    )


def _is_none(v: PythonObject) raises -> Bool:
    return Int(py=Python.int(Python.evaluate("lambda o: int(o is None)")(v))) != 0


# ══════════════════════════════════════════════════════════════════════════════
# Orchestrator
# ══════════════════════════════════════════════════════════════════════════════


struct MultiAgentOrchestrator(Movable):
    """Task decomposition -> parallel execution -> aggregation.

    Args:
        _subagents: Python dict ``name -> handler`` (callable ``(str) -> str``).
        _descriptions: Python dict ``name -> description`` (metadata only).
        _planner: Optional callable ``(task: str) -> list[str]``.  ``None``
            fans the same task out to every sub-agent.
        _aggregator: Optional callable ``(results: dict) -> str``.  ``None``
            uses compact JSON.
        _max_workers: ThreadPoolExecutor worker cap (``0`` = one per entry).
        _last_plan: Most recent ``{name: input}`` (queryable via
            :func:`decomposed`).
        _last_results: Most recent ``{name: output}`` (queryable via
            :func:`sub_results`).
    """

    var _subagents: PythonObject
    var _descriptions: PythonObject
    var _planner: PythonObject
    var _aggregator: PythonObject
    var _max_workers: Int
    var _last_plan: PythonObject
    var _last_results: PythonObject

    def __init__(
        out self,
        planner: Optional[PythonObject] = None,
        aggregator: Optional[PythonObject] = None,
        max_workers: Int = 0,
    ) raises:
        self._subagents = Python.dict()
        self._descriptions = Python.dict()
        if planner:
            self._planner = planner.value().copy()
        else:
            self._planner = PythonObject(None)
        if aggregator:
            self._aggregator = aggregator.value().copy()
        else:
            self._aggregator = PythonObject(None)
        self._max_workers = max_workers
        self._last_plan = Python.dict()
        self._last_results = Python.dict()

    # ── registration ────────────────────────────────────────────────────────

    def register(
        mut self,
        name: String,
        handler: PythonObject,
        description: String = "",
    ) raises:
        """Register a sub-agent handler under *name*.

        Args:
            name: Unique sub-agent name.
            handler: Python callable ``(input: str) -> str`` — e.g. a
                wrapper around ``Agent.run``, an MCP tool call, or any
                pure function.
            description: Optional human-readable role of this sub-agent.
        """
        _ = self._subagents.__setitem__(PythonObject(name), value=handler)
        _ = self._descriptions.__setitem__(PythonObject(name), value=PythonObject(description))

    def subagent_count(mut self) raises -> Int:
        """Return the number of registered sub-agents."""
        var n = Python.evaluate("lambda d: int(len(d))")(self._subagents)
        return Int(py=n)

    def subagent_names(mut self) raises -> PythonObject:
        """Return a Python list of sub-agent names in registration order."""
        return Python.evaluate("lambda d: list(d.keys())")(self._subagents)

    def to_python(mut self) raises -> PythonObject:
        """Return ``{name: {handler, description}}`` (keep-alive for stores)."""
        return Python.evaluate(
            "lambda s, d: {n: {'handler': h, 'description': d.get(n, '')} "
            "for n, h in s.items()}"
        )(self._subagents, self._descriptions)

    # ── orchestration ───────────────────────────────────────────────────────

    def decompose(mut self, task: String) raises -> PythonObject:
        """Split *task* into ``{sub-agent name: sub-input}``.

        With a planner: the planner's segment *i* goes to sub-agent *i*
        (truncated at the shorter side).  Without one: every sub-agent
        receives the whole *task*.
        """
        if not _is_none(self._planner):
            var parts = self._planner(PythonObject(task))
            var names = self.subagent_names()
            var n = Int(
                py=Python.int(
                    Python.evaluate("lambda a, b: int(min(len(a), len(b)))")(parts, names)
                )
            )
            var plan = Python.dict()
            for i in range(n):
                var name = String(Python.evaluate("lambda l, i: l[i]")(names, PythonObject(i)))
                var inp = String(Python.evaluate("lambda l, i: l[i]")(parts, PythonObject(i)))
                _ = plan.__setitem__(PythonObject(name), value=PythonObject(inp))
            self._last_plan = plan
            return plan
        return self._fan_out(task)

    def _fan_out(mut self, task: String) raises -> PythonObject:
        var plan = Python.dict()
        var names = self.subagent_names()
        for i in range(len(names)):
            var name = String(Python.evaluate("lambda l, i: l[i]")(names, PythonObject(i)))
            _ = plan.__setitem__(PythonObject(name), value=PythonObject(task))
        self._last_plan = plan
        return plan

    def run(mut self, task: String) raises -> String:
        """Full pipeline: decompose -> parallel execute -> aggregate.

        Args:
            task: The composite task to split (or the single task fanned
                out to every sub-agent when no planner is configured).

        Returns:
            The aggregated summary string (compact JSON by default).
        """
        var plan = self.decompose(task)
        var results = _execute_plan(self._subagents, plan, self._max_workers)
        self._last_results = results
        return self.aggregate(results)

    def run_map(mut self, task: String) raises -> String:
        """Fan the same *task* out to every sub-agent, then aggregate.

        Skips the planner; equivalent to ``run`` on an orchestrator with
        no planner configured.
        """
        var plan = self._fan_out(task)
        var results = _execute_plan(self._subagents, plan, self._max_workers)
        self._last_results = results
        return self.aggregate(results)

    def aggregate(mut self, results: PythonObject) raises -> String:
        """Combine ``{name: output}`` into the final summary string."""
        if not _is_none(self._aggregator):
            return String(self._aggregator(results))
        return _aggregate_json(results)

    # ── inspection ──────────────────────────────────────────────────────────

    def decomposed(mut self) raises -> PythonObject:
        """Return the most recent ``{name: sub-input}`` plan (copy)."""
        return Python.evaluate("lambda d: dict(d)")(self._last_plan)

    def sub_results(mut self) raises -> PythonObject:
        """Return the most recent ``{name: output}`` results (copy)."""
        return Python.evaluate("lambda d: dict(d)")(self._last_results)
