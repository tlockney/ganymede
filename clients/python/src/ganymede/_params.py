"""The run contract's parameters (``GANYMEDE_PARAMS``)."""

from __future__ import annotations

import json
import os
from typing import Any

_EXAMPLE = '{"counter": "Fremont"}'


def _no_constant(name: str) -> Any:
    raise ValueError(f"{name} is not a JSON value")


def params() -> dict[str, Any]:
    """The parameters of this run, as a new dict on each call.

    A server sets ``GANYMEDE_PARAMS`` when it starts a kernel for a run.
    The variable is read when you call this, not when the package is
    imported. A missing or empty variable is ``{}``.

    Raises:
        ValueError: the variable isn't JSON, or isn't a JSON object.
    """
    text = os.environ.get("GANYMEDE_PARAMS", "")
    if text == "":
        return {}
    try:
        value = json.loads(text, parse_constant=_no_constant)
    except (ValueError, RecursionError) as err:
        raise ValueError(f"GANYMEDE_PARAMS is not JSON: {err}") from err
    if not isinstance(value, dict):
        raise ValueError(f"GANYMEDE_PARAMS must be a JSON object, such as {_EXAMPLE}")
    return value
