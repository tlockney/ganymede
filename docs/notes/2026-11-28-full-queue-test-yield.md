## 2026-11-28, `a_full_queue_closes_the_connection` current-thread starvation (#1026)

`a_full_queue_closes_the_connection` in
`crates/ganymede-server/tests/kernel_providers.rs` timed out after 10 s
(`a full queue did not close the connection`), both on `e2e (macos-latest)` and
locally in debug builds (11.71–15.31 s):

- **Synchronous `Sink::send` starved the `current_thread` test runtime.**
  `registered::Sink::send` (`crates/ganymede-kernel-host/src/registered.rs`)
  calls `ProviderKernel::send` synchronously with no `.await`, so
  `tokio::time::timeout(..., session.send(...)).await` resolved on its first
  poll without yielding. Neither `write_frames` nor the provider connection's
  `end_all_from(&app, Ended::Gone)` cleanup ran during the loop, so
  `launched.process.is_alive()` remained `true` across all 10 iterations even
  after `queue: 4` overflowed.
- **Synchronous 16 MiB base64/JSON serialization exceeded the 10 s deadline.**
  Because the loop never broke early, all 10 iterations allocated 16 MiB
  buffers and ran `message_to_json` + `frame.to_string()` (~21.3 MiB JSON each)
  between `started` and `deadline = started + 10s`. Under debug builds (or CPU
  contention), those 10 synchronous iterations took >10 s before
  `tokio::time::sleep` could yield once to complete connection teardown.

The test now sends one tiny probe after `mute = true` and waits until `serve`
records it and stops reading, then sends 4 MiB frames while yielding on the
executor (`sleep(10 ms)` after the first frame so `write_frames` stalls on the
socket buffer, then `yield_now()`) so connection teardown runs as soon as the
four-frame queue overflows (~1.1 s locally).
