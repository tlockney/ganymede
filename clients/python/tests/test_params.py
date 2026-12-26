import pytest

import ganymede


@pytest.mark.parametrize(
    ("text", "want"),
    [
        (None, {}),
        ("", {}),
        ("{}", {}),
        ('{"day":"mon","n":7,"l":[1,null]}', {"day": "mon", "n": 7, "l": [1, None]}),
    ],
)
def test_params(monkeypatch, text, want):
    if text is None:
        monkeypatch.delenv("GANYMEDE_PARAMS", raising=False)
    else:
        monkeypatch.setenv("GANYMEDE_PARAMS", text)
    assert ganymede.params() == want


@pytest.mark.parametrize(
    ("text", "message"),
    [
        ("{", "is not JSON"),
        ('{"a": NaN}', "is not JSON"),
        ("[" * 100_000, "is not JSON"),
        ("[1]", "must be a JSON object"),
        ("7", "must be a JSON object"),
        ("null", "must be a JSON object"),
    ],
)
def test_bad_params(monkeypatch, text, message):
    monkeypatch.setenv("GANYMEDE_PARAMS", text)
    with pytest.raises(ValueError, match=message):
        ganymede.params()


def test_params_are_read_on_each_call_and_are_a_new_dict(monkeypatch):
    monkeypatch.setenv("GANYMEDE_PARAMS", '{"a":[1]}')
    first = ganymede.params()
    first["a"].append(2)
    assert ganymede.params() == {"a": [1]}
    monkeypatch.setenv("GANYMEDE_PARAMS", '{"a":2}')
    assert ganymede.params() == {"a": 2}
