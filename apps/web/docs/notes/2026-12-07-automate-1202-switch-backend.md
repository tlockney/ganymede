## 2026-12-07, automate the switch-backend checks (#1202)

`e2e/switch-backend.spec.ts` now covers the three #1202 lines about
switching backends with unsaved edits, so they leave the by-hand list:

| #1202 line                                                                                                                          | Test                                                                                                                                                             |
| ----------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Edit, then Connect › This browser: the sheet shows "Saving…", then switches; the edit is on the server                              | `an edit made just before switching backends is on disk`                                                                                                         |
| Server stopped: the sheet says it couldn't save, offers three choices; Download a Copy has the edit; Switch Without Saving switches | `with the server gone, a copy keeps the edit and the switch goes ahead without it`; `a save that fails stops the switch until the person chooses` (Keep Editing) |
| Same in Safari                                                                                                                      | the same spec on `webkit-desktop` (e2e-webkit)                                                                                                                   |

The tests hold the save request so "Saving…" is on screen long enough to
check, then let it through or refuse the connection, which is what the
page sees when the server has stopped. A server that never answers ends the
same way: the notebook's own save gives up after 30 seconds, before the
switch's 120-second "didn't answer in time" limit, so the sheet shows
"Couldn't save" without that reason line either way. Before Switch Without
Saving, the third test lets saves through again, so a save on the way out
would reach the disk and fail it.

Mutations checked: the button not reading "Saving…" fails both switch
tests; a Download a Copy that does nothing fails the third; Switch Without Saving that doesn't discard the edits fails
the third.
