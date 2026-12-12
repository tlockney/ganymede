## 2026-12-12, Terminal websocket test: resize before the first prompt (#1119)

`terminals_rest_and_websocket` kept failing on `e2e (macos-latest)` with
every `stty size` try printing `24 80`, after #862 added the retries.
It is the race #1023 fixed in `ganymede-terminals`' own test (#368):
macOS `/bin/sh` reads the window size and writes it back while it sets
up the tty for a prompt, so a resize that lands in between is undone,
and retrying `stty size` can't bring it back. The websocket test sent
`set_size` right after `setup`, before the shell's first prompt.

It now sets `PS1` by parameter expansion and waits for that prompt
before `set_size`, as the terminals crate's test does. Any new test that
resizes a shell's PTY should wait for a prompt first the same way.
