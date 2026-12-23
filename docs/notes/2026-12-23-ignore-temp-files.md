## 2026-12-23, Ignore .DS_Store and .ipynb_checkpoints (#1230)

The root `.gitignore` now covers `.DS_Store`, `._.DS_Store` and
`.ipynb_checkpoints/`. A pattern with no slash before its last
character already matches in every folder, so none needs a `**/` form.
