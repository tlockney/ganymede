## 2026-11-28, Terminal resize race with macOS /bin/sh (#368)

`ganymede_terminals::tests::names_echo_resize_and_delete` flaked intermittently on
`e2e (macos-latest)` in two ways: either `c.term.process.size()` was still
`Ok((24, 80))` right after `resize(40, 132)` (#534), or `stty size` kept
reporting `24 80` across all 20 retries (#368).

- **Root cause.** Disassembly of macOS `/bin/bash` (invoked by `/bin/sh`) shows
  the tty-settings helper called during line-editor setup/teardown issues
  `ioctl(tty, TIOCGWINSZ, &ws)` followed by `ioctl(tty, TIOCSWINSZ, &ws)`.
  Because the test only waited for `"42"` from `echo $((6*7))`,
  `process.resize(40, 132)` could run concurrently with `/bin/sh` preparing the
  tty for the next prompt—landing between `TIOCGWINSZ` (`24x80`) and
  `TIOCSWINSZ` so the shell wrote `(24, 80)` right back onto the PTY.
- **Fix.** Set `M=p; PS1="${M}-2> "` alongside `echo $((6*7))` and wait for the
  expanded prompt `"p-2> "` before resizing. Parameter expansion in `PS1` avoids
  matching the echoed command line and guarantees the shell has finished tty
  setup and is waiting for input before `resize(40, 132)` executes.
