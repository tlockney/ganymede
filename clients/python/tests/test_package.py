import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

WITHOUT = """
import sys
for name in ("IPython", "pandas", "numpy", "polars", "pyarrow"):
    sys.modules[name] = None  # importing it now fails
import os, ganymede
os.environ["GANYMEDE_PARAMS"] = '{"a":1}'
assert ganymede.params() == {"a": 1}
ganymede.result("n", [1])
for name in ("IPython", "pandas", "numpy", "polars", "pyarrow"):
    del sys.modules[name]
t = ganymede.table([{"a": 1}])
print(repr(t).splitlines()[0])
assert not {"pandas", "numpy", "polars", "pyarrow"} & set(sys.modules)
"""


def test_imports_with_neither_ipython_nor_pandas():
    out = subprocess.run(
        [sys.executable, "-c", WITHOUT], capture_output=True, text=True, check=True
    ).stdout
    assert out == "n = [1]\nTable (1 row, 1 column)\n"


SCRIPT = """
import sys
import IPython
from IPython.core.interactiveshell import InteractiveShell
import ganymede

main = sys.modules["__main__"]
ganymede.params()
ganymede.result("n", 1)
print(repr(ganymede.table([{"a": 1}, {"a": 2}], limit=1)).splitlines()[0])
assert not InteractiveShell.initialized()
assert sys.modules["__main__"] is main
"""


def test_a_script_with_ipython_prints_and_makes_no_shell(tmp_path):
    script = tmp_path / "script.py"
    script.write_text(SCRIPT)
    out = subprocess.run(
        [sys.executable, str(script)], capture_output=True, text=True, check=True
    ).stdout
    assert out == "n = 1\nTable (2 rows, 1 column; 1 shown)\n"


def version(path, table):
    text = path.read_text()
    section = text.split(f"[{table}]\n", 1)[1].split("\n[", 1)[0]
    return re.search(r'^version = "(.*)"$', section, re.M)[1]


def test_the_version_is_the_workspace_version():
    workspace = ROOT.parents[1] / "Cargo.toml"
    assert version(ROOT / "pyproject.toml", "project") == version(workspace, "workspace.package")
