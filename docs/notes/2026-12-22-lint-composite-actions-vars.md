## 2026-12-22, Composite-action lint catches every vars form (#1215)

`scripts/lint-composite-actions.sh` now reports `vars['X']` and `toJSON(vars)` in an `if:` written without `${{ }}`: it wraps such an `if:` in one before looking for the `secrets` and `vars` contexts, which replaces the empty `config-variables` list it gave actionlint to catch `vars.X` there. It also no longer reports a name inside a string literal, such as `hashFiles('secrets.json')`, by treating each single-quoted literal in an expression as one unit.
