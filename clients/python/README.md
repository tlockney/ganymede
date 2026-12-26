# ganymede-client

Ganymede's kernel protocols for Python: `import ganymede` in ipykernel or
Pyodide.

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

```python
import ganymede

day = ganymede.params().get("day", "mon")  # a run's parameters
ganymede.result("weekday_drop", -0.19)  # a named result
ganymede.table(df, title="Crossings")  # a table that pages
```

Install it from a checkout with `pip install ./clients/python`. It is not on
PyPI. [The Python client](../../docs/python-client.md) has the rest.

To work on it:

```sh
cd clients/python
pip install -e . pytest ipython numpy pandas polars pyarrow
pytest
```
