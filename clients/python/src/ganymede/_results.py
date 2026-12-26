"""The run contract's named results."""

from __future__ import annotations

import json
import math
import sys
from collections.abc import Mapping
from datetime import date, datetime, time, timedelta
from decimal import Decimal
from typing import Any

from ._tables import _duration

RESULT_MIME = "application/vnd.ganymede.result+json"


def _is_missing(value: Any) -> bool:
    """pandas' ``NA`` and ``NaT``."""
    pd = sys.modules.get("pandas")
    return pd is not None and (value is pd.NA or value is pd.NaT)


def _unwrap(value: Any) -> Any:
    """A numpy scalar as the Python value it holds."""
    np = sys.modules.get("numpy")
    if np is None or not isinstance(value, np.generic):
        return value
    # Nanoseconds don't fit datetime: .item() would give a bare integer.
    if isinstance(value, np.datetime64):
        return value.astype("datetime64[us]").item()
    # The same for durations. NaT of either kind is None.
    if isinstance(value, np.timedelta64):
        return value.astype("timedelta64[us]").item()
    unwrapped = value.item()
    # numpy's extended floats have no Python value, and .item() returns them.
    return float(value) if isinstance(unwrapped, np.floating) else unwrapped


def _to_json(value: Any, name: str, seen: set[int]) -> Any:
    value = _unwrap(value)
    if value is None or _is_missing(value):
        return None
    if isinstance(value, bool):
        return bool(value)
    if isinstance(value, int):
        return int(value)
    if isinstance(value, str):
        try:
            value.encode("utf-8")
        except UnicodeEncodeError:
            raise ValueError(f"result {name!r}: a string holds a lone surrogate") from None
        return str(value)
    if isinstance(value, (float, Decimal)):
        number = float(value)
        if not math.isfinite(number):
            raise ValueError(f"result {name!r}: JSON has no NaN or infinity (got {value})")
        if isinstance(value, Decimal) and value == value.to_integral_value():
            return int(value)
        return number
    if isinstance(value, (datetime, date, time)):
        return value.isoformat()
    if isinstance(value, timedelta):
        return _duration(value)
    if isinstance(value, (Mapping, list, tuple, set, frozenset)):
        if id(value) in seen:
            raise ValueError(f"result {name!r}: the value contains itself")
        seen.add(id(value))
        out: Any
        if isinstance(value, Mapping):
            out = {}
            for key, item in value.items():
                key = _unwrap(key)
                if not isinstance(key, (str, int)) or isinstance(key, bool):
                    kind = type(key).__name__
                    raise TypeError(f"result {name!r}: a dict key of type {kind} is not JSON")
                text = _to_json(str(key), name, seen)
                if text in out:
                    raise ValueError(f"result {name!r}: two keys are both {text!r} as JSON")
                out[text] = _to_json(item, name, seen)
        else:
            out = [_to_json(item, name, seen) for item in value]
        seen.discard(id(value))
        return out
    kind = f"{type(value).__module__}.{type(value).__qualname__}"
    raise TypeError(f"result {name!r}: a value of type {kind} is not JSON")


def _publish(bundle: dict[str, Any]) -> None:
    # Without a shell, publishing would create one, which replaces __main__.
    shell = sys.modules.get("IPython.core.interactiveshell")
    if shell is None or not shell.InteractiveShell.initialized():
        print(bundle["text/plain"])
        return
    from IPython.display import publish_display_data

    publish_display_data(bundle)


def result(name: str, value: Any = None) -> None:
    """Publish a named result, which the run's caller reads as JSON.

    numpy and pandas scalars, ``datetime``, ``date``, ``time`` and
    ``timedelta`` (as ISO 8601), ``Decimal``, and sets and tuples (as
    lists) are accepted beside JSON's own types. A duration is written as
    ``table()`` writes it, such as ``P1DT2H``, to the microsecond; NaT is
    null. The last value published under a name wins.

    Raises:
        TypeError: ``name`` isn't a string, or a value has no JSON form.
        ValueError: ``name`` is empty, a number is NaN or infinite, or a
            string holds a lone surrogate.
    """
    if not isinstance(name, str):
        raise TypeError("ganymede.result: name must be a non-empty string")
    if name == "":
        raise ValueError("ganymede.result: name must be a non-empty string")
    name = _to_json(name, name, set())
    data = _to_json(value, name, set())
    text = json.dumps(data, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
    _publish({RESULT_MIME: {"name": name, "value": data}, "text/plain": f"{name} = {text}"})
