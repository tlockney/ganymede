/**
 * In-app Python (Pyodide) variable inspector (#1119).
 *
 * Installs a self-contained `_ganymede_inspector` Python module into
 * `sys.modules` (never polluting `IPython.get_ipython().user_ns` or `__main__`)
 * and handles lightweight Worker `postMessage` debug requests independently of
 * both `coincident` and `comlink`, so variable inspection works identically
 * whether the page is cross-origin isolated or not, and in both browser and
 * Apple app (`pyodide-host.ts`) modes.
 */

export const PYODIDE_DEBUG_REQUEST_KEY = '_ganymedeDebugRequest';
export const PYODIDE_DEBUG_REPLY_KEY = '_ganymedeDebugReply';

export interface PyodideDebugRequest {
  id: number;
  command: string;
  arguments: Record<string, unknown>;
}

export interface PyodideDebugReply {
  id: number;
  success: boolean;
  body?: Record<string, unknown>;
  message?: string;
}

export interface PyodideDebugRequestEnvelope {
  [PYODIDE_DEBUG_REQUEST_KEY]: PyodideDebugRequest;
}

export interface PyodideDebugReplyEnvelope {
  [PYODIDE_DEBUG_REPLY_KEY]: PyodideDebugReply;
}

/** Static DAP `debugInfo` body advertised by the in-app Pyodide kernel. */
export const PYODIDE_DEBUG_INFO = {
  isStarted: false,
  hashMethod: 'Murmur2',
  hashSeed: '',
  tmpFilePrefix: '',
  tmpFileSuffix: '',
  breakpoints: [] as unknown[],
  stoppedThreads: [] as unknown[],
  richRendering: true,
  exceptionPaths: [] as unknown[],
  supportsVariablePaging: true,
  supportsVariableFilter: true,
  supportsVariableSort: true,
  supportsPureEvaluate: false,
} as const;

/**
 * Self-contained Python source loaded into `sys.modules['_ganymede_inspector']`.
 *
 * Design invariants:
 * - Never touches `user_ns` (no names injected, no keys mutated).
 * - Never invokes `@property`, custom descriptors, `__getattr__`, `__getattribute__`,
 *   `__repr__`, `__len__`, `__iter__`, or `__getitem__` on user objects during
 *   `inspectVariables`, `variables`, or `richInspectVariables` path resolution.
 * - Maintains a bounded 4-snapshot reference ring so open variable modals survive
 *   sidebar refreshes without `supportsPureEvaluate`.
 * - Supports DAP paging (`start`/`count`/`filter`), kernel-side `query`/`sortBy`/`sortDir`,
 *   and `richInspectVariables` (with `IPython.get_ipython().display_formatter.format`
 *   plus bounded `application/vnd.dataresource+json` synthesis for pandas DataFrames).
 */
export const PYODIDE_INSPECTOR_PYTHON = String.raw`
import ast
import base64
import datetime
import functools
import inspect
import itertools
import json
import math
import re
import sys
import types

MAX_SNAPSHOTS = 4
DEFAULT_PAGE_SIZE = 100
MAX_PAGE_SIZE = 1000
MAX_SCAN = 10000
MAX_PREVIEW_LEN = 120
MAX_PREVIEW_ITEMS = 4
MAX_DF_ROWS = 200
MAX_DF_COLS = 50
MAX_JSON_BYTES = 100000

_INTERNAL_NAMES = frozenset({
    "_", "__", "___", "_ih", "_oh", "_dh", "_sh",
    "In", "Out", "get_ipython", "exit", "quit", "open",
    "__name__", "__doc__", "__package__", "__loader__",
    "__spec__", "__builtins__", "__builtin__", "__file__",
    "__cached__", "__IPYTHON__",
})
_INTERNAL_RE = re.compile(r"^_(?:i\d*|i{2,3}|o\d*|o{2,3}|\d+)$")
_NAT_RE = re.compile(r"(\d+)")

_snapshots = []  # list[dict[int, tuple[object, str | None, str]]]
_next_ref_id = 1


_FUNC_TYPES = (
    types.FunctionType,
    types.BuiltinFunctionType,
    types.MethodType,
    types.BuiltinMethodType,
    types.MethodDescriptorType,
    types.WrapperDescriptorType,
    functools.partial,
)


def _is_internal_name(name, val, hidden):
    if not isinstance(name, str) or not name:
        return True
    if name in _INTERNAL_NAMES:
        return True
    if name.startswith("__") and name.endswith("__"):
        return True
    if _INTERNAL_RE.match(name):
        return True
    if types.ModuleType in type(val).__mro__:
        return True
    if isinstance(hidden, dict):
        try:
            if dict.__contains__(hidden, name) and dict.__getitem__(hidden, name) is val:
                return True
        except Exception:
            pass
    return False


def _get_ipython_shell():
    ip_mod = sys.modules.get("IPython")
    if ip_mod is None:
        return None
    getter = getattr(ip_mod, "get_ipython", None)
    if not callable(getter):
        return None
    try:
        return getter()
    except Exception:
        return None


def _numpy_types():
    np = sys.modules.get("numpy")
    if np is None:
        return None, None
    nd = getattr(np, "ndarray", None)
    gen = getattr(np, "generic", None)
    return (
        nd if isinstance(nd, type) else None,
        gen if isinstance(gen, type) else None,
    )


def _pandas_types():
    pd = sys.modules.get("pandas")
    if pd is None:
        return None, None, None
    df = getattr(pd, "DataFrame", None)
    ser = getattr(pd, "Series", None)
    return (
        pd,
        df if isinstance(df, type) else None,
        ser if isinstance(ser, type) else None,
    )


def _in_mro(val, cls):
    if cls is None:
        return False
    return cls in type(val).__mro__


def _is_type_obj(val):
    return type in type(val).__mro__


def _is_function(val):
    mro = type(val).__mro__
    for ft in _FUNC_TYPES:
        if ft in mro:
            return True
    return False


def _safe_int_str(val):
    try:
        return str(val)
    except ValueError:
        return f"<int (~{val.bit_length()} bits)>"


def _truncate(text, limit=MAX_PREVIEW_LEN):
    if len(text) <= limit:
        return text
    return text[: limit - 1] + "\u2026"


def _safe_str_repr(val, max_chars=80):
    if len(val) > max_chars:
        r = repr(val[:max_chars])
        if len(r) >= 2 and r[0] in ("'", '"') and r[-1] == r[0]:
            return r[:-1] + "\u2026" + r[-1]
        return r + "\u2026"
    return repr(val)


def _safe_bytes_repr(val, max_bytes=32):
    n = len(val)
    if n > max_bytes:
        head = repr(bytes(val[:max_bytes]))
        return f"{head[:-1]}\u2026' ({n:,} bytes)"
    return repr(val)


def _short_scalar(val, depth=0):
    t = type(val)
    if val is None:
        return "None"
    if t is bool:
        return "True" if val else "False"
    if t is int:
        return _safe_int_str(val)
    if t is float:
        if math.isnan(val):
            return "nan"
        if math.isinf(val):
            return "inf" if val > 0 else "-inf"
        return repr(val)
    if t is complex:
        return repr(val)
    if t is str:
        return _safe_str_repr(val, 40 if depth > 0 else 80)
    if t is bytes or t is bytearray:
        return _safe_bytes_repr(val, 16 if depth > 0 else 32)
    if t is datetime.datetime or t is datetime.date:
        return val.isoformat()
    if t is re.Pattern:
        return f"re.compile({_safe_str_repr(val.pattern, 40)})"
    if t is range:
        return repr(val)
    np_nd, np_gen = _numpy_types()
    if _in_mro(val, np_gen):
        try:
            return _short_scalar(val.item(), depth)
        except Exception:
            return f"<{t.__name__}>"
    if _is_function(val):
        return _format_function(val, include_sig=(depth == 0))
    if _in_mro(val, dict):
        return f"{{{dict.__len__(val):,}}}" if depth > 0 else _preview_dict(val)
    if _in_mro(val, list):
        return f"[{list.__len__(val):,}]" if depth > 0 else _preview_seq(val, "[", "]", list.__len__, list.__getitem__)
    if _in_mro(val, tuple):
        return f"({tuple.__len__(val):,})" if depth > 0 else _preview_seq(val, "(", ")", tuple.__len__, tuple.__getitem__)
    if _in_mro(val, set):
        return f"set({set.__len__(val):,})" if depth > 0 else _preview_set(val, set.__len__, set.__iter__, "set()")
    if _in_mro(val, frozenset):
        return f"frozenset({frozenset.__len__(val):,})" if depth > 0 else _preview_set(val, frozenset.__len__, frozenset.__iter__, "frozenset()")
    if _in_mro(val, np_nd):
        return f"ndarray(shape={val.shape}, dtype={val.dtype})"
    _, pd_df, pd_ser = _pandas_types()
    if _in_mro(val, pd_df):
        nrows, ncols = val.shape
        return f"{nrows:,} \u00d7 {ncols:,}"
    if _in_mro(val, pd_ser):
        return f"Series({len(val):,}, dtype={val.dtype})"
    return f"<{t.__name__}>"


_CO_COROUTINE = 0x80
_CO_ASYNC_GENERATOR = 0x200
_CO_VARARGS = 0x04
_CO_VARKEYWORDS = 0x08


def _function_meta(val):
    """Extract (name, fn_obj, is_bound_method, is_partial) without invoking user descriptors."""
    t = type(val)
    if t is functools.partial:
        inner = val.func
        inner_name, inner_fn, inner_bound, _ = _function_meta(inner)
        return (f"partial({inner_name})", inner_fn, inner_bound, True)
    if t is types.FunctionType:
        try:
            name = object.__getattribute__(val, "__name__")
        except Exception:
            name = "function"
        return (name if type(name) is str and name else "function", val, False, False)
    if t is types.MethodType:
        func = val.__func__
        name, fn_obj, _, _ = _function_meta(func)
        return (name, fn_obj, True, False)
    if t in (
        types.BuiltinFunctionType,
        types.BuiltinMethodType,
        types.MethodDescriptorType,
        types.WrapperDescriptorType,
    ):
        try:
            name = object.__getattribute__(val, "__name__")
        except Exception:
            name = t.__name__
        return (name if type(name) is str and name else t.__name__, None, False, False)
    return (t.__name__, None, False, False)


def _format_code_signature(fn_obj, is_bound_method):
    try:
        code = object.__getattribute__(fn_obj, "__code__")
    except Exception:
        return "(\u2026)"
    if type(code) is not types.CodeType:
        return "(\u2026)"
    flags = code.co_flags
    varnames = code.co_varnames
    argcount = code.co_argcount
    posonly = getattr(code, "co_posonlyargcount", 0)
    kwonly = code.co_kwonlyargcount
    try:
        defaults = object.__getattribute__(fn_obj, "__defaults__")
    except Exception:
        defaults = None
    if type(defaults) is not tuple:
        defaults = ()
    try:
        kwdefaults = object.__getattribute__(fn_obj, "__kwdefaults__")
    except Exception:
        kwdefaults = None
    if type(kwdefaults) is not dict:
        kwdefaults = {}

    parts = []
    start_idx = 1 if (is_bound_method and argcount > 0) else 0
    default_start = argcount - len(defaults)
    for i in range(start_idx, argcount):
        pname = varnames[i] if i < len(varnames) else f"arg{i}"
        if i >= default_start:
            dval = defaults[i - default_start]
            parts.append(f"{pname}={_short_scalar(dval, depth=1)}")
        else:
            parts.append(pname)
        if posonly > start_idx and i + 1 == posonly:
            parts.append("/")

    # CPython co_varnames layout: [positional..., kwonly..., *args?, **kwargs?]
    has_varargs = bool(flags & _CO_VARARGS)
    varargs_idx = argcount + kwonly
    if has_varargs:
        vname = varnames[varargs_idx] if varargs_idx < len(varnames) else "args"
        parts.append(f"*{vname}")
    elif kwonly > 0:
        parts.append("*")

    for k in range(kwonly):
        pname = varnames[argcount + k] if (argcount + k) < len(varnames) else f"kw{k}"
        if dict.__contains__(kwdefaults, pname):
            parts.append(f"{pname}={_short_scalar(dict.__getitem__(kwdefaults, pname), depth=1)}")
        else:
            parts.append(pname)

    if flags & _CO_VARKEYWORDS:
        kwargs_idx = varargs_idx + (1 if has_varargs else 0)
        kwname = varnames[kwargs_idx] if kwargs_idx < len(varnames) else "kwargs"
        parts.append(f"**{kwname}")

    return f"({', '.join(parts)})"


def _format_function(val, include_sig=True):
    fn_name, fn_obj, is_bound, is_partial = _function_meta(val)
    is_async = False
    if fn_obj is not None:
        try:
            code = object.__getattribute__(fn_obj, "__code__")
            if type(code) is types.CodeType:
                is_async = bool(code.co_flags & (_CO_COROUTINE | _CO_ASYNC_GENERATOR))
        except Exception:
            pass
    prefix = "async \u0192 " if is_async else "\u0192 "
    sig = "(\u2026)" if (not include_sig or is_partial or fn_obj is None) else _format_code_signature(fn_obj, is_bound)
    return _truncate(f"{prefix}{fn_name}{sig}")


def _preview_seq(val, open_ch, close_ch, len_fn, get_fn):
    n = len_fn(val)
    if n == 0:
        return open_ch + close_ch
    parts = []
    limit = min(n, MAX_PREVIEW_ITEMS)
    for i in range(limit):
        parts.append(_short_scalar(get_fn(val, i), depth=1))
    if n > limit:
        parts.append("\u2026")
    elif open_ch == "(" and n == 1:
        return _truncate(f"({parts[0]},)")
    return _truncate(f"{open_ch}{', '.join(parts)}{close_ch}")


def _preview_dict(val):
    n = dict.__len__(val)
    if n == 0:
        return "{}"
    parts = []
    for k, v in itertools.islice(dict.items(val), 3):
        ks = k if type(k) is str and k.isidentifier() else _short_scalar(k, depth=1)
        parts.append(f"{ks}: {_short_scalar(v, depth=1)}")
    if n > 3:
        parts.append("\u2026")
    return _truncate("{" + ", ".join(parts) + "}")


def _preview_set(val, len_fn, iter_fn, empty_text):
    n = len_fn(val)
    if n == 0:
        return empty_text
    parts = [_short_scalar(item, depth=1) for item in itertools.islice(iter_fn(val), MAX_PREVIEW_ITEMS)]
    if n > MAX_PREVIEW_ITEMS:
        parts.append("\u2026")
    return _truncate("{" + ", ".join(parts) + "}")


_INST_SKIP_DESCRIPTOR_TYPES = (
    types.FunctionType,
    classmethod,
    staticmethod,
    types.BuiltinFunctionType,
    types.MethodDescriptorType,
    types.WrapperDescriptorType,
    types.GetSetDescriptorType,
)


def _any_in_mro(val, classes):
    mro = type(val).__mro__
    for cls in classes:
        if cls in mro:
            return True
    return False


def _object_members(val):
    t = type(val)
    seen = set()
    members = []
    if not _is_type_obj(val):
        try:
            inst_dict = object.__getattribute__(val, "__dict__")
        except Exception:
            inst_dict = None
        if type(inst_dict) is dict:
            for k, v in dict.items(inst_dict):
                if type(k) is not str or (k.startswith("__") and k.endswith("__")):
                    continue
                seen.add(k)
                members.append((k, "value", v))
        for cls in t.__mro__:
            if cls is object:
                continue
            for k, desc in cls.__dict__.items():
                if type(k) is not str or k in seen or (k.startswith("__") and k.endswith("__")):
                    continue
                if _in_mro(desc, types.MemberDescriptorType):
                    seen.add(k)
                    try:
                        slot_val = desc.__get__(val, t)
                    except AttributeError:
                        continue
                    members.append((k, "value", slot_val))
                elif _in_mro(desc, property):
                    seen.add(k)
                    members.append((k, "getter", None))
                elif (
                    not _any_in_mro(desc, _INST_SKIP_DESCRIPTOR_TYPES)
                    and inspect.getattr_static(type(desc), "__get__", None) is not None
                ):
                    seen.add(k)
                    members.append((k, "getter", None))
    else:
        for k, v in val.__dict__.items():
            if type(k) is not str or (k.startswith("__") and k.endswith("__")):
                continue
            if _in_mro(v, types.MemberDescriptorType) or _any_in_mro(v, _INST_SKIP_DESCRIPTOR_TYPES):
                continue
            if _in_mro(v, property) or inspect.getattr_static(type(v), "__get__", None) is not None:
                members.append((k, "getter", None))
                continue
            members.append((k, "value", v))
    return members


def _register_ref(snapshot, val, eval_name, kind):
    global _next_ref_id
    ref_id = _next_ref_id
    _next_ref_id += 1
    snapshot[ref_id] = (val, eval_name, kind)
    return ref_id


def _lookup_ref(ref_id):
    if not isinstance(ref_id, int) or isinstance(ref_id, bool) or ref_id <= 0:
        return None
    for snap in reversed(_snapshots):
        entry = snap.get(ref_id)
        if entry is not None:
            return entry
    return None


def _active_snapshot():
    if not _snapshots:
        snap = {}
        _snapshots.append(snap)
        return snap
    return _snapshots[-1]


def _summarize(name, val, snapshot, eval_name=None, entry_kind=None):
    t = type(val)
    type_name = t.__name__
    item = {
        "name": name,
        "type": type_name,
        "value": "",
        "variablesReference": 0,
    }
    if eval_name:
        item["evaluateName"] = eval_name
    if entry_kind:
        item["entryKind"] = entry_kind

    # Primitives and immutable stdlib scalars
    if val is None or t in (bool, int, float, complex, str, bytes, bytearray, range):
        item["value"] = _short_scalar(val)
        item["collectionKind"] = "primitive"
        return item

    if t is datetime.datetime or t is datetime.date:
        item["value"] = val.isoformat()
        item["collectionKind"] = "date"
        return item

    if t is re.Pattern:
        item["value"] = _short_scalar(val)
        item["collectionKind"] = "regexp"
        return item

    # NumPy scalar
    np_nd, np_gen = _numpy_types()
    if _in_mro(val, np_gen):
        item["value"] = _short_scalar(val)
        item["collectionKind"] = "primitive"
        return item

    # Functions / callables
    if _is_function(val):
        item["value"] = _format_function(val)
        item["collectionKind"] = "function"
        return item

    # pandas DataFrame
    _, pd_df, pd_ser = _pandas_types()
    if _in_mro(val, pd_df):
        nrows, ncols = val.shape
        cols = [str(c) for c in itertools.islice(val.columns, 4)]
        col_part = ""
        if ncols > 0:
            col_part = f" [{', '.join(cols)}{', \u2026' if ncols > 4 else ''}]"
        item["type"] = "DataFrame"
        item["value"] = _truncate(f"{nrows:,} \u00d7 {ncols:,}{col_part}")
        item["collectionKind"] = "table"
        item["namedVariables"] = int(ncols)
        if ncols > 0:
            item["variablesReference"] = _register_ref(snapshot, val, eval_name, "dataframe")
        return item

    # pandas Series
    if _in_mro(val, pd_ser):
        n = len(val)
        item["type"] = "Series"
        item["value"] = f"Series({n:,}, dtype={val.dtype})"
        item["collectionKind"] = "array"
        item["indexedVariables"] = int(n)
        if n > 0:
            item["variablesReference"] = _register_ref(snapshot, val, eval_name, "series")
        return item

    # numpy ndarray
    if _in_mro(val, np_nd):
        shape = val.shape
        dtype = val.dtype
        if val.ndim == 0:
            try:
                scalar_text = _short_scalar(val.item())
            except Exception:
                scalar_text = "?"
            item["type"] = "ndarray"
            item["value"] = _truncate(f"ndarray(0d, dtype={dtype}) {scalar_text}")
            item["collectionKind"] = "primitive"
            return item
        n = int(shape[0])
        preview = ""
        if val.ndim == 1 and n > 0:
            parts = [_short_scalar(val[i], depth=1) for i in range(min(n, MAX_PREVIEW_ITEMS))]
            if n > MAX_PREVIEW_ITEMS:
                parts.append("\u2026")
            preview = f" [{', '.join(parts)}]"
        item["type"] = "ndarray"
        item["value"] = _truncate(f"ndarray(shape={shape}, dtype={dtype}){preview}")
        item["collectionKind"] = "typedarray"
        item["indexedVariables"] = n
        if n > 0:
            item["variablesReference"] = _register_ref(snapshot, val, eval_name, "ndarray")
        return item

    # dict
    if _in_mro(val, dict):
        n = dict.__len__(val)
        item["value"] = _preview_dict(val)
        item["collectionKind"] = "object"
        item["namedVariables"] = n
        if n > 0:
            item["variablesReference"] = _register_ref(snapshot, val, eval_name, "dict")
        return item

    # list / tuple
    if _in_mro(val, list):
        n = list.__len__(val)
        item["value"] = _preview_seq(val, "[", "]", list.__len__, list.__getitem__)
        item["collectionKind"] = "array"
        item["indexedVariables"] = n
        if n > 0:
            item["variablesReference"] = _register_ref(snapshot, val, eval_name, "list")
        return item

    if _in_mro(val, tuple):
        n = tuple.__len__(val)
        item["value"] = _preview_seq(val, "(", ")", tuple.__len__, tuple.__getitem__)
        item["collectionKind"] = "array"
        item["indexedVariables"] = n
        if n > 0:
            item["variablesReference"] = _register_ref(snapshot, val, eval_name, "tuple")
        return item

    # set / frozenset
    if _in_mro(val, set):
        n = set.__len__(val)
        item["value"] = _preview_set(val, set.__len__, set.__iter__, "set()")
        item["collectionKind"] = "set"
        item["indexedVariables"] = n
        if n > 0:
            item["variablesReference"] = _register_ref(snapshot, val, eval_name, "set")
        return item

    if _in_mro(val, frozenset):
        n = frozenset.__len__(val)
        item["value"] = _preview_set(val, frozenset.__len__, frozenset.__iter__, "frozenset()")
        item["collectionKind"] = "set"
        item["indexedVariables"] = n
        if n > 0:
            item["variablesReference"] = _register_ref(snapshot, val, eval_name, "frozenset")
        return item

    # Custom objects / classes (strictly side-effect-free)
    members = _object_members(val)
    n = len(members)
    preview_parts = []
    for k, mkind, mval in members:
        if mkind == "getter":
            continue
        preview_parts.append(f"{k}: {_short_scalar(mval, depth=1)}")
        if len(preview_parts) >= 3:
            break
    if preview_parts:
        ellipsis = ", \u2026" if sum(1 for _, mk, _ in members if mk != "getter") > len(preview_parts) else ""
        item["value"] = _truncate(f"{type_name} {{{', '.join(preview_parts)}{ellipsis}}}")
    else:
        item["value"] = f"{type_name}()"
    item["collectionKind"] = "object"
    item["namedVariables"] = n
    if n > 0:
        item["variablesReference"] = _register_ref(snapshot, val, eval_name, "object")
    return item


def _safe_key_eval(parent_eval, key):
    if not parent_eval:
        return None
    t = type(key)
    if t is str or t is int or t is bool or key is None:
        return f"{parent_eval}[{key!r}]"
    if t is float and not math.isnan(key) and not math.isinf(key):
        return f"{parent_eval}[{key!r}]"
    return None


def _natural_key(text):
    parts = _NAT_RE.split(text.lower())
    return tuple((0, int(p)) if p.isdigit() else (1, p) for p in parts if p != "")


def _value_atom(var_item, raw_val, is_getter):
    if is_getter or raw_val is None:
        return ("missing", None)
    t = type(raw_val)
    if t is bool:
        return ("text", var_item["value"])
    if t is int:
        return ("number", raw_val)
    if t is float:
        if math.isnan(raw_val):
            return ("missing", None)
        return ("number", raw_val)
    _, np_gen = _numpy_types()
    if _in_mro(raw_val, np_gen):
        try:
            py_v = raw_val.item()
        except Exception:
            return ("text", var_item["value"])
        if type(py_v) is int:
            return ("number", py_v)
        if type(py_v) is float:
            if math.isnan(py_v):
                return ("missing", None)
            return ("number", py_v)
    return ("text", var_item["value"])


def _cmp_tuples(a, b):
    return -1 if a < b else (1 if a > b else 0)


def _sort_records(records, sort_by, sort_dir):
    if sort_by not in ("key", "value"):
        return records
    direction = -1 if sort_dir == "desc" else 1

    if sort_by == "key":
        def cmp_key(a, b):
            c = _cmp_tuples(_natural_key(a[0]["name"]), _natural_key(b[0]["name"]))
            return c * direction
        return sorted(records, key=functools.cmp_to_key(cmp_key))

    def cmp_val(a, b):
        aa = _value_atom(a[0], a[1], a[2])
        ba = _value_atom(b[0], b[1], b[2])
        if aa[0] == "missing" and ba[0] == "missing":
            return _cmp_tuples(_natural_key(a[0]["name"]), _natural_key(b[0]["name"]))
        if aa[0] == "missing":
            return 1
        if ba[0] == "missing":
            return -1
        if aa[0] != ba[0]:
            return (-1 if aa[0] == "number" else 1) * direction
        if aa[0] == "number":
            if aa[1] < ba[1]:
                return -1 * direction
            if aa[1] > ba[1]:
                return 1 * direction
            return _cmp_tuples(_natural_key(a[0]["name"]), _natural_key(b[0]["name"]))
        c = _cmp_tuples(_natural_key(aa[1]), _natural_key(ba[1]))
        if c != 0:
            return c * direction
        return _cmp_tuples(_natural_key(a[0]["name"]), _natural_key(b[0]["name"]))

    return sorted(records, key=functools.cmp_to_key(cmp_val))


def _matches_query(var_item, q):
    return (
        q in var_item["name"].lower()
        or q in var_item["value"].lower()
        or q in var_item["type"].lower()
    )


def _inspect_variables():
    ip = _get_ipython_shell()
    ns = getattr(ip, "user_ns", None) if ip is not None else None
    hidden = getattr(ip, "user_ns_hidden", None) if ip is not None else None
    snap = {}
    _snapshots.append(snap)
    while len(_snapshots) > MAX_SNAPSHOTS:
        _snapshots.pop(0)
    if not isinstance(ns, dict):
        return {"variables": []}
    variables = []
    for name, val in list(dict.items(ns)):
        if _is_internal_name(name, val, hidden):
            continue
        eval_name = name if name.isidentifier() else None
        variables.append(_summarize(name, val, snap, eval_name=eval_name))
    return {"variables": variables}


def _container_total_and_is_indexed(val, kind):
    if kind == "list":
        return list.__len__(val), True
    if kind == "tuple":
        return tuple.__len__(val), True
    if kind == "set":
        return set.__len__(val), True
    if kind == "frozenset":
        return frozenset.__len__(val), True
    if kind == "ndarray":
        return int(val.shape[0]) if val.ndim >= 1 else 0, True
    if kind == "series":
        return len(val), True
    if kind == "dict":
        return dict.__len__(val), False
    if kind == "dataframe":
        return int(val.shape[1]), False
    if kind == "object":
        return len(_object_members(val)), False
    return 0, False


def _df_unique_columns(df):
    counts = {}
    for c in df.columns:
        try:
            counts[c] = counts.get(c, 0) + 1
        except TypeError:
            pass
    return counts


def _make_df_column_record(df, col_idx, parent_eval, col_counts, snap):
    col_name = df.columns[col_idx]
    col_series = df.iloc[:, col_idx]
    dtype_str = str(df.dtypes.iloc[col_idx])
    nrows = int(df.shape[0])
    try:
        is_unique = col_counts.get(col_name, 0) == 1
    except TypeError:
        is_unique = False
    col_eval = _safe_key_eval(parent_eval, col_name) if is_unique else None
    preview_vals = []
    for r in range(min(nrows, 3)):
        preview_vals.append(_short_scalar(col_series.iloc[r], depth=1))
    preview = f" [{', '.join(preview_vals)}{', \u2026' if nrows > 3 else ''}]" if nrows > 0 else ""
    item = {
        "name": str(col_name),
        "type": dtype_str,
        "value": _truncate(f"Series({nrows:,}, dtype={dtype_str}){preview}"),
        "variablesReference": _register_ref(snap, col_series, col_eval, "series") if nrows > 0 else 0,
        "indexedVariables": nrows,
        "collectionKind": "array",
        "entryKind": "column",
    }
    if col_eval:
        item["evaluateName"] = col_eval
    return (item, col_series, False)


def _iter_records(val, kind, parent_eval, snap, start, stop):
    """Yield (var_item, raw_val, is_getter) for logical positions [start, stop)."""
    if start >= stop:
        return
    if kind == "list":
        for i in range(start, stop):
            el = list.__getitem__(val, i)
            ev = f"{parent_eval}[{i}]" if parent_eval else None
            yield (_summarize(str(i), el, snap, eval_name=ev, entry_kind="index"), el, False)
        return
    if kind == "tuple":
        for i in range(start, stop):
            el = tuple.__getitem__(val, i)
            ev = f"{parent_eval}[{i}]" if parent_eval else None
            yield (_summarize(str(i), el, snap, eval_name=ev, entry_kind="index"), el, False)
        return
    if kind == "set":
        for i, el in enumerate(itertools.islice(set.__iter__(val), start, stop), start=start):
            yield (_summarize(str(i), el, snap, eval_name=None, entry_kind="index"), el, False)
        return
    if kind == "frozenset":
        for i, el in enumerate(itertools.islice(frozenset.__iter__(val), start, stop), start=start):
            yield (_summarize(str(i), el, snap, eval_name=None, entry_kind="index"), el, False)
        return
    if kind == "ndarray":
        for i in range(start, stop):
            el = val[i]
            ev = f"{parent_eval}[{i}]" if parent_eval else None
            yield (_summarize(str(i), el, snap, eval_name=ev, entry_kind="index"), el, False)
        return
    if kind == "series":
        for i in range(start, stop):
            el = val.iloc[i]
            label = str(val.index[i])
            ev = f"{parent_eval}.iloc[{i}]" if parent_eval else None
            yield (_summarize(label, el, snap, eval_name=ev, entry_kind="index"), el, False)
        return
    if kind == "dict":
        for k, v in itertools.islice(dict.items(val), start, stop):
            if type(k) is str:
                k_name = k if k else "''"
                ek = "property"
            elif k is None or type(k) in (int, float, bool):
                k_name = _short_scalar(k, depth=0)
                ek = "map-entry"
            else:
                k_name = _short_scalar(k, depth=0)
                ek = "map-entry-object-key"
            ev = _safe_key_eval(parent_eval, k)
            yield (_summarize(k_name, v, snap, eval_name=ev, entry_kind=ek), v, False)
        return
    if kind == "dataframe":
        col_counts = _df_unique_columns(val)
        for i in range(start, stop):
            yield _make_df_column_record(val, i, parent_eval, col_counts, snap)
        return
    if kind == "object":
        members = _object_members(val)
        for k, mkind, mval in members[start:stop]:
            if mkind == "getter":
                item = {
                    "name": k,
                    "type": "property",
                    "value": "(property)",
                    "variablesReference": 0,
                    "entryKind": "getter",
                }
                yield (item, None, True)
            else:
                ev = f"{parent_eval}.{k}" if (parent_eval and k.isidentifier()) else None
                yield (_summarize(k, mval, snap, eval_name=ev, entry_kind="property"), mval, False)


def _variables(args):
    ref_id = args.get("variablesReference")
    entry = _lookup_ref(ref_id)
    if entry is None:
        return {"variables": []}
    val, parent_eval, kind = entry

    raw_start = args.get("start", 0)
    start = raw_start if isinstance(raw_start, int) and not isinstance(raw_start, bool) and raw_start >= 0 else 0
    raw_count = args.get("count", DEFAULT_PAGE_SIZE)
    if isinstance(raw_count, int) and not isinstance(raw_count, bool) and raw_count > 0:
        count = min(raw_count, MAX_PAGE_SIZE)
    else:
        count = DEFAULT_PAGE_SIZE

    flt = args.get("filter")
    query_raw = args.get("query")
    query = query_raw.strip().lower() if isinstance(query_raw, str) else ""
    sort_by = args.get("sortBy") if args.get("sortBy") in ("natural", "key", "value") else "natural"
    sort_dir = "desc" if args.get("sortDir") == "desc" else "asc"

    total, is_indexed = _container_total_and_is_indexed(val, kind)
    if (flt == "indexed" and not is_indexed) or (flt == "named" and is_indexed):
        return {"variables": [], "total": 0, "totalMatched": 0}

    snap = _active_snapshot()

    # Fast O(count) path when no filter query or sort is active
    if not query and sort_by == "natural":
        stop = min(total, start + count)
        page = [rec[0] for rec in _iter_records(val, kind, parent_eval, snap, start, stop)]
        return {"variables": page, "total": total, "totalMatched": total}

    # Bounded scan path for query and/or sort
    scan_limit = min(total, MAX_SCAN)
    truncated = total > MAX_SCAN
    # Do not mint child refs until the final page slice so scanning 10k items
    # does not populate the snapshot table with unreturned refs.
    scratch_snap = {}
    matched = []
    for rec in _iter_records(val, kind, parent_eval, scratch_snap, 0, scan_limit):
        if query and not _matches_query(rec[0], query):
            continue
        matched.append(rec)

    if sort_by != "natural":
        matched = _sort_records(matched, sort_by, sort_dir)

    total_matched = len(matched)
    page_recs = matched[start : start + count]
    page = []
    for var_item, _, _ in page_recs:
        ref = var_item.get("variablesReference", 0)
        if ref and ref in scratch_snap:
            snap[ref] = scratch_snap[ref]
        page.append(var_item)

    res = {
        "variables": page,
        "total": total,
        "totalMatched": total_matched,
    }
    if truncated:
        res["truncated"] = True
    return res


def _parse_bracket_literal(expr, open_pos):
    """Parse a single literal inside [...] starting at open_pos without eval."""
    n = len(expr)
    i = open_pos + 1
    in_quote = None
    escaped = False
    while i < n:
        ch = expr[i]
        if in_quote is not None:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == in_quote:
                in_quote = None
        else:
            if ch in ("'", '"'):
                in_quote = ch
            elif ch == "]":
                inner = expr[open_pos + 1 : i].strip()
                if not inner:
                    return False, None, i
                try:
                    tree = ast.parse(inner, mode="eval")
                except SyntaxError:
                    return False, None, i
                node = tree.body
                if isinstance(node, ast.Constant) and (
                    node.value is None or type(node.value) in (str, int, float, bool)
                ):
                    return True, node.value, i + 1
                if (
                    isinstance(node, ast.UnaryOp)
                    and isinstance(node.op, (ast.USub, ast.UAdd))
                    and isinstance(node.operand, ast.Constant)
                    and type(node.operand.value) in (int, float)
                ):
                    num = -node.operand.value if isinstance(node.op, ast.USub) else +node.operand.value
                    return True, num, i + 1
                return False, None, i
        i += 1
    return False, None, n


def _resolve_attr_static(obj, attr):
    if attr.startswith("__") and attr.endswith("__"):
        return False, None
    t = type(obj)
    if not _is_type_obj(obj):
        try:
            inst_dict = object.__getattribute__(obj, "__dict__")
        except Exception:
            inst_dict = None
        if type(inst_dict) is dict and dict.__contains__(inst_dict, attr):
            return True, dict.__getitem__(inst_dict, attr)
        for cls in t.__mro__:
            if cls is object:
                continue
            if attr in cls.__dict__:
                desc = cls.__dict__[attr]
                if _in_mro(desc, types.MemberDescriptorType):
                    try:
                        return True, desc.__get__(obj, t)
                    except AttributeError:
                        return False, None
                if _in_mro(desc, property) or inspect.getattr_static(type(desc), "__get__", None) is not None:
                    return False, None
                return True, desc
        return False, None
    if attr in obj.__dict__:
        val = obj.__dict__[attr]
        if _in_mro(val, property) or inspect.getattr_static(type(val), "__get__", None) is not None:
            return False, None
        return True, val
    return False, None


def _resolve_path(ns, raw_expr):
    if not isinstance(raw_expr, str):
        return False, None
    expr = raw_expr.strip()
    if not expr or not isinstance(ns, dict):
        return False, None

    # Parse leading identifier
    n = len(expr)
    i = 0
    while i < n and expr[i] not in ".[":
        i += 1
    root_name = expr[:i]
    if not root_name.isidentifier():
        return False, None
    if not dict.__contains__(ns, root_name):
        return False, None
    cur = dict.__getitem__(ns, root_name)

    np_nd, _ = _numpy_types()
    _, pd_df, pd_ser = _pandas_types()

    while i < n:
        ch = expr[i]
        if ch == ".":
            j = i + 1
            while j < n and expr[j] not in ".[":
                j += 1
            attr = expr[i + 1 : j]
            if not attr.isidentifier():
                return False, None
            # Special safe .iloc[int] segment for pandas Series / DataFrame
            if attr == "iloc" and j < n and expr[j] == "[" and (_in_mro(cur, pd_ser) or _in_mro(cur, pd_df)):
                ok, key, next_i = _parse_bracket_literal(expr, j)
                if not ok or type(key) is not int:
                    return False, None
                length = len(cur)
                if key < -length or key >= length:
                    return False, None
                cur = cur.iloc[key]
                i = next_i
                continue
            ok, cur = _resolve_attr_static(cur, attr)
            if not ok:
                return False, None
            i = j
        elif ch == "[":
            ok, key, next_i = _parse_bracket_literal(expr, i)
            if not ok:
                return False, None
            if _in_mro(cur, dict):
                if not dict.__contains__(cur, key):
                    return False, None
                cur = dict.__getitem__(cur, key)
            elif _in_mro(cur, list):
                if type(key) is not int:
                    return False, None
                length = list.__len__(cur)
                if key < -length or key >= length:
                    return False, None
                cur = list.__getitem__(cur, key)
            elif _in_mro(cur, tuple):
                if type(key) is not int:
                    return False, None
                length = tuple.__len__(cur)
                if key < -length or key >= length:
                    return False, None
                cur = tuple.__getitem__(cur, key)
            elif _in_mro(cur, np_nd):
                if type(key) is not int or cur.ndim < 1:
                    return False, None
                length = int(cur.shape[0])
                if key < -length or key >= length:
                    return False, None
                cur = cur[key]
            elif _in_mro(cur, pd_df):
                try:
                    if key not in cur.columns:
                        return False, None
                    cur = cur[key]
                except Exception:
                    return False, None
            else:
                return False, None
            i = next_i
        else:
            return False, None

    return True, cur


def _dtype_to_table_field_type(dtype_str):
    low = dtype_str.lower()
    if low.startswith(("int", "uint")):
        return "integer"
    if low.startswith("float"):
        return "number"
    if low == "bool" or low == "boolean":
        return "boolean"
    if "datetime" in low:
        return "datetime"
    return "string"


def _sanitize_json(val, depth=0):
    if depth > 16:
        try:
            return str(val)
        except Exception:
            return f"<{type(val).__name__}>"
    if val is None:
        return None
    t = type(val)
    if t is bool or t is str:
        return val
    if t is int:
        try:
            str(val)
            return val
        except ValueError:
            return _safe_int_str(val)
    if t is float:
        if math.isnan(val):
            return None
        if math.isinf(val):
            return "Infinity" if val > 0 else "-Infinity"
        return val
    if t is bytes or t is bytearray:
        return val.decode("utf-8", errors="replace")
    if t is datetime.datetime or t is datetime.date:
        return val.isoformat()
    _, np_gen = _numpy_types()
    if _in_mro(val, np_gen):
        try:
            return _sanitize_json(val.item(), depth + 1)
        except Exception:
            return str(val)
    if _in_mro(val, dict):
        out = {}
        for k, v in dict.items(val):
            out[str(k)] = _sanitize_json(v, depth + 1)
        return out
    if _in_mro(val, list) or _in_mro(val, tuple):
        seq_iter = list.__iter__(val) if _in_mro(val, list) else tuple.__iter__(val)
        return [_sanitize_json(x, depth + 1) for x in seq_iter]
    try:
        return str(val)
    except Exception:
        return f"<{t.__name__}>"


_NOT_JSON = object()
MAX_JSON_NODES = 2000


def _try_strict_json(val, seen, budget, depth=0):
    """Convert pure JSON-compatible containers/primitives without calling user __str__/__repr__."""
    if depth > 16 or budget[0] <= 0:
        return _NOT_JSON
    budget[0] -= 1
    if val is None:
        return None
    t = type(val)
    if t is bool or t is str:
        return val
    if t is int:
        try:
            str(val)
            return val
        except ValueError:
            return _NOT_JSON
    if t is float:
        if math.isnan(val) or math.isinf(val):
            return _NOT_JSON
        return val
    if _in_mro(val, dict):
        oid = id(val)
        if oid in seen:
            return _NOT_JSON
        seen.add(oid)
        try:
            out = {}
            for k, v in dict.items(val):
                if type(k) is not str:
                    return _NOT_JSON
                sv = _try_strict_json(v, seen, budget, depth + 1)
                if sv is _NOT_JSON:
                    return _NOT_JSON
                out[k] = sv
            return out
        finally:
            seen.discard(oid)
    if _in_mro(val, list) or _in_mro(val, tuple):
        oid = id(val)
        if oid in seen:
            return _NOT_JSON
        seen.add(oid)
        try:
            seq_iter = list.__iter__(val) if _in_mro(val, list) else tuple.__iter__(val)
            out = []
            for x in seq_iter:
                sx = _try_strict_json(x, seen, budget, depth + 1)
                if sx is _NOT_JSON:
                    return _NOT_JSON
                out.append(sx)
            return out
        finally:
            seen.discard(oid)
    return _NOT_JSON


def _is_scalar_na(val, isna_fn, np_gen):
    if not callable(isna_fn):
        return False
    try:
        na_res = isna_fn(val)
    except Exception:
        return False
    if type(na_res) is bool:
        return na_res
    if _in_mro(na_res, np_gen):
        try:
            item_na = na_res.item()
            if type(item_na) is bool:
                return item_na
        except Exception:
            pass
    return False


def _dataframe_to_table_resource(df, pd_mod):
    nrows, ncols = df.shape
    shown_rows = min(int(nrows), MAX_DF_ROWS)
    shown_cols = min(int(ncols), MAX_DF_COLS)
    fields = []
    field_names = []
    used = {}
    for c_idx in range(shown_cols):
        base = str(df.columns[c_idx])
        seen_count = used.get(base, 0) + 1
        used[base] = seen_count
        name = base if seen_count == 1 else f"{base} ({seen_count})"
        field_names.append(name)
        fields.append({
            "name": name,
            "type": _dtype_to_table_field_type(str(df.dtypes.iloc[c_idx])),
        })
    rows = []
    isna_fn = getattr(pd_mod, "isna", None)
    _, np_gen = _numpy_types()
    for r_idx in range(shown_rows):
        row = {}
        for c_idx in range(shown_cols):
            cell = df.iloc[r_idx, c_idx]
            row[field_names[c_idx]] = None if _is_scalar_na(cell, isna_fn, np_gen) else _sanitize_json(cell)
        rows.append(row)
    return {
        "schema": {"fields": fields},
        "data": rows,
        "ganymede": {"rows": int(nrows), "shown": shown_rows},
    }


def _sanitize_mime_bundle(raw_data, raw_meta):
    data = {}
    if isinstance(raw_data, dict):
        for mime, payload in dict.items(raw_data):
            if not isinstance(mime, str):
                continue
            if mime in ("image/png", "image/jpeg") and isinstance(payload, (bytes, bytearray)):
                data[mime] = base64.b64encode(bytes(payload)).decode("ascii")
            elif isinstance(payload, str):
                data[mime] = payload
            elif isinstance(payload, list) and all(isinstance(p, str) for p in payload):
                data[mime] = "".join(payload)
            else:
                data[mime] = _sanitize_json(payload)
    metadata = _sanitize_json(raw_meta) if isinstance(raw_meta, dict) else {}
    return data, metadata


def _rich_inspect_variables(args):
    var_name = args.get("variableName")
    if not isinstance(var_name, str) or not var_name.strip():
        return {"data": {}, "metadata": {}}
    ip = _get_ipython_shell()
    ns = getattr(ip, "user_ns", None) if ip is not None else None
    ok, val = _resolve_path(ns, var_name)
    if not ok:
        return {"data": {}, "metadata": {}}

    raw_data = {}
    raw_meta = {}
    formatter = getattr(ip, "display_formatter", None) if ip is not None else None
    fmt_fn = getattr(formatter, "format", None) if formatter is not None else None
    if callable(fmt_fn):
        try:
            formatted = fmt_fn(val)
            if isinstance(formatted, tuple) and len(formatted) == 2:
                raw_data, raw_meta = formatted
        except Exception:
            raw_data, raw_meta = {}, {}

    data, metadata = _sanitize_mime_bundle(raw_data, raw_meta)

    pd_mod, pd_df, _ = _pandas_types()
    if _in_mro(val, pd_df) and "application/vnd.dataresource+json" not in data:
        try:
            data["application/vnd.dataresource+json"] = _dataframe_to_table_resource(val, pd_mod)
        except Exception:
            pass

    if "text/plain" not in data:
        if type(val) is str:
            data["text/plain"] = val
        else:
            data["text/plain"] = _short_scalar(val)

    if "application/json" not in data and (_in_mro(val, dict) or _in_mro(val, list) or _in_mro(val, tuple)):
        try:
            strict = _try_strict_json(val, set(), [MAX_JSON_NODES])
            if strict is not _NOT_JSON:
                encoded = json.dumps(strict, allow_nan=False)
                if len(encoded) <= MAX_JSON_BYTES:
                    data["application/json"] = strict
        except Exception:
            pass

    return {"data": data, "metadata": metadata}


def handle_request(command, arguments=None):
    args = arguments if isinstance(arguments, dict) else {}
    if command == "inspectVariables":
        return {"success": True, "body": _inspect_variables()}
    if command == "variables":
        return {"success": True, "body": _variables(args)}
    if command == "richInspectVariables":
        return {"success": True, "body": _rich_inspect_variables(args)}
    return {"success": False, "message": f"Unsupported debug command: {command}"}


def handle_request_json(payload_json):
    try:
        req = json.loads(payload_json)
        command = req.get("command") if isinstance(req, dict) else ""
        arguments = req.get("arguments") if isinstance(req, dict) else {}
        reply = handle_request(command, arguments)
    except Exception as exc:
        reply = {"success": False, "message": f"{type(exc).__name__}: {exc}"}
    return json.dumps(reply, allow_nan=False)
`;

/**
 * Bootstrap expression run once via `pyodide.runPython(...)` during worker
 * `initGlobals`. Loads `PYODIDE_INSPECTOR_PYTHON` into
 * `sys.modules['_ganymede_inspector']` without creating globals in `__main__`
 * or `IPython.get_ipython().user_ns`, and returns `handle_request_json`.
 */
export const PYODIDE_INSPECTOR_BOOTSTRAP =
  `(lambda _src: (lambda _m: (` +
  `exec(_src, _m.__dict__), ` +
  `__import__('sys').modules.__setitem__('_ganymede_inspector', _m), ` +
  `_m.handle_request_json` +
  `)[2])(__import__('types').ModuleType('_ganymede_inspector')))(${JSON.stringify(PYODIDE_INSPECTOR_PYTHON)})`;

export interface PyodideInspectorRuntime {
  runPython?(code: string): unknown;
}

export interface InspectorWorkerScope {
  addEventListener(type: 'message', listener: (ev: Event) => void): void;
  postMessage(message: unknown): void;
}

export type DebugRequestHandler = (payloadJson: string) => string;

interface InspectorPatchablePrototype {
  initGlobals(options: unknown): Promise<void>;
}

interface InspectorKernelHost {
  _pyodide?: PyodideInspectorRuntime;
}

/**
 * Installs `_ganymede_inspector` into `pyodide` and returns the bound Python
 * `handle_request_json` callable, or `null` when `runPython` is unavailable.
 */
export function installPyodideInspector(
  pyodide: PyodideInspectorRuntime | undefined,
): DebugRequestHandler | null {
  if (!pyodide || typeof pyodide.runPython !== 'function') return null;
  const fn = pyodide.runPython(PYODIDE_INSPECTOR_BOOTSTRAP);
  return typeof fn === 'function' ? (fn as DebugRequestHandler) : null;
}

/**
 * Attaches the `_ganymede_inspector` install hook to `proto.initGlobals` and
 * listens on `scope` for `{ _ganymedeDebugRequest }` messages, replying with
 * `{ _ganymedeDebugReply }`.
 *
 * Shared by both `pyodide-coincident.worker.ts` (cross-origin isolated) and
 * `pyodide-comlink.worker.ts` (non-isolated).
 */
export function attachPyodideInspector(
  proto: InspectorPatchablePrototype,
  scope: InspectorWorkerScope = globalThis as unknown as InspectorWorkerScope,
): { dispose(): void } {
  let handler: DebugRequestHandler | null = null;

  const baseInitGlobals = proto.initGlobals;
  proto.initGlobals = async function (this: InspectorKernelHost, options: unknown) {
    await baseInitGlobals.call(this, options);
    handler = installPyodideInspector(this._pyodide);
  };

  const onMessage = (ev: Event) => {
    const data = (ev as MessageEvent)?.data as
      Partial<PyodideDebugRequestEnvelope> | null | undefined;
    const req = data?.[PYODIDE_DEBUG_REQUEST_KEY];
    if (!req || typeof req !== 'object' || typeof req.id !== 'number') return;

    const reply = (payload: Omit<PyodideDebugReply, 'id'>) => {
      const envelope: PyodideDebugReplyEnvelope = {
        [PYODIDE_DEBUG_REPLY_KEY]: { id: req.id, ...payload },
      };
      scope.postMessage(envelope);
    };

    if (!handler) {
      reply({ success: false, message: 'Python variable inspector is not initialized.' });
      return;
    }

    try {
      const raw = handler(
        JSON.stringify({
          command: req.command,
          arguments: req.arguments ?? {},
        }),
      );
      const parsed = JSON.parse(raw) as Omit<PyodideDebugReply, 'id'>;
      reply({
        success: parsed.success !== false,
        ...(parsed.body !== undefined ? { body: parsed.body } : {}),
        ...(parsed.message !== undefined ? { message: parsed.message } : {}),
      });
    } catch (err) {
      reply({
        success: false,
        message: err instanceof Error ? err.message : String(err),
      });
    }
  };

  scope.addEventListener('message', onMessage);
  return {
    dispose() {
      handler = null;
    },
  };
}
