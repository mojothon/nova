"""Multi-agent parallel orchestration — decompose, fan out, aggregate.

The final piece of the agent stack: multi-agent orchestration.  A
single ``AgentPipeline`` step can fan out in parallel, but two
orchestration layers are missing:

- **decompose** — split a composite task into subtasks (LLM planner or static rules)
- **aggregate** — merge each sub-agent's result into one summary (LLM summarizer or simple concatenation)

``MultiAgentOrchestrator`` chains these three steps into ``run(task)``:

1. ``decompose(task)`` — with a planner, produces the subtask list and maps
   them to sub-agents; without one, distributes the same task to every
   sub-agent (multi-perspective).
2. Parallel execution — every sub-agent handler runs concurrently on a
   ``ThreadPoolExecutor``.
3. ``aggregate(results)`` — calls the aggregator when one is set; otherwise
   dumps a JSON object ``{"<name>": "<output>"}``.

Sub-agent handlers are plain Python callables ``(input: str) -> str`` (the
same convention as ``AgentPipeline`` / ``Skill.handler``), so wrapping
``Agent.run`` or an ``A2AClient`` call yields a real LLM agent::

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


def _plan_ns() raises -> PythonObject:
    """The namespace holding the compiled ``_go`` executor.

    Compiled **once** and cached on ``sys._nova_multi_plan_ns``.  This is a
    whole function definition, not a one-line lambda, so re-exec'ing it on
    every orchestration run costs far more than the calls it replaces;
    caching is the fix, not deleting it.  Same shape as ``sys._nova_health``
    and ``sqlite_ffi``'s ``_PyHelpers``.
    """
    var sys = Python.import_module("sys")
    var b = Python.import_module("builtins")
    if Int(py=Python.int(b.hasattr(sys, "_nova_multi_plan_ns"))) != 0:
        return sys.__getattribute__("_nova_multi_plan_ns")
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
    _ = b.exec(PythonObject(code), ns)
    _ = sys.__setattr__("_nova_multi_plan_ns", ns)
    return ns


def _execute_plan(subagents: PythonObject, plan: PythonObject, max_workers: Int) raises -> PythonObject:
    """Run ``{name: input}`` concurrently; return ``{name: output}``.

    One worker per plan entry (or *max_workers* when > 0).  A raising
    handler propagates through ``future.result()``, aborting the group.
    """
    return _plan_ns().__getitem__(PythonObject("_go"))(
        subagents, plan, PythonObject(max_workers)
    )


def _aggregate_json(results: PythonObject) raises -> String:
    """Default aggregator: compact JSON object ``{name: output}``."""
    var json_mod = Python.import_module("json")
    var b = Python.import_module("builtins")
    var seps = Python.list()
    _ = seps.append(PythonObject(","))
    _ = seps.append(PythonObject(":"))
    return String(
        json_mod.dumps(results, ensure_ascii=False, separators=b.tuple(seps))
    )


def _is_none(v: PythonObject) raises -> Bool:
    # ``None`` is a singleton: ``id()`` equality, no compile — see the same
    # helper in http_state.mojo for why that matters on this path.
    var b = Python.import_module("builtins")
    return Int(py=Python.int(b.id(v))) == Int(
        py=Python.int(b.id(PythonObject(None)))
    )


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
        return Int(py=Python.int(self._subagents.__len__()))

    def subagent_names(mut self) raises -> PythonObject:
        """Return a Python list of sub-agent names in registration order."""
        var b = Python.import_module("builtins")
        return b.list(self._subagents.keys())

    def to_python(mut self) raises -> PythonObject:
        """Return ``{name: {handler, description}}`` (keep-alive for stores)."""
        var b = Python.import_module("builtins")
        var names = b.list(self._subagents.keys())
        var out = Python.dict()
        for i in range(len(names)):
            var n = names[i]
            var entry = Python.dict()
            _ = entry.__setitem__(
                PythonObject("handler"), value=self._subagents[n]
            )
            _ = entry.__setitem__(
                PythonObject("description"),
                value=self._descriptions.get(n, PythonObject("")),
            )
            _ = out.__setitem__(n, value=entry)
        return out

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
            var bmin = Python.import_module("builtins")
            var n = Int(
                py=Python.int(
                    bmin.min(parts.__len__(), names.__len__())
                )
            )
            var plan = Python.dict()
            for i in range(n):
                var name = String(names.__getitem__(PythonObject(i)))
                var inp = String(parts.__getitem__(PythonObject(i)))
                _ = plan.__setitem__(PythonObject(name), value=PythonObject(inp))
            self._last_plan = plan
            return plan
        return self._fan_out(task)

    def _fan_out(mut self, task: String) raises -> PythonObject:
        var plan = Python.dict()
        var names = self.subagent_names()
        for i in range(len(names)):
            var name = String(names.__getitem__(PythonObject(i)))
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
        return Python.import_module("builtins").dict(self._last_plan)

    def sub_results(mut self) raises -> PythonObject:
        """Return the most recent ``{name: output}`` results (copy)."""
        return Python.import_module("builtins").dict(self._last_results)
