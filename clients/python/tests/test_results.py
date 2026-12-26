import json
from datetime import date, datetime, time, timezone
from decimal import Decimal

import numpy as np
import pandas as pd
import pytest
from IPython import display
from IPython.core.interactiveshell import InteractiveShell

import ganymede

MIME = "application/vnd.ganymede.result+json"


@pytest.fixture
def published(monkeypatch):
    out = []
    monkeypatch.setattr(display, "publish_display_data", out.append)
    monkeypatch.setattr(InteractiveShell, "initialized", lambda: True)
    return out


@pytest.mark.parametrize(
    ("value", "want"),
    [
        (None, None),
        (True, True),
        (-0.19, -0.19),
        (2**70, 2**70),
        ("a", "a"),
        ([1, (2, 3)], [1, [2, 3]]),
        ({4}, [4]),
        (frozenset(), []),
        ({"a": {"b": 1}, 2: 3, np.int64(5): 6}, {"a": {"b": 1}, "2": 3, "5": 6}),
        (np.int64(3), 3),
        (np.float32(0.5), 0.5),
        (np.bool_(True), True),
        (np.str_("s"), "s"),
        (np.datetime64("2020-01-02T03:04:05.000000006"), "2020-01-02T03:04:05"),
        (pd.Series([1]).iloc[0], 1),
        (pd.NA, None),
        (pd.NaT, None),
        (pd.Timestamp("2020-01-02 03:04"), "2020-01-02T03:04:00"),
        (date(2020, 1, 2), "2020-01-02"),
        (datetime(2020, 1, 2, 3, tzinfo=timezone.utc), "2020-01-02T03:00:00+00:00"),
        (time(3, 4, 5), "03:04:05"),
        (Decimal("1.50"), 1.5),
        (Decimal("12345678901234567890"), 12345678901234567890),
    ],
)
def test_result_values(published, value, want):
    ganymede.result("n", value)
    (bundle,) = published
    assert bundle[MIME] == {"name": "n", "value": want}
    assert bundle["text/plain"] == "n = " + json.dumps(want, separators=(",", ":"))


def test_result_without_a_value_is_null(published):
    ganymede.result("done")
    assert published[0][MIME]["value"] is None


def cycle():
    out = []
    out.append(out)
    return out


@pytest.mark.parametrize(
    ("value", "error", "message"),
    [
        (float("nan"), ValueError, "'n': JSON has no NaN"),
        (float("-inf"), ValueError, "'n': JSON has no NaN"),
        ([np.float64("inf")], ValueError, "'n': JSON has no NaN"),
        (Decimal("NaN"), ValueError, "'n': JSON has no NaN"),
        ("\ud800", ValueError, "lone surrogate"),
        (cycle(), ValueError, "contains itself"),
        ({1: 1, "1": 2}, ValueError, "two keys"),
        ({(1,): 1}, TypeError, "dict key of type tuple"),
        (object(), TypeError, "builtins.object"),
        (np.array([1]), TypeError, "numpy.ndarray"),
    ],
)
def test_result_refuses(published, value, error, message):
    with pytest.raises(error, match=message):
        ganymede.result("n", value)
    assert published == []


@pytest.mark.parametrize(("name", "error"), [("", ValueError), (1, TypeError), (None, TypeError)])
def test_result_name(published, name, error):
    with pytest.raises(error, match="non-empty string"):
        ganymede.result(name, 1)
    assert published == []


def test_a_name_with_a_lone_surrogate_is_refused(published):
    with pytest.raises(ValueError, match="lone surrogate"):
        ganymede.result("a\ud800", 1)
    assert published == []
