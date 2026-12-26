"""Ganymede's kernel protocols for Python.

``params()`` reads a run's parameters, ``result()`` publishes a named
result, and ``table()`` shows a table that pages through the kernel. The
protocols are specified in Ganymede's ``docs/kernel-protocols.md``.
"""

from ._params import params
from ._results import result
from ._tables import Table, table

__all__ = ["Table", "params", "result", "table"]
