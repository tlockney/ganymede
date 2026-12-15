## 2026-12-15, iPad and iPhone screenshots for v0.21.0 (#1085)

The iPad and iPhone app screenshots are retaken from ganymede-ui v0.21.0 by the UI Tests workflow on a GitHub macOS runner (`capture_screenshots`, dispatched on the `v0.21.0` tag), not by hand: run https://github.com/tlockney/ganymede-ui/actions/runs/49608210007, artifact `app-screenshots`. The iPad alt texts now name the six sidebar tabs (Files, Find, Running, Recents, Journals, Reference) instead of the pinned outline that v0.20.0 removed.

The Mac screenshots are not retaken here: the hosted runner's display is 1024×768 and not Retina, so its Mac capture comes out 1024×677 with the sidebar cut off. They need a Mac with a Retina display (`docs/scripts/app-screenshots.sh --only mac`), and stay open on #1085.
