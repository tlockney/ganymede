//! Expected results: check a run's named results (see [`named_results_of`])
//! against values a person wrote down, within a tolerance (#1161).
//!
//! The expectation is a JSON object:
//!
//! ```json
//! { "tolerance": { "rel": 1e-6, "abs": 1e-9 },
//!   "results": { "m": 1.94, "ci": { "value": [16.46, 25.96], "abs": 1e-3 } } }
//! ```
//!
//! [`parse_expect`] reads it and [`check_results`] compares it with the
//! results a run produced. Both are pure: no I/O, no kernel.
//!
//! [`named_results_of`]: crate::named_results_of

use serde_json::{json, Map, Value};

/// The default relative tolerance, as Python's `math.isclose`.
pub const DEFAULT_REL: f64 = 1e-9;
/// The default absolute tolerance, as Python's `math.isclose`.
pub const DEFAULT_ABS: f64 = 0.0;

/// A comparison tolerance: two numbers match when
/// `|a - e| <= max(abs, rel * max(|a|, |e|))`, as `math.isclose`.
#[derive(Debug, Clone, Copy, PartialEq)]
struct Tolerance {
    rel: f64,
    abs: f64,
}

/// One expected result: its value and its own tolerance.
#[derive(Debug, Clone, PartialEq)]
struct Expected {
    value: Value,
    tol: Tolerance,
}

/// A parsed expectation: the expected values by result name.
#[derive(Debug, Clone, PartialEq)]
pub struct Expectation {
    results: Vec<(String, Expected)>,
}

/// The outcome of [`check_results`].
#[derive(Debug, Clone, PartialEq)]
pub struct Checks {
    /// Whether every listed result was produced and matched.
    pub passed: bool,
    /// The report, `{"passed", "results": {name: {"expected", "actual",
    /// "pass", "reason"?}}, "unlisted": [name]}`. `reason` is `"missing"`
    /// (not produced; `actual` is null) or `"differs"`.
    pub json: Value,
}

/// A tolerance number: finite and not negative.
fn tolerance_number(v: &Value, what: &str) -> Result<f64, String> {
    match v.as_f64() {
        Some(n) if n.is_finite() && n >= 0.0 => Ok(n),
        _ => Err(format!("{what} must be a finite, non-negative number")),
    }
}

/// `{ "rel"?, "abs"? }` over `base`; `what` prefixes errors. Other keys are
/// the caller's to check.
fn tolerance_of(
    obj: &Map<String, Value>,
    base: Tolerance,
    what: &str,
) -> Result<Tolerance, String> {
    let mut tol = base;
    if let Some(v) = obj.get("rel") {
        tol.rel = tolerance_number(v, &format!("{what}.rel"))?;
    }
    if let Some(v) = obj.get("abs") {
        tol.abs = tolerance_number(v, &format!("{what}.abs"))?;
    }
    Ok(tol)
}

/// Whether `obj` is a spec: it has a `"value"` key. Any other key must be
/// `abs` or `rel` (`parse_expect` rejects the rest, so a typo such as
/// `abss` is not taken for a literal object). A literal object that has a
/// `value` key is written `{"value": <object>}`.
fn is_spec(obj: &Map<String, Value>) -> bool {
    obj.contains_key("value")
}

/// Reads an expectation from JSON. Errors say what is wrong, for the person
/// who wrote it.
pub fn parse_expect(v: &Value) -> Result<Expectation, String> {
    let top = v
        .as_object()
        .ok_or("the expectation must be an object with a \"results\" object")?;
    if let Some(k) = top
        .keys()
        .find(|k| !matches!(k.as_str(), "tolerance" | "results"))
    {
        return Err(format!(
            "unknown key {k:?}: expected \"tolerance\" and \"results\""
        ));
    }
    let mut base = Tolerance {
        rel: DEFAULT_REL,
        abs: DEFAULT_ABS,
    };
    match top.get("tolerance") {
        None | Some(Value::Null) => {}
        Some(Value::Object(t)) => {
            if let Some(k) = t.keys().find(|k| !matches!(k.as_str(), "rel" | "abs")) {
                return Err(format!(
                    "tolerance: unknown key {k:?}: use \"rel\" and \"abs\""
                ));
            }
            base = tolerance_of(t, base, "tolerance")?;
        }
        Some(_) => return Err("tolerance must be an object".into()),
    }
    let results = top
        .get("results")
        .ok_or("\"results\" is required")?
        .as_object()
        .ok_or("\"results\" must be an object")?;
    let mut out = Vec::with_capacity(results.len());
    for (name, spec) in results {
        let expected = match spec {
            Value::Object(o) if is_spec(o) => {
                if let Some(k) = o
                    .keys()
                    .find(|k| !matches!(k.as_str(), "value" | "abs" | "rel"))
                {
                    return Err(format!(
                        "results.{name}: unknown key {k:?}: expected `abs` or `rel` beside `value` \
                         (to expect a literal object, write {{\"value\": <object>}})"
                    ));
                }
                Expected {
                    value: o["value"].clone(),
                    tol: tolerance_of(o, base, &format!("results.{name}"))?,
                }
            }
            other => Expected {
                value: other.clone(),
                tol: base,
            },
        };
        out.push((name.clone(), expected));
    }
    Ok(Expectation { results: out })
}

/// Whether `actual` matches `expected`: numbers within the tolerance (an
/// integer equals the same float), arrays of the same length element-wise,
/// objects with the same keys value-wise; strings, booleans and null
/// exactly. A different type never matches.
fn matches(expected: &Value, actual: &Value, tol: Tolerance) -> bool {
    match (expected, actual) {
        (Value::Number(e), Value::Number(a)) => match (e.as_f64(), a.as_f64()) {
            (Some(e), Some(a)) => {
                let diff = (a - e).abs();
                diff <= tol.abs.max(tol.rel * a.abs().max(e.abs()))
            }
            _ => false,
        },
        (Value::Array(e), Value::Array(a)) => {
            e.len() == a.len() && e.iter().zip(a).all(|(e, a)| matches(e, a, tol))
        }
        (Value::Object(e), Value::Object(a)) => {
            e.len() == a.len()
                && e.iter()
                    .all(|(k, e)| a.get(k).is_some_and(|a| matches(e, a, tol)))
        }
        (Value::String(e), Value::String(a)) => e == a,
        (Value::Bool(e), Value::Bool(a)) => e == a,
        (Value::Null, Value::Null) => true,
        _ => false,
    }
}

/// Checks `results` (a run's named results) against `exp`. A listed name
/// that was not produced fails; a produced one that is not listed passes
/// and is reported under `unlisted`.
pub fn check_results(results: &Map<String, Value>, exp: &Expectation) -> Checks {
    let mut passed = true;
    let mut report = Map::new();
    for (name, e) in &exp.results {
        let entry = match results.get(name) {
            None => json!({
                "expected": e.value, "actual": null, "pass": false, "reason": "missing",
            }),
            Some(actual) if matches(&e.value, actual, e.tol) => json!({
                "expected": e.value, "actual": actual, "pass": true,
            }),
            Some(actual) => json!({
                "expected": e.value, "actual": actual, "pass": false, "reason": "differs",
            }),
        };
        passed &= entry["pass"] == true;
        report.insert(name.clone(), entry);
    }
    let mut unlisted: Vec<&String> = results
        .keys()
        .filter(|k| !exp.results.iter().any(|(n, _)| n == *k))
        .collect();
    unlisted.sort();
    Checks {
        passed,
        json: json!({ "passed": passed, "results": report, "unlisted": unlisted }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn exp(v: Value) -> Expectation {
        parse_expect(&v).unwrap()
    }

    fn run(expect: Value, results: Value) -> Checks {
        check_results(results.as_object().unwrap(), &exp(expect))
    }

    #[test]
    fn default_tolerance_is_isclose() {
        let e = json!({"results": {"x": 1.0}});
        assert!(run(e.clone(), json!({"x": 1.0 + 1e-12})).passed);
        assert!(!run(e.clone(), json!({"x": 1.0 + 1e-6})).passed);
        // Integers are numbers: 1 == 1.0.
        assert!(run(e, json!({"x": 1})).passed);
    }

    #[test]
    fn global_abs_catches_float_noise() {
        // numpy-ts gives -9.9e-17 where SymPy shows 0.
        let noisy = json!({"z": -9.9e-17});
        assert!(!run(json!({"results": {"z": 0}}), noisy.clone()).passed);
        let e = json!({"tolerance": {"abs": 1e-12}, "results": {"z": 0}});
        assert!(run(e, noisy).passed);
    }

    #[test]
    fn rel_tolerance() {
        let e = json!({"tolerance": {"rel": 1e-3}, "results": {"x": 1000.0}});
        assert!(run(e.clone(), json!({"x": 1000.9})).passed);
        assert!(!run(e, json!({"x": 1002.0})).passed);
    }

    #[test]
    fn per_key_override_is_independent() {
        let e = json!({
            "tolerance": {"rel": 1e-9, "abs": 1e-12},
            "results": {
                "a": {"value": 10.0, "abs": 0.5},
                "r": {"value": 10.0, "rel": 0.1},
                "g": 10.0,
            }
        });
        // `a` widens abs only: rel stays 1e-9.
        assert!(run(e.clone(), json!({"a": 10.4, "r": 10.0, "g": 10.0})).passed);
        assert!(!run(e.clone(), json!({"a": 10.6, "r": 10.0, "g": 10.0})).passed);
        // `r` widens rel only: abs stays 1e-12 (rel dominates here).
        assert!(run(e.clone(), json!({"a": 10.0, "r": 10.9, "g": 10.0})).passed);
        assert!(!run(e.clone(), json!({"a": 10.0, "r": 12.0, "g": 10.0})).passed);
        // The plain key keeps the defaults.
        assert!(!run(e, json!({"a": 10.0, "r": 10.0, "g": 10.4})).passed);
    }

    #[test]
    fn nested_arrays() {
        let e = json!({"results": {"m": [[1.0, 2.0], [3.0, 4.0]]}});
        assert!(run(e.clone(), json!({"m": [[1, 2], [3, 4.0]]})).passed);
        assert!(!run(e.clone(), json!({"m": [[1, 2], [3, 4.5]]})).passed);
        assert!(!run(e.clone(), json!({"m": [[1, 2], [3]]})).passed);
        assert!(!run(e.clone(), json!({"m": [[1, 2]]})).passed);
        assert!(!run(e, json!({"m": [1, 2, 3, 4]})).passed);
    }

    #[test]
    fn objects_compare_by_key_set() {
        let e = json!({"results": {"o": {"a": 1.0, "b": [2.0]}}});
        assert!(run(e.clone(), json!({"o": {"b": [2], "a": 1}})).passed);
        assert!(!run(e.clone(), json!({"o": {"a": 1}})).passed);
        assert!(!run(e.clone(), json!({"o": {"a": 1, "b": [2], "c": 3}})).passed);
        assert!(!run(e, json!({"o": {"a": 1, "b": [3]}})).passed);
    }

    #[test]
    fn missing_key_fails_and_is_reported() {
        let c = run(json!({"results": {"m": 1.9, "b": 4.7}}), json!({"m": 1.9}));
        assert!(!c.passed);
        assert_eq!(
            c.json["results"]["b"],
            json!({"expected": 4.7, "actual": null, "pass": false, "reason": "missing"})
        );
        assert_eq!(c.json["results"]["m"]["pass"], true);
        assert_eq!(c.json["passed"], false);
    }

    #[test]
    fn unlisted_key_passes_and_is_reported_sorted() {
        let c = run(
            json!({"results": {"m": 1.0}}),
            json!({"zeta": 1, "m": 1.0, "extra": 2}),
        );
        assert!(c.passed);
        assert_eq!(c.json["unlisted"], json!(["extra", "zeta"]));
        assert!(c.json["results"].get("extra").is_none());
    }

    #[test]
    fn produced_null_is_not_missing() {
        let e = json!({"results": {"n": null}});
        let c = run(e.clone(), json!({"n": null}));
        assert!(c.passed);
        assert!(c.json["results"]["n"].get("reason").is_none());
        // Expecting a value, producing null: differs, not missing.
        let c = run(json!({"results": {"n": 1}}), json!({"n": null}));
        assert_eq!(c.json["results"]["n"]["reason"], "differs");
        // Expecting null, not produced: missing.
        let c = run(e, json!({}));
        assert_eq!(c.json["results"]["n"]["reason"], "missing");
    }

    #[test]
    fn strings_bools_null_are_exact() {
        let e = json!({"tolerance": {"abs": 100.0, "rel": 1.0}, "results": {
            "s": "abc", "t": true, "f": false, "n": null}});
        assert!(
            run(
                e.clone(),
                json!({"s": "abc", "t": true, "f": false, "n": null})
            )
            .passed
        );
        assert!(
            !run(
                e.clone(),
                json!({"s": "abd", "t": true, "f": false, "n": null})
            )
            .passed
        );
        assert!(
            !run(
                e.clone(),
                json!({"s": "abc", "t": false, "f": false, "n": null})
            )
            .passed
        );
        assert!(!run(e, json!({"s": "abc", "t": true, "f": false, "n": 0})).passed);
    }

    #[test]
    fn type_mismatch_fails() {
        let tol = json!({"tolerance": {"abs": 100.0}});
        let e = |v: Value| json!({"tolerance": tol["tolerance"], "results": {"x": v}});
        assert!(!run(e(json!(1)), json!({"x": "1"})).passed);
        assert!(!run(e(json!("1")), json!({"x": 1})).passed);
        assert!(!run(e(json!(1)), json!({"x": true})).passed);
        assert!(!run(e(json!(0)), json!({"x": false})).passed);
        assert!(!run(e(json!(1)), json!({"x": [1]})).passed);
        assert!(!run(e(json!([1])), json!({"x": {"0": 1}})).passed);
        assert!(!run(e(json!(0)), json!({"x": null})).passed);
    }

    #[test]
    fn spec_object_detection() {
        // Spec: "value" plus only abs/rel.
        let c = run(
            json!({"results": {"x": {"value": [1.0, 2.0], "abs": 0.1}}}),
            json!({"x": [1.05, 2.0]}),
        );
        assert!(c.passed);
        // The report shows the plain value.
        assert_eq!(c.json["results"]["x"]["expected"], json!([1.0, 2.0]));
        // A bare {"value": v} is a spec too.
        assert!(run(json!({"results": {"x": {"value": 3}}}), json!({"x": 3})).passed);
        // No "value": a literal object, even with abs.
        let e = json!({"results": {"x": {"abs": 1}}});
        assert!(run(e, json!({"x": {"abs": 1}})).passed);
        // A literal object shaped like a spec is wrapped.
        let e = json!({"results": {"x": {"value": {"value": 1, "abs": 2}}}});
        let c = run(e, json!({"x": {"value": 1, "abs": 2}}));
        assert!(c.passed);
        assert_eq!(
            c.json["results"]["x"]["expected"],
            json!({"value": 1, "abs": 2})
        );
    }

    #[test]
    fn spec_with_an_unknown_key_is_an_error() {
        // A typo beside `value` must not become a literal object.
        for spec in [
            json!({"value": 1, "abss": 0.1}),
            json!({"value": 1, "unit": "m"}),
            json!({"value": 1, "abs": 0.1, "tol": 1}),
        ] {
            let e = parse_expect(&json!({"results": {"x": spec}})).unwrap_err();
            assert!(e.contains("results.x"), "{e}");
            assert!(e.contains("expected `abs` or `rel` beside `value`"), "{e}");
        }
    }

    #[test]
    fn tolerance_formula_uses_the_larger_magnitude_and_the_larger_bound() {
        // rel scales with max(|a|, |e|), not |e|: |2 - 1| = 1 <= 0.5 * 2.
        let e = json!({"tolerance": {"rel": 0.5, "abs": 0.0}, "results": {"x": 1.0}});
        assert!(run(e.clone(), json!({"x": 2.0})).passed);
        // Symmetric: expected 2, actual 1 passes too.
        let e2 = json!({"tolerance": {"rel": 0.5, "abs": 0.0}, "results": {"x": 2.0}});
        assert!(run(e2, json!({"x": 1.0})).passed);
        // Just outside: |3 - 1| = 2 > 0.5 * 3.
        assert!(!run(e, json!({"x": 3.0})).passed);

        // abs and rel take the max, not the sum: abs 0.5, rel 0.1 gives a
        // bound of max(0.5, 0.1 * 11.4) = 1.14 < 1.4 (the sum is 1.64).
        let e = json!({"tolerance": {"abs": 0.5, "rel": 0.1}, "results": {"x": 10.0}});
        assert!(!run(e.clone(), json!({"x": 11.4})).passed);
        // rel wins here: bound 1.1 for 11.0.
        assert!(run(e.clone(), json!({"x": 11.0})).passed);
        // abs wins when it is larger than rel * magnitude: near 0 the
        // bound is 0.5 + nothing.
        let e = json!({"tolerance": {"abs": 0.5, "rel": 0.1}, "results": {"x": 0.0}});
        assert!(run(e.clone(), json!({"x": 0.5})).passed);
        assert!(!run(e, json!({"x": 0.6})).passed);
    }

    #[test]
    fn parse_errors() {
        let err = |v: Value| parse_expect(&v).unwrap_err();
        assert!(err(json!({})).contains("results"));
        assert!(err(json!({"tolerance": {"abs": 1}})).contains("results"));
        assert!(err(json!({"results": [1]})).contains("object"));
        assert!(err(json!({"results": 1})).contains("object"));
        assert!(err(json!([1])).contains("object"));
        assert!(err(json!({"result": {}, "results": {}})).contains("result"));
        assert!(err(json!({"results": {}, "tolerance": {"rel": -1}})).contains("tolerance.rel"));
        assert!(err(json!({"results": {}, "tolerance": {"abs": "nan"}})).contains("tolerance.abs"));
        assert!(err(json!({"results": {}, "tolerance": {"abs": null}})).contains("tolerance.abs"));
        assert!(err(json!({"results": {}, "tolerance": {"tol": 1}})).contains("tol"));
        assert!(err(json!({"results": {}, "tolerance": 1})).contains("tolerance"));
        let e = err(json!({"results": {"k": {"value": 1, "abs": -0.5}}}));
        assert!(e.contains("results.k.abs"), "{e}");
        let e = err(json!({"results": {"k": {"value": 1, "rel": "x"}}}));
        assert!(e.contains("results.k.rel"), "{e}");
        // Empty results and tolerance are fine.
        assert!(parse_expect(&json!({"results": {}})).is_ok());
        assert!(parse_expect(&json!({"results": {}, "tolerance": {}})).is_ok());
    }
}
