import { execFileSync } from 'node:child_process';
import { describe, expect, it, vi } from 'vitest';
import {
  attachPyodideInspector,
  PYODIDE_DEBUG_INFO,
  PYODIDE_DEBUG_REPLY_KEY,
  PYODIDE_DEBUG_REQUEST_KEY,
  PYODIDE_INSPECTOR_BOOTSTRAP,
  PYODIDE_INSPECTOR_PYTHON,
} from './pyodide-inspector';
import { readVariables } from './variables';

/**
 * Runs a Python test harness under real `python3` with the exact
 * `PYODIDE_INSPECTOR_BOOTSTRAP` expression that runs inside Pyodide workers.
 */
function runPythonHarness<T>(script: string): T {
  const stdout = execFileSync('python3', ['-c', script], {
    input: PYODIDE_INSPECTOR_BOOTSTRAP,
    encoding: 'utf8',
    timeout: 15_000,
  });
  return JSON.parse(stdout) as T;
}

describe('pyodide-inspector Python module (under real python3) (#1119)', () => {
  it('installs cleanly into sys.modules without polluting __main__ or user_ns and filters IPython internals', () => {
    const result = runPythonHarness<{
      inSysModules: boolean;
      inMain: boolean;
      inUserNs: boolean;
      names: string[];
      byName: Record<string, Record<string, unknown>>;
    }>(`
import datetime, functools, json, math, re, sys, types

bootstrap = sys.stdin.read()
main_before = set(globals().keys())
handler = eval(bootstrap, globals())
main_after = set(globals().keys())

class FakeShell:
    def __init__(self, ns, hidden):
        self.user_ns = ns
        self.user_ns_hidden = hidden
        self.display_formatter = None

def regular_fn(a, b=1):
    return a + b

def full_sig_fn(a, /, b=1, *args, kw=2, **kwargs):
    return a

def varargs_kwonly_fn(*args, kw=1):
    return kw

def kwonly_only_fn(*, kw=1, **kwargs):
    return kw

def cyclic_fn(x=None):
    return x
cyclic_fn.__defaults__ = (cyclic_fn,)

async def async_fn(url):
    return url

def gen_fn():
    yield 1

async def agen_fn():
    yield 1

class Sample:
    def method(self, x, y=2):
        return x + y

hidden_sentinel = object()
user_ns = {
    "_": 99,
    "__": 98,
    "___": 97,
    "_1": 1,
    "_42": 42,
    "_i": "x = 1",
    "_ii": "y = 2",
    "_iii": "z = 3",
    "_i1": "a = 1",
    "_ih": ["", "a = 1"],
    "_oh": {1: 1},
    "_dh": ["/drive"],
    "_sh": None,
    "_o": 1,
    "_o1": 1,
    "In": ["", "a = 1"],
    "Out": {1: 1},
    "get_ipython": lambda: shell,
    "exit": object(),
    "quit": object(),
    "open": open,
    "__name__": "__main__",
    "__builtins__": __builtins__,
    "__custom__": 123,
    "np": types.ModuleType("fake_mod"),
    "hidden_untouched": hidden_sentinel,
    "hidden_shadowed": "user value",
    "_user_private": 7,
    "count": 42,
    "huge_int": 10 ** 5000,
    "pi": 3.14,
    "nan_val": float("nan"),
    "inf_val": float("inf"),
    "ninf_val": float("-inf"),
    "flag": True,
    "nothing": None,
    "text": "hello " + "x" * 200,
    "raw_bytes": b"\\x00\\x01" * 30,
    "when": datetime.date(2026, 12, 1),
    "pat": re.compile(r"\\d+"),
    "regular_fn": regular_fn,
    "full_sig_fn": full_sig_fn,
    "varargs_kwonly_fn": varargs_kwonly_fn,
    "kwonly_only_fn": kwonly_only_fn,
    "cyclic_fn": cyclic_fn,
    "async_fn": async_fn,
    "gen_fn": gen_fn,
    "agen_fn": agen_fn,
    "builtin_len": len,
    "bound_method": Sample().method,
    "partial_fn": functools.partial(regular_fn, 1),
}
shell = FakeShell(user_ns, {"hidden_untouched": hidden_sentinel, "hidden_shadowed": object()})

ip_mod = types.ModuleType("IPython")
ip_mod.get_ipython = lambda: shell
sys.modules["IPython"] = ip_mod

reply = json.loads(handler(json.dumps({"command": "inspectVariables", "arguments": {}})))
assert reply["success"] is True
vars_list = reply["body"]["variables"]
by_name = {v["name"]: v for v in vars_list}

print(json.dumps({
    "inSysModules": "_ganymede_inspector" in sys.modules,
    "inMain": bool((main_after - main_before) - {"bootstrap", "main_before", "handler"}),
    "inUserNs": "_ganymede_inspector" in user_ns,
    "names": sorted(by_name.keys()),
    "byName": by_name,
}))
`);

    expect(result.inSysModules).toBe(true);
    expect(result.inMain).toBe(false);
    expect(result.inUserNs).toBe(false);

    // Internals, modules, custom dunders, and untouched user_ns_hidden are filtered out; user `_user_private` and shadowed hidden stay.
    for (const filtered of [
      '_',
      '__',
      '___',
      '_1',
      '_42',
      '_i',
      '_ii',
      '_iii',
      '_i1',
      '_ih',
      '_oh',
      '_dh',
      '_sh',
      '_o',
      '_o1',
      'In',
      'Out',
      'get_ipython',
      'exit',
      'quit',
      'open',
      '__name__',
      '__builtins__',
      '__custom__',
      'np',
      'hidden_untouched',
    ]) {
      expect(result.byName[filtered]).toBeUndefined();
    }

    expect(result.byName._user_private).toMatchObject({
      type: 'int',
      value: '7',
      collectionKind: 'primitive',
      evaluateName: '_user_private',
    });
    expect(result.byName.hidden_shadowed).toMatchObject({
      type: 'str',
      value: "'user value'",
      collectionKind: 'primitive',
    });
    expect(result.byName.huge_int).toMatchObject({
      type: 'int',
      collectionKind: 'primitive',
      value: expect.stringContaining('<int (~'),
    });
    expect(result.byName.nan_val.value).toBe('nan');
    expect(result.byName.inf_val.value).toBe('inf');
    expect(result.byName.ninf_val.value).toBe('-inf');
    expect(result.byName.flag).toMatchObject({ type: 'bool', value: 'True' });
    expect(result.byName.nothing).toMatchObject({ type: 'NoneType', value: 'None' });
    expect(String(result.byName.text.value)).toContain('…');
    expect(String(result.byName.raw_bytes.value)).toContain('60 bytes');
    expect(result.byName.when).toMatchObject({
      type: 'date',
      value: '2026-12-01',
      collectionKind: 'date',
    });
    expect(result.byName.pat).toMatchObject({
      type: 'Pattern',
      collectionKind: 'regexp',
    });

    for (const fnName of [
      'regular_fn',
      'full_sig_fn',
      'varargs_kwonly_fn',
      'kwonly_only_fn',
      'cyclic_fn',
      'async_fn',
      'gen_fn',
      'agen_fn',
      'builtin_len',
      'bound_method',
      'partial_fn',
    ]) {
      expect(result.byName[fnName]).toMatchObject({
        collectionKind: 'function',
        variablesReference: 0,
      });
    }
    expect(result.byName.regular_fn.value).toBe('ƒ regular_fn(a, b=1)');
    expect(result.byName.full_sig_fn.value).toBe('ƒ full_sig_fn(a, /, b=1, *args, kw=2, **kwargs)');
    expect(result.byName.varargs_kwonly_fn.value).toBe('ƒ varargs_kwonly_fn(*args, kw=1)');
    expect(result.byName.kwonly_only_fn.value).toBe('ƒ kwonly_only_fn(*, kw=1, **kwargs)');
    expect(result.byName.cyclic_fn.value).toBe('ƒ cyclic_fn(x=ƒ cyclic_fn(…))');
    expect(result.byName.async_fn.value).toBe('async ƒ async_fn(url)');
    expect(result.byName.gen_fn.value).toBe('ƒ gen_fn()');
    expect(result.byName.agen_fn.value).toBe('async ƒ agen_fn()');
    expect(result.byName.builtin_len.value).toBe('ƒ len(…)');
    expect(result.byName.bound_method.value).toBe('ƒ method(x, y=2)');
    expect(result.byName.partial_fn.value).toBe('ƒ partial(regular_fn)(…)');
  });

  it('triggers zero side effects on @property, custom descriptors, __getattr__, __repr__, functions/partials, class objects, and overridden containers', () => {
    const result = runPythonHarness<{
      sideEffects: string[];
      fnDefaultPreview: string;
      partialTrickyPreview: string;
      objMembers: Array<Record<string, unknown>>;
      classMembers: Array<Record<string, unknown>>;
      dictMembers: Array<Record<string, unknown>>;
      emptyKeyMembers: Array<Record<string, unknown>>;
      tupleMembers: Array<Record<string, unknown>>;
      frozensetMembers: Array<Record<string, unknown>>;
      slotRich: Record<string, unknown>;
      propRich: Record<string, unknown>;
      descRich: Record<string, unknown>;
      classDescRich: Record<string, unknown>;
      classConstRich: Record<string, unknown>;
      dunderInstRich: Record<string, unknown>;
      dunderClsRich: Record<string, unknown>;
      emptyKeyRich: Record<string, unknown>;
      tupleRich: Record<string, unknown>;
      badSubscriptRich: Record<string, unknown>;
      callExprRich: Record<string, unknown>;
      trailingTokenRich: Record<string, unknown>;
      customDictJson: Record<string, unknown>;
    }>(`
import functools, json, sys, types

handler = eval(sys.stdin.read(), globals())
side_effects = []

class EvilDescriptor:
    def __get__(self, inst, owner=None):
        side_effects.append("descriptor")
        return 999

class SlottedBox:
    __slots__ = ("slot_a", "slot_unset")
    def __init__(self):
        self.slot_a = 123
    @property
    def computed(self):
        side_effects.append("slot_property")
        return "boom"

class TrickyObj:
    CLASS_VAL = 99
    desc = EvilDescriptor()
    def __init__(self):
        object.__setattr__(self, "plain", 10)
        object.__setattr__(self, "__secret__", 123)
    @property
    def dangerous(self):
        side_effects.append("property")
        return "side effect"
    def __getattr__(self, name):
        side_effects.append(f"getattr:{name}")
        return "nope"
    def __getattribute__(self, name):
        side_effects.append(f"getattribute:{name}")
        return object.__getattribute__(self, name)
    def __repr__(self):
        side_effects.append("repr")
        return "TrickyObj()"
    def __str__(self):
        side_effects.append("str")
        return "TrickyObj()"
    def __getitem__(self, key):
        side_effects.append(f"getitem:{key}")
        return 0
    def __call__(self, *a, **kw):
        side_effects.append("call")
        return 0

class SideEffectDict(dict):
    def __len__(self):
        side_effects.append("dict_len")
        return super().__len__()
    def __iter__(self):
        side_effects.append("dict_iter")
        return super().__iter__()
    def __getitem__(self, k):
        side_effects.append(f"dict_getitem:{k}")
        return super().__getitem__(k)

class SideEffectList(list):
    def __len__(self):
        side_effects.append("list_len")
        return super().__len__()
    def __getitem__(self, i):
        side_effects.append(f"list_getitem:{i}")
        return super().__getitem__(i)

d = SideEffectDict([("a", 1), (2, "two"), ((3, 4), "tuple_key")])
empty_key = {"": 42, "ok": 1}
lst = SideEffectList([10, 20])
tup = (11, 22, 33)
tricky = TrickyObj()
TrickyObj.tricky_cls_attr = tricky
slotted = SlottedBox()
dict_with_tricky = {"x": tricky}

def fn_with_tricky_default(x=tricky, *, kw=tricky):
    return x

partial_tricky = functools.partial(tricky)
partial_kw_tricky = functools.partial(fn_with_tricky_default, x=tricky)

class Shell:
    user_ns = {
        "tricky": tricky,
        "TrickyObj": TrickyObj,
        "slotted": slotted,
        "d": d,
        "empty_key": empty_key,
        "lst": lst,
        "tup": tup,
        "dict_with_tricky": dict_with_tricky,
        "s": {1, 2, 3},
        "fs": frozenset(["only"]),
        "fn_with_tricky_default": fn_with_tricky_default,
        "partial_tricky": partial_tricky,
        "partial_kw_tricky": partial_kw_tricky,
    }
    user_ns_hidden = {}
    display_formatter = None

ip_mod = types.ModuleType("IPython")
ip_mod.get_ipython = lambda: Shell()
sys.modules["IPython"] = ip_mod

def call(cmd, args=None):
    r = json.loads(handler(json.dumps({"command": cmd, "arguments": args or {}})))
    assert r["success"] is True, r
    return r["body"]

top = {v["name"]: v for v in call("inspectVariables")["variables"]}
obj_members = call("variables", {"variablesReference": top["tricky"]["variablesReference"]})["variables"]
class_members = call("variables", {"variablesReference": top["TrickyObj"]["variablesReference"]})["variables"]
slotted_members = call("variables", {"variablesReference": top["slotted"]["variablesReference"]})["variables"]
assert any(m["name"] == "slot_a" and m["value"] == "123" for m in slotted_members)
assert any(m["name"] == "computed" and m["entryKind"] == "getter" for m in slotted_members)

dict_members = call("variables", {"variablesReference": top["d"]["variablesReference"]})["variables"]
empty_key_members = call("variables", {"variablesReference": top["empty_key"]["variablesReference"]})["variables"]
list_members = call("variables", {"variablesReference": top["lst"]["variablesReference"]})["variables"]
assert len(list_members) == 2
tuple_members = call("variables", {"variablesReference": top["tup"]["variablesReference"]})["variables"]
set_members = call("variables", {"variablesReference": top["s"]["variablesReference"]})["variables"]
assert all("evaluateName" not in m for m in set_members)
frozenset_members = call("variables", {"variablesReference": top["fs"]["variablesReference"]})["variables"]

slot_rich = call("richInspectVariables", {"variableName": "slotted.slot_a"})
prop_rich = call("richInspectVariables", {"variableName": "tricky.dangerous"})
desc_rich = call("richInspectVariables", {"variableName": "tricky.desc"})
class_desc_rich = call("richInspectVariables", {"variableName": "TrickyObj.desc"})
class_const_rich = call("richInspectVariables", {"variableName": "TrickyObj.CLASS_VAL"})
dunder_inst_rich = call("richInspectVariables", {"variableName": "tricky.__secret__"})
dunder_cls_rich = call("richInspectVariables", {"variableName": "TrickyObj.__module__"})
empty_key_rich = call("richInspectVariables", {"variableName": "empty_key['']"})
tuple_rich = call("richInspectVariables", {"variableName": "tup[1]"})
bad_sub_rich = call("richInspectVariables", {"variableName": "tricky[0]"})
call_expr_rich = call("richInspectVariables", {"variableName": "tricky.plain()"})
trailing_rich = call("richInspectVariables", {"variableName": "lst[0] + 1"})
custom_dict_json = call("richInspectVariables", {"variableName": "dict_with_tricky"})

print(json.dumps({
    "sideEffects": side_effects,
    "fnDefaultPreview": top["fn_with_tricky_default"]["value"],
    "partialTrickyPreview": top["partial_tricky"]["value"],
    "objMembers": obj_members,
    "classMembers": class_members,
    "dictMembers": dict_members,
    "emptyKeyMembers": empty_key_members,
    "tupleMembers": tuple_members,
    "frozensetMembers": frozenset_members,
    "slotRich": slot_rich,
    "propRich": prop_rich,
    "descRich": desc_rich,
    "classDescRich": class_desc_rich,
    "classConstRich": class_const_rich,
    "dunderInstRich": dunder_inst_rich,
    "dunderClsRich": dunder_cls_rich,
    "emptyKeyRich": empty_key_rich,
    "tupleRich": tuple_rich,
    "badSubscriptRich": bad_sub_rich,
    "callExprRich": call_expr_rich,
    "trailingTokenRich": trailing_rich,
    "customDictJson": custom_dict_json,
}))
`);

    expect(result.sideEffects).toEqual([]);
    expect(result.fnDefaultPreview).toBe(
      'ƒ fn_with_tricky_default(x=<TrickyObj>, *, kw=<TrickyObj>)',
    );
    expect(result.partialTrickyPreview).toBe('ƒ partial(TrickyObj)(…)');

    expect(result.objMembers).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          name: 'plain',
          value: '10',
          entryKind: 'property',
          evaluateName: 'tricky.plain',
        }),
        expect.objectContaining({
          name: 'dangerous',
          entryKind: 'getter',
          variablesReference: 0,
        }),
        expect.objectContaining({
          name: 'desc',
          entryKind: 'getter',
          variablesReference: 0,
        }),
      ]),
    );
    for (const g of result.objMembers.filter(m => m.entryKind === 'getter')) {
      expect(g.evaluateName).toBeUndefined();
    }

    // Class-object expansion treats custom descriptors as getters without evaluateName and exposes plain class attrs.
    expect(result.classMembers).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          name: 'CLASS_VAL',
          value: '99',
          entryKind: 'property',
          evaluateName: 'TrickyObj.CLASS_VAL',
        }),
        expect.objectContaining({
          name: 'desc',
          entryKind: 'getter',
          variablesReference: 0,
        }),
        expect.objectContaining({
          name: 'dangerous',
          entryKind: 'getter',
          variablesReference: 0,
        }),
      ]),
    );
    for (const g of result.classMembers.filter(m => m.entryKind === 'getter')) {
      expect(g.evaluateName).toBeUndefined();
    }

    // Dict preserves string, primitive, tuple, and empty-string keys cleanly.
    expect(result.dictMembers).toEqual([
      expect.objectContaining({ name: 'a', entryKind: 'property', evaluateName: "d['a']" }),
      expect.objectContaining({ name: '2', entryKind: 'map-entry', evaluateName: 'd[2]' }),
      expect.objectContaining({ name: '(3, 4)', entryKind: 'map-entry-object-key' }),
    ]);
    expect(result.dictMembers[2]!.evaluateName).toBeUndefined();
    expect(result.emptyKeyMembers).toEqual([
      expect.objectContaining({
        name: "''",
        value: '42',
        entryKind: 'property',
        evaluateName: "empty_key['']",
      }),
      expect.objectContaining({
        name: 'ok',
        value: '1',
        entryKind: 'property',
        evaluateName: "empty_key['ok']",
      }),
    ]);
    expect(readVariables({ variables: result.emptyKeyMembers })).toHaveLength(2);

    // Tuple and frozenset slicing work cleanly.
    expect(result.tupleMembers).toEqual([
      expect.objectContaining({ name: '0', value: '11', evaluateName: 'tup[0]' }),
      expect.objectContaining({ name: '1', value: '22', evaluateName: 'tup[1]' }),
      expect.objectContaining({ name: '2', value: '33', evaluateName: 'tup[2]' }),
    ]);
    expect(result.frozensetMembers).toEqual([
      expect.objectContaining({ name: '0', value: "'only'", entryKind: 'index' }),
    ]);
    expect(result.frozensetMembers[0]!.evaluateName).toBeUndefined();

    // Static slot/class/empty-key/tuple lookups resolve without side effects; properties, descriptors, dunders, and expressions return empty.
    expect(result.slotRich).toEqual({ data: { 'text/plain': '123' }, metadata: {} });
    expect(result.classConstRich).toEqual({ data: { 'text/plain': '99' }, metadata: {} });
    expect(result.emptyKeyRich).toEqual({ data: { 'text/plain': '42' }, metadata: {} });
    expect(result.tupleRich).toEqual({ data: { 'text/plain': '22' }, metadata: {} });
    expect(result.propRich).toEqual({ data: {}, metadata: {} });
    expect(result.descRich).toEqual({ data: {}, metadata: {} });
    expect(result.classDescRich).toEqual({ data: {}, metadata: {} });
    expect(result.dunderInstRich).toEqual({ data: {}, metadata: {} });
    expect(result.dunderClsRich).toEqual({ data: {}, metadata: {} });
    expect(result.badSubscriptRich).toEqual({ data: {}, metadata: {} });
    expect(result.callExprRich).toEqual({ data: {}, metadata: {} });
    expect(result.trailingTokenRich).toEqual({ data: {}, metadata: {} });
    expect(result.customDictJson.data).not.toHaveProperty('application/json');
  });

  it('enforces paging/MAX_PAGE_SIZE, filter, query, key/value sorting (missing last), MAX_SCAN cap, JSON bounds/cycles, and 4-snapshot ref ring', () => {
    const result = runPythonHarness<{
      page1: Record<string, unknown>;
      clampedPageLen: number;
      wrongFilterList: Record<string, unknown>;
      wrongFilterDict: Record<string, unknown>;
      filtered: Record<string, unknown>;
      keyAsc: string[];
      valAsc: string[];
      valDesc: string[];
      bigTruncated: Record<string, unknown>;
      pastScanCap: Record<string, unknown>;
      survives3: number;
      evictedOn4th: Record<string, unknown>;
      childSurvivesInActiveSnap: number;
      overNodesJson: Record<string, unknown>;
      overBytesJson: Record<string, unknown>;
      cyclicDictJson: Record<string, unknown>;
      cyclicListJson: Record<string, unknown>;
    }>(`
import json, sys, types

handler = eval(sys.stdin.read(), globals())

class WithProp:
    def __init__(self):
        self.a = 10
        self.b = None
        self.c = -5
        self.d = float("nan")
        self.e = float("inf")
        self.f = "zeta"
    @property
    def g(self):
        return 999

cyc_dict = {}
cyc_dict["self"] = cyc_dict
cyc_list = []
cyc_list.append(cyc_list)

class Shell:
    user_ns = {
        "nums": list(range(120)),
        "keys": {"k10": 2, "k2": 10, "k1": 5},
        "mixed": WithProp(),
        "big": list(range(10050)),
        "nested": {"inner": [1, 2, 3]},
        "many_nodes": list(range(2500)),
        "big_bytes": {"blob": "a" * 105000},
        "cyc_dict": cyc_dict,
        "cyc_list": cyc_list,
    }
    user_ns_hidden = {}
    display_formatter = None

ip_mod = types.ModuleType("IPython")
ip_mod.get_ipython = lambda: Shell()
sys.modules["IPython"] = ip_mod

def call(cmd, args=None):
    r = json.loads(handler(json.dumps({"command": cmd, "arguments": args or {}})))
    assert r["success"] is True, r
    return r["body"]

top = {v["name"]: v for v in call("inspectVariables")["variables"]}
nums_ref = top["nums"]["variablesReference"]
keys_ref = top["keys"]["variablesReference"]
mixed_ref = top["mixed"]["variablesReference"]
big_ref = top["big"]["variablesReference"]
nested_ref = top["nested"]["variablesReference"]

page1 = call("variables", {"variablesReference": nums_ref, "start": 50, "count": 25})
clamped_page_len = len(call("variables", {"variablesReference": big_ref, "start": 0, "count": 1500})["variables"])
wrong_filter_list = call("variables", {"variablesReference": nums_ref, "filter": "named"})
wrong_filter_dict = call("variables", {"variablesReference": keys_ref, "filter": "indexed"})
filtered = call("variables", {"variablesReference": keys_ref, "query": "K1"})
key_asc = [v["name"] for v in call("variables", {"variablesReference": keys_ref, "sortBy": "key", "sortDir": "asc"})["variables"]]
val_asc = [v["name"] for v in call("variables", {"variablesReference": mixed_ref, "sortBy": "value", "sortDir": "asc"})["variables"]]
val_desc = [v["name"] for v in call("variables", {"variablesReference": mixed_ref, "sortBy": "value", "sortDir": "desc"})["variables"]]
big_truncated = call("variables", {"variablesReference": big_ref, "query": "999", "start": 0, "count": 5})
# Item 10025 is strictly beyond MAX_SCAN (10000), proving scanning actually stops at MAX_SCAN.
past_scan_cap = call("variables", {"variablesReference": big_ref, "query": "10025", "start": 0, "count": 5})

# Ref ring: 3 refreshes keep snapshot #1 alive; expanding child during snap #4 registers child in snap #4;
# 4th refresh evicts snapshot #1 while the child from snap #4 stays alive!
call("inspectVariables")  # snap 2
call("inspectVariables")  # snap 3
call("inspectVariables")  # snap 4
survives_3 = len(call("variables", {"variablesReference": nums_ref, "start": 0, "count": 5})["variables"])
inner_ref = call("variables", {"variablesReference": nested_ref})["variables"][0]["variablesReference"]
call("inspectVariables")  # snap 5 -> evicts snap 1!
evicted_on_4th = call("variables", {"variablesReference": nums_ref, "start": 0, "count": 5})
child_survives = len(call("variables", {"variablesReference": inner_ref})["variables"])

print(json.dumps({
    "page1": page1,
    "clampedPageLen": clamped_page_len,
    "wrongFilterList": wrong_filter_list,
    "wrongFilterDict": wrong_filter_dict,
    "filtered": filtered,
    "keyAsc": key_asc,
    "valAsc": val_asc,
    "valDesc": val_desc,
    "bigTruncated": big_truncated,
    "pastScanCap": past_scan_cap,
    "survives3": survives_3,
    "evictedOn4th": evicted_on_4th,
    "childSurvivesInActiveSnap": child_survives,
    "overNodesJson": call("richInspectVariables", {"variableName": "many_nodes"}),
    "overBytesJson": call("richInspectVariables", {"variableName": "big_bytes"}),
    "cyclicDictJson": call("richInspectVariables", {"variableName": "cyc_dict"}),
    "cyclicListJson": call("richInspectVariables", {"variableName": "cyc_list"}),
}))
`);

    expect(result.page1.total).toBe(120);
    expect(result.page1.totalMatched).toBe(120);
    expect((result.page1.variables as Array<{ name: string }>)[0]!.name).toBe('50');
    expect(result.page1.variables as unknown[]).toHaveLength(25);
    expect(result.clampedPageLen).toBe(1000);

    expect(result.wrongFilterList).toEqual({ variables: [], total: 0, totalMatched: 0 });
    expect(result.wrongFilterDict).toEqual({ variables: [], total: 0, totalMatched: 0 });

    expect(result.filtered.total).toBe(3);
    expect(result.filtered.totalMatched).toBe(2);
    expect((result.filtered.variables as Array<{ name: string }>).map(v => v.name)).toEqual([
      'k10',
      'k1',
    ]);

    expect(result.keyAsc).toEqual(['k1', 'k2', 'k10']);
    expect(result.valAsc).toEqual(['c', 'a', 'e', 'f', 'b', 'd', 'g']);
    expect(result.valDesc).toEqual(['f', 'e', 'a', 'c', 'b', 'd', 'g']);

    expect(result.bigTruncated.total).toBe(10050);
    expect(result.bigTruncated.truncated).toBe(true);
    expect((result.bigTruncated.variables as unknown[]).length).toBe(5);
    expect(result.pastScanCap).toEqual({
      variables: [],
      total: 10050,
      totalMatched: 0,
      truncated: true,
    });

    expect(result.survives3).toBe(5);
    expect(result.evictedOn4th).toEqual({ variables: [] });
    expect(result.childSurvivesInActiveSnap).toBe(3);

    expect(result.overNodesJson.data).not.toHaveProperty('application/json');
    expect(result.overBytesJson.data).not.toHaveProperty('application/json');
    expect(result.cyclicDictJson.data).not.toHaveProperty('application/json');
    expect(result.cyclicListJson.data).not.toHaveProperty('application/json');
  });

  it('inspects numpy ndarrays, pandas DataFrames/Series, DataResource row/col caps, deep metadata safety, and richInspectVariables path + formatter', () => {
    const result = runPythonHarness<{
      dfVar: Record<string, unknown>;
      dfCols: Array<Record<string, unknown>>;
      serVar: Record<string, unknown>;
      serEntries: Array<Record<string, unknown>>;
      arr1d: Record<string, unknown>;
      arr1dEntries: Array<Record<string, unknown>>;
      arr0d: Record<string, unknown>;
      dfRich: Record<string, unknown>;
      wideDfFieldCount: number;
      wideDfRowKeyCount: number;
      dfColRich: Record<string, unknown>;
      arr1dItemRich: Record<string, unknown>;
      serItemRich: Record<string, unknown>;
      escapedKeyRich: Record<string, unknown>;
      pngRich: Record<string, unknown>;
      deepMetaRich: Record<string, unknown>;
      jsonRich: Record<string, unknown>;
      unsupported: Record<string, unknown>;
    }>(`
import json, math, sys, types

handler = eval(sys.stdin.read(), globals())

# Minimal faithful numpy + pandas stand-ins in sys.modules
np_mod = types.ModuleType("numpy")
class FakeGeneric:
    def __init__(self, v):
        self._v = v
    def item(self):
        return self._v
class FakeBool(FakeGeneric):
    pass
class FakeNdArray:
    def __init__(self, data, shape, dtype):
        self._data = data
        self.shape = shape
        self.ndim = len(shape)
        self.dtype = dtype
    def item(self):
        return self._data
    def __getitem__(self, i):
        return self._data[i]
np_mod.ndarray = FakeNdArray
np_mod.generic = FakeGeneric
sys.modules["numpy"] = np_mod

pd_mod = types.ModuleType("pandas")
class FakeIloc1D:
    def __init__(self, vals):
        self._vals = vals
    def __getitem__(self, i):
        return self._vals[i]
class FakeSeries:
    def __init__(self, vals, dtype="int64", index=None):
        self._vals = vals
        self.dtype = dtype
        self.index = index if index is not None else list(range(len(vals)))
        self.iloc = FakeIloc1D(vals)
    def __len__(self):
        return len(self._vals)
class FakeIloc2D:
    def __init__(self, cols_data, dtypes):
        self._cols = cols_data
        self._dtypes = dtypes
    def __getitem__(self, key):
        r, c = key
        if isinstance(r, slice):
            return FakeSeries(self._cols[c][r], dtype=self._dtypes[c])
        return self._cols[c][r]
class FakeDataFrame:
    def __init__(self, columns, cols_data, dtypes):
        self.columns = columns
        self._cols_data = cols_data
        nrows = len(cols_data[0]) if cols_data else 0
        self.shape = (nrows, len(columns))
        self.dtypes = FakeSeries(dtypes, dtype="object")
        self.iloc = FakeIloc2D(cols_data, dtypes)
    def __getitem__(self, col):
        idx = self.columns.index(col)
        return FakeSeries(self._cols_data[idx], dtype=self.dtypes.iloc[idx])
pd_mod.DataFrame = FakeDataFrame
pd_mod.Series = FakeSeries
pd_mod.isna = lambda v: FakeBool(isinstance(v, float) and math.isnan(v))
sys.modules["pandas"] = pd_mod

df = FakeDataFrame(
    ["id", "score", "score"],
    [
        list(range(250)),
        [float("nan") if i == 1 else float(i) * 1.5 for i in range(250)],
        [f"r{i}" for i in range(250)],
    ],
    ["int64", "float64", "object"],
)
wide_df = FakeDataFrame(
    [f"c{i}" for i in range(55)],
    [[i] for i in range(55)],
    ["int64"] * 55,
)
ser = FakeSeries([10, 20, 30], dtype="int64", index=["x", "y", "z"])
arr1d = FakeNdArray([FakeGeneric(1), FakeGeneric(2)], (2,), "int64")
arr0d = FakeNdArray(42, (), "int64")

class Img:
    pass
img = Img()

class BadStr:
    def __str__(self):
        raise RuntimeError("boom")

deep_meta = BadStr()
for _ in range(16):
    deep_meta = [deep_meta]

class DeepObj:
    pass
deep_obj = DeepObj()

class FakeFormatter:
    def format(self, obj):
        if obj is df:
            return ({"text/html": ["<table>", "df", "</table>"], "text/plain": "df_plain"}, {"text/html": {"isolated": False}})
        if obj is img:
            return ({"image/png": b"\\x89PNG\\r\\n", "text/plain": "<Img>"}, {})
        if obj is deep_obj:
            return ({"text/plain": "deep"}, {"nested": deep_meta})
        if isinstance(obj, FakeGeneric):
            return ({"text/plain": f"np:{obj.item()}"}, {})
        if isinstance(obj, FakeSeries):
            return ({"text/plain": f"series:{len(obj)}"}, {})
        return ({"text/plain": f"fmt:{obj!r}"}, {})

class Shell:
    user_ns = {
        "df": df,
        "wide_df": wide_df,
        "ser": ser,
        "arr1d": arr1d,
        "arr0d": arr0d,
        "img": img,
        "deep_obj": deep_obj,
        "nested": {"a.b[0]": {"o'k": [100, 200]}},
        "payload": {"ok": True, "vals": [1, 2, 3]},
    }
    user_ns_hidden = {}
    display_formatter = FakeFormatter()

ip_mod = types.ModuleType("IPython")
ip_mod.get_ipython = lambda: Shell()
sys.modules["IPython"] = ip_mod

def call(cmd, args=None):
    return json.loads(handler(json.dumps({"command": cmd, "arguments": args or {}})))

top = {v["name"]: v for v in call("inspectVariables")["body"]["variables"]}
df_cols = call("variables", {"variablesReference": top["df"]["variablesReference"]})["body"]["variables"]
ser_entries = call("variables", {"variablesReference": top["ser"]["variablesReference"]})["body"]["variables"]
arr1d_entries = call("variables", {"variablesReference": top["arr1d"]["variablesReference"]})["body"]["variables"]
wide_rich = call("richInspectVariables", {"variableName": "wide_df"})["body"]["data"]["application/vnd.dataresource+json"]

print(json.dumps({
    "dfVar": top["df"],
    "dfCols": df_cols,
    "serVar": top["ser"],
    "serEntries": ser_entries,
    "arr1d": top["arr1d"],
    "arr1dEntries": arr1d_entries,
    "arr0d": top["arr0d"],
    "dfRich": call("richInspectVariables", {"variableName": "df"})["body"],
    "wideDfFieldCount": len(wide_rich["schema"]["fields"]),
    "wideDfRowKeyCount": len(wide_rich["data"][0]),
    "dfColRich": call("richInspectVariables", {"variableName": "df['id']"})["body"],
    "arr1dItemRich": call("richInspectVariables", {"variableName": "arr1d[1]"})["body"],
    "serItemRich": call("richInspectVariables", {"variableName": "ser.iloc[1]"})["body"],
    "escapedKeyRich": call("richInspectVariables", {"variableName": "nested[\\"a.b[0]\\"]['o\\\\'k'][-1]"})["body"],
    "pngRich": call("richInspectVariables", {"variableName": "img"})["body"],
    "deepMetaRich": call("richInspectVariables", {"variableName": "deep_obj"})["body"],
    "jsonRich": call("richInspectVariables", {"variableName": "payload"})["body"],
    "unsupported": call("setBreakpoints", {}),
}))
`);

    expect(result.dfVar).toMatchObject({
      type: 'DataFrame',
      collectionKind: 'table',
      namedVariables: 3,
      value: '250 × 3 [id, score, score]',
    });
    expect(result.dfCols).toEqual([
      expect.objectContaining({
        name: 'id',
        type: 'int64',
        entryKind: 'column',
        evaluateName: "df['id']",
      }),
      expect.objectContaining({ name: 'score', type: 'float64', entryKind: 'column' }),
      expect.objectContaining({ name: 'score', type: 'object', entryKind: 'column' }),
    ]);
    expect(result.dfCols[1]!.evaluateName).toBeUndefined();
    expect(result.dfCols[2]!.evaluateName).toBeUndefined();

    expect(result.serVar).toMatchObject({
      type: 'Series',
      collectionKind: 'array',
      indexedVariables: 3,
    });
    expect(result.serEntries).toEqual([
      expect.objectContaining({ name: 'x', value: '10', evaluateName: 'ser.iloc[0]' }),
      expect.objectContaining({ name: 'y', value: '20', evaluateName: 'ser.iloc[1]' }),
      expect.objectContaining({ name: 'z', value: '30', evaluateName: 'ser.iloc[2]' }),
    ]);

    expect(result.arr1d).toMatchObject({
      type: 'ndarray',
      collectionKind: 'typedarray',
      indexedVariables: 2,
    });
    expect(result.arr1dEntries).toEqual([
      expect.objectContaining({ name: '0', value: '1', evaluateName: 'arr1d[0]' }),
      expect.objectContaining({ name: '1', value: '2', evaluateName: 'arr1d[1]' }),
    ]);
    expect(result.arr0d).toMatchObject({
      type: 'ndarray',
      collectionKind: 'primitive',
      variablesReference: 0,
    });

    // DataFrame richInspect synthesizes bounded DataResource with disambiguated duplicate columns, NaN -> null, and MAX_DF_COLS = 50 cap.
    const dfData = result.dfRich.data as Record<string, unknown>;
    expect(dfData['text/html']).toBe('<table>df</table>');
    const tableRes = dfData['application/vnd.dataresource+json'] as {
      schema: { fields: Array<{ name: string; type: string }> };
      data: Array<Record<string, unknown>>;
      ganymede: { rows: number; shown: number };
    };
    expect(tableRes.schema.fields).toEqual([
      { name: 'id', type: 'integer' },
      { name: 'score', type: 'number' },
      { name: 'score (2)', type: 'string' },
    ]);
    expect(tableRes.ganymede).toEqual({ rows: 250, shown: 200 });
    expect(tableRes.data).toHaveLength(200);
    expect(tableRes.data[1]).toEqual({ id: 1, score: null, 'score (2)': 'r1' });
    expect(result.wideDfFieldCount).toBe(50);
    expect(result.wideDfRowKeyCount).toBe(50);

    expect(result.dfColRich).toEqual({ data: { 'text/plain': 'series:250' }, metadata: {} });
    expect(result.arr1dItemRich).toEqual({ data: { 'text/plain': 'np:2' }, metadata: {} });
    expect(result.serItemRich).toEqual({ data: { 'text/plain': 'fmt:20' }, metadata: {} });
    expect(result.escapedKeyRich).toEqual({ data: { 'text/plain': 'fmt:200' }, metadata: {} });
    expect((result.pngRich.data as Record<string, unknown>)['image/png']).toBe(
      Buffer.from('\x89PNG\r\n', 'latin1').toString('base64'),
    );
    expect(result.deepMetaRich.data).toEqual({ 'text/plain': 'deep' });
    let leaf: unknown = (result.deepMetaRich.metadata as Record<string, unknown>).nested;
    for (let i = 0; i < 16; i += 1) {
      expect(Array.isArray(leaf)).toBe(true);
      leaf = (leaf as unknown[])[0];
    }
    expect(leaf).toBe('<BadStr>');
    expect((result.jsonRich.data as Record<string, unknown>)['application/json']).toEqual({
      ok: true,
      vals: [1, 2, 3],
    });
    expect(result.unsupported).toEqual({
      success: false,
      message: 'Unsupported debug command: setBreakpoints',
    });
  });

  it('exports valid static PYODIDE_DEBUG_INFO flags and non-empty Python source', () => {
    expect(PYODIDE_DEBUG_INFO).toMatchObject({
      isStarted: false,
      richRendering: true,
      supportsVariablePaging: true,
      supportsVariableFilter: true,
      supportsVariableSort: true,
      supportsPureEvaluate: false,
    });
    expect(PYODIDE_INSPECTOR_PYTHON).toContain('def handle_request_json');
  });
});

describe('attachPyodideInspector worker bridge (#1119)', () => {
  it('installs during initGlobals, handles debug messages, reports pre-init/errors, and ignores unrelated messages', async () => {
    const posted: unknown[] = [];
    const scope = new EventTarget() as EventTarget & { postMessage(msg: unknown): void };
    scope.postMessage = msg => posted.push(msg);

    const baseInit = vi.fn(async (_options: unknown) => {});
    const proto = { initGlobals: baseInit };
    attachPyodideInspector(proto, scope);

    // Unrelated messages (e.g. Comlink/coincident) are ignored completely.
    scope.dispatchEvent(new MessageEvent('message', { data: { type: 'APPLY', id: '1' } }));
    expect(posted).toHaveLength(0);

    // Before initGlobals runs, returns a clean failure reply.
    scope.dispatchEvent(
      new MessageEvent('message', {
        data: {
          [PYODIDE_DEBUG_REQUEST_KEY]: { id: 1, command: 'inspectVariables', arguments: {} },
        },
      }),
    );
    expect(posted).toEqual([
      {
        [PYODIDE_DEBUG_REPLY_KEY]: {
          id: 1,
          success: false,
          message: 'Python variable inspector is not initialized.',
        },
      },
    ]);

    // After initGlobals installs the handler, requests dispatch to Python and return parsed replies.
    posted.length = 0;
    const pyHandler = vi.fn((payloadJson: string) => {
      const parsed = JSON.parse(payloadJson) as { command: string };
      if (parsed.command === 'boom') throw new Error('Python blew up');
      return JSON.stringify({ success: true, body: { variables: [{ name: 'x', value: '1' }] } });
    });
    const runPython = vi.fn(() => pyHandler);
    await proto.initGlobals.call({ _pyodide: { runPython } }, { location: '' });
    expect(baseInit).toHaveBeenCalledOnce();
    expect(runPython).toHaveBeenCalledWith(PYODIDE_INSPECTOR_BOOTSTRAP);

    scope.dispatchEvent(
      new MessageEvent('message', {
        data: {
          [PYODIDE_DEBUG_REQUEST_KEY]: { id: 2, command: 'inspectVariables', arguments: {} },
        },
      }),
    );
    expect(posted).toEqual([
      {
        [PYODIDE_DEBUG_REPLY_KEY]: {
          id: 2,
          success: true,
          body: { variables: [{ name: 'x', value: '1' }] },
        },
      },
    ]);

    // Handler exceptions are caught and turned into clean failure replies.
    posted.length = 0;
    scope.dispatchEvent(
      new MessageEvent('message', {
        data: { [PYODIDE_DEBUG_REQUEST_KEY]: { id: 3, command: 'boom', arguments: {} } },
      }),
    );
    expect(posted).toEqual([
      {
        [PYODIDE_DEBUG_REPLY_KEY]: {
          id: 3,
          success: false,
          message: 'Python blew up',
        },
      },
    ]);
  });
});
