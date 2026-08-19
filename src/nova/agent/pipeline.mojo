"""Agent pipeline orchestration — declarative multi-step agent workflows.

Builds on the single-agent ``Agent`` engine: a pipeline is an ordered
list of named steps, each backed by a Python callable
``(input: str) -> str``.  Steps run in registration order and the
output of step *i* becomes the input of step *i+1* (data-flow
composition).  A step may be a *parallel group*: a dict of named
handlers that all receive the same input, run concurrently on Python's
``ThreadPoolExecutor``, and produce a JSON object ``{"<name>":
"<output>"}`` as the step result.

This gives the framework a minimal multi-agent orchestration layer:

- wrap any single agent run (``Agent.run``) or A2A task in a Python
  callable and compose them sequentially, or
- fan a sub-task out to several peers concurrently and aggregate.

The handlers are plain Python callables (the same convention as the
approval resolver and ``Skill.handler``), so wiring is trivial::

    from nova.agent import AgentPipeline

    var pipe = AgentPipeline()
    pipe.add_step("clean", py_strip)              # sequential
    pipe.add_parallel("fans", py_fans)            # parallel group
    var out = pipe.run("  Hello world  ")
    print(pipe.output("clean"))                   # "Hello world"
    print(out)                                    # {"a": "...", "b": "..."}

Quick start::

    from nova.agent import AgentPipeline

    var pipe = AgentPipeline()
    pipe.add_step("lower", Python.evaluate("lambda s: s.lower()"))
    var out = pipe.run("HELLO")
"""

from std.python import Python, PythonObject


# ══════════════════════════════════════════════════════════════════════════════
# Step model
# ══════════════════════════════════════════════════════════════════════════════


struct AgentPipeline(Movable):
    """Declarative multi-step agent workflow.

    Steps are registered with :func:`add_step` (sequential) or
    :func:`add_parallel` (concurrent group).  ``run`` walks the steps
    in order, feeding each step the previous step's output, and records
    every step's output under its name (queryable with ``output``).

    Args:
        _steps: Python list of step dicts
            ``{"name", "mode", "handler" | "handlers", "description"}``.
        _outputs: Python dict mapping step name to its recorded output.
    """

    var _steps: PythonObject  # list of step dicts
    var _outputs: PythonObject  # dict name -> output

    def __init__(out self) raises:
        self._steps = Python.list()
        self._outputs = Python.dict()

    # ── registration ────────────────────────────────────────────────────────

    def add_step(
        mut self,
        name: String,
        handler: PythonObject,
        description: String = "",
    ) raises:
        """Append a sequential step backed by *handler*.

        Args:
            name: Unique step name (used by ``output``).
            handler: Python callable ``(input: str) -> str``.
            description: Optional human-readable step purpose.
        """
        self._append(name, "seq", handler, PythonObject(None), description)

    def add_parallel(
        mut self,
        name: String,
        handlers: PythonObject,
        description: String = "",
    ) raises:
        """Append a parallel group backed by *handlers*.

        Args:
            name: Unique step name (used by ``output``).
            handlers: Python dict ``{"<sub-name>": callable}``.  Every
                callable receives the same input concurrently; the step
                output is a JSON object ``{"<sub-name>": "<output>"}``.
            description: Optional human-readable step purpose.
        """
        self._append(name, "parallel", PythonObject(None), handlers, description)

    def _append(
        mut self,
        name: String,
        mode: String,
        handler: PythonObject,
        handlers: PythonObject,
        description: String,
    ) raises:
        var step = Python.dict()
        _ = step.__setitem__("name", value=PythonObject(name))
        _ = step.__setitem__("mode", value=PythonObject(mode))
        if not Python.int(Python.evaluate("lambda h: int(h is None)")(handler)) == 1:
            _ = step.__setitem__("handler", value=handler)
        if not Python.int(Python.evaluate("lambda h: int(h is None)")(handlers)) == 1:
            _ = step.__setitem__("handlers", value=handlers)
        _ = step.__setitem__("description", value=PythonObject(description))
        _ = self._steps.append(step)

    # ── execution ───────────────────────────────────────────────────────────

    def run(mut self, input: String) raises -> String:
        """Execute all steps in order and return the final output.

        Args:
            input: Initial input to the first step.

        Returns:
            The output of the last step (or *input* for an empty
            pipeline).

        Raises:
            Error: If any handler raises, or a parallel handler fails.
        """
        var current = input
        for i in range(len(self._steps)):
            var step = self._steps[i]
            var mode = String(Python.evaluate("lambda s: s['mode']")(step))
            var name = String(Python.evaluate("lambda s: s['name']")(step))
            if mode == "seq":
                var handler = Python.evaluate("lambda s: s['handler']")(step)
                var out = handler(PythonObject(current))
                current = String(out)
            else:
                var handlers = Python.evaluate("lambda s: s['handlers']")(step)
                var agg = _run_parallel(handlers, current)
                current = String(agg)
            _ = self._outputs.__setitem__(PythonObject(name), value=PythonObject(current))
        return current

    # ── inspection ──────────────────────────────────────────────────────────

    def output(mut self, name: String) raises -> String:
        """Return the recorded output of step *name* ("" if unknown)."""
        var v = Python.evaluate("lambda d, k: d.get(k, '')")(
            self._outputs, PythonObject(name)
        )
        return String(v)

    def step_count(mut self) raises -> Int:
        """Return the number of registered steps."""
        var n = Python.evaluate("lambda l: int(len(l))")(self._steps)
        return Int(py=n)

    def names(mut self) raises -> PythonObject:
        """Return a Python list of step names in registration order."""
        return Python.evaluate("lambda l: [s['name'] for s in l]")(self._steps)

    def to_python(self) raises -> PythonObject:
        """Return the registered step definitions as a Python object.

        The returned structure is the exact ``list[dict]`` backing
        ``run`` (each dict holds ``mode``, ``name``, ``handler`` or
        ``handlers``, and ``description``).  It is safe to hand to
        ``register_pipeline`` for HTTP-driven background runs, which
        need the callables to stay alive in the shared store.
        """
        return self._steps


# ══════════════════════════════════════════════════════════════════════════════
# Parallel executor
# ══════════════════════════════════════════════════════════════════════════════


def _run_parallel(handlers: PythonObject, input: String) raises -> PythonObject:
    """Run a dict of handlers concurrently; return ``{name: output}``.

    Uses Python's ``ThreadPoolExecutor`` with one worker per handler so
    independent peers/tasks progress in parallel; the executor is
    shut down (waiting for completion) before the aggregated dict is
    returned.  A raising handler propagates its exception (re-raised by
    ``result()`` inside the executor context).
    """
    var cf = Python.import_module("concurrent.futures")
    var json_mod = Python.import_module("json")
    var exec_fn = Python.evaluate(
        "lambda d, inp, cf, j: (lambda ex: ("
        "j.dumps(dict(zip(d.keys(), list(ex.map(lambda h: h(inp), d.values())))),"
        "ensure_ascii=False, separators=(',', ':')),"
        "ex.shutdown(wait=True))[0])"
        "(cf.ThreadPoolExecutor(max_workers=len(d)))"
    )
    return exec_fn(handlers, PythonObject(input), cf, json_mod)
