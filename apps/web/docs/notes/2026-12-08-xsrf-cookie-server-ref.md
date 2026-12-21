## 2026-12-08, This Mac windows refused saves after the XSRF cookie expired (#1295)

A Mac "This Mac" window failed Open Sample Notebook with "Couldn't copy the
sample: '_xsrf' argument missing from POST", and every other save or copy
from a machine window would have failed the same way. A machine window's page
sends no token, so the embedded server checks the `_xsrf` cookie against
`X-XSRFToken`. That cookie lasts 30 days and was only set on a full page
answer; once it expired, the WebView revalidated its cached page, got a 304,
and the cookie never came back. ganymede#1107 (merged as `949bfd6`, not
released yet) answers such a page in full and sends `Cache-Control: no-cache`
on pages. This moves `GANYMEDE_REF` to that commit, so the next ui release
needs a ganymede release first.
