## 2027-01-02, a regex after a keyword in the agent's replies (#1642)

While a reply is being written, the Apple apps close what is still open so
the embedded HTML, CSS or SQL gets colors. That pass read the `/` in
``return /`/`` as a division, so the backtick opened a string and a later
open template stayed uncolored. A `/` after `return`, `typeof`, `in` and the
other keywords an expression follows now starts a regex when a `/` that
isn't a tag's ends it on the same line, unless the word is a
property or private name. Tests were also added for the `,`, CRLF and `[…]`
cases.
