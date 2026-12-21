## 2026-12-01, In-app Python (Pyodide) & `variable_inspector` Variables inspector (#1119)

## Problem

Non-CDP `cdp-kernel` targets (`browser`, `bun`, `workerd`, `celld` from `tlockney/cdp-kernel#559`) and the in-app Python (Pyodide) kernel cannot run a full step debugger, so setting `debugger: true` in `kernel_info_reply` would mislead Jupyter clients. Before this change, `canListVariables` only accepted `debugger: true` or `supported_features: ["debugger"]`, blocking read-only variable inspection on both non-CDP `cdp-kernel` targets and Pyodide. In addition, `isFunctionVariable`'s fallback only checked `type === 'function'`, letting `AsyncFunction`, `GeneratorFunction`, `AsyncGeneratorFunction`, `builtin_function_or_method`, and `method` slip past the `ƒ` toggle when a kernel omits `collectionKind`.

## What changed

1. **Capability detection & function filter (`src/lib/variables.ts`)**
   - Updated `canListVariables()` to also accept `supported_features.includes('variable_inspector')`, unlocking non-CDP `cdp-kernel` targets and in-app Pyodide while keeping `debugger: false`.
   - Broadened `isFunctionVariable()`'s fallback (when `collectionKind` is absent) to match `asyncfunction`, `generatorfunction`, `asyncgeneratorfunction`, `builtin_function_or_method`, and `method`, and reused it in `valueTone()` and `variableBadge()` for consistent styling.

2. **Self-contained Python `_ganymede_inspector` (`src/lib/pyodide-inspector.ts`)**
   - Loads `_ganymede_inspector` into `sys.modules['_ganymede_inspector']` via `pyodide.runPython(...)` during worker `initGlobals` without adding names to `IPython.get_ipython().user_ns` or `__main__`.
   - Inspects `user_ns` strictly side-effect-free using `type(v).__mro__`, `object.__getattribute__(v, '__dict__')`, C-level `MemberDescriptorType` slots, `inspect.getattr_static`, and direct `__code__`/`__defaults__`/`__kwdefaults__`/`partial.func` reads (never calling `inspect.signature` or `inspect.iscoroutinefunction`, and never triggering `@property`, custom descriptors, `__getattr__`, `__getattribute__`, `__repr__`, or overridden container dunders).
   - Filters IPython internals (`_`, `__`, `___`, `_1`, `_i*`, `_o*`, `_ih`/`_oh`/`_dh`/`_sh`, `In`, `Out`, `get_ipython`, `exit`, `quit`, `open`, custom dunders, untouched `user_ns_hidden`, and imported `types.ModuleType`).
   - Summarizes and slices `dict` (including non-empty `"''"` display names for `""` keys), `list`, `tuple`, `set`, `frozenset`, `numpy.ndarray`, `pandas.DataFrame`/`Series`, callables, classes, and custom objects with `collectionKind`, `entryKind`, `evaluateName`, a bounded 4-snapshot reference ring, DAP paging (`start`/`count`/`filter`), and server-side `query`/`sortBy`/`sortDir` (capped at `MAX_SCAN = 10,000`).
   - Answers `richInspectVariables` using a strict non-`eval` path resolver (supporting `.attr`, `[idx]`, `["key"]`, `.iloc[idx]`, rejecting accessors/descriptors/dunders/expressions) and `IPython.get_ipython().display_formatter.format`, plus bounded `application/vnd.dataresource+json` synthesis (up to 200 rows × 50 columns) for pandas DataFrames.

3. **Worker & kernel transport (`pyodide-coincident.worker.ts`, `pyodide-comlink.worker.ts`, `pyodide-kernel.ts`)**
   - Attached the inspector hook and out-of-band `{ _ganymedeDebugRequest }` / `{ _ganymedeDebugReply }` Worker message bridge to both `pyodide-coincident.worker.ts` (cross-origin isolated) and a new `pyodide-comlink.worker.ts` (non-isolated), avoiding any collision with `coincident` or `comlink` envelopes and avoiding per-request `PyProxy` allocations by crossing the boundary as JSON strings.
   - Advertised `debugger: false` and `supported_features: ['variable_inspector']` in `GanymedePyodideKernel.kernelInfoRequest()`, and intercepted `debug_request` in `GanymedePyodideKernel.handleMessage()` before `BaseKernel.handleMessage()` (preserving `this._parent`/`this._parentHeader`), emitting `iopub` `status: busy` before and `status: idle` in a `finally` block around `control` `debug_reply`. `@jupyterlab/services`'s `KernelControlFutureHandler.done` requires both `debug_reply` and matching `iopub` `status: idle` to resolve, while `untrackRequestStatuses()` (`src/lib/kernel-status.ts`, `untracked_message_types` includes `'debug_request'`) keeps `debug_request` from changing `kernel.status` or triggering refresh loops in `useVariables`. Works in both browser (`lite.ts`) and Mac/iPad/iPhone (`pyodide-host.ts`).

4. **Tests & docs**
   - Added real-`python3` unit tests (`src/lib/pyodide-inspector.test.ts`), worker shim tests (`pyodide-coincident.worker.test.ts`, `pyodide-comlink.worker.test.ts`), kernel and end-to-end `DefaultKernelConnection` (`createLiteServices` + `untrackRequestStatuses`) and host tests (`pyodide-kernel.test.ts`, `pyodide-host.test.ts`), and capability/filter tests (`variables.test.ts`).
   - Updated `README.md` and `docs/apps.md` with `**Unreleased.**` notes.
