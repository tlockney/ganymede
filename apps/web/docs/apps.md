# The Mac, iPad and iPhone apps

Ganymede for Mac, iPad and iPhone runs the Ganymede server inside the app
and shows the notebook in a window of its own, with a native sidebar,
toolbar and menus. Notebooks stay on your device. This page starts the
user guide, which goes on in the pages listed below;
[apple/README.md](../../apple/README.md) covers how the app is built.

## Install

- **Mac** (macOS 26 or later, Apple silicon): each
  [Ganymede release](https://github.com/tlockney/ganymede/releases) from
  0.24.0 on (0.3.0 to 0.23, each
  [ganymede-ui release](https://github.com/tlockney/ganymede-ui/releases))
  attaches `Ganymede-macOS-<version>.zip`, an app signed with a
  Developer ID and notarized. Unzip it, move `Ganymede.app` to
  Applications, and open it.
- **iPad and iPhone** (iOS 26 or later): on TestFlight, for the team's
  internal testers only. Members of the internal testing group install it
  with the TestFlight app. A TestFlight build expires after 90 days; the
  next upload replaces it. A build can also go there between releases.

On first launch the app asks once whether to send crash reports
(see [Crash reports](#crash-reports)).

## Pages in this guide

- [The Mac app](apps-mac.md): windows and tabs, the sidebar, toolbar and
  menus, kernels, terminals, the inspector, Zen mode, text and data files,
  and Settings.
- [Mac automation and the server](apps-mac-automation.md): Shortcuts,
  `ganymede://` links, the command line tool, the background server and
  menu bar, agents over MCP, and sharing on your tailnet.
- [The iPad and iPhone apps](apps-ipad-iphone.md).
- [Connected machines](apps-machines.md): other computers running
  `ganymede serve`, over a URL or an SSH tunnel, and standard Jupyter
  servers.
- [Writing code](apps-code.md): type errors, signatures, definitions and
  renames, TypeScript in the in-app kernel, and the live Markdown preview.
- [Journal view](apps-journal.md): a notebook an agent keeps, read as a
  journal.
- [DuckDB console](apps-duckdb.md).
- [Publish, run and export](apps-publish.md): publish as a web page, run
  with parameters, export as Markdown or a script.
- [Keyboard shortcuts](shortcuts.md) and
  [Python in the apps](python.md) have pages of their own.

## Spotlight

On the Mac, iPad and iPhone, a Spotlight search finds notebooks by their
title, headings and Markdown text, and choosing one opens it in
Ganymede. The notebooks indexed are the ones opened lately, and on the
Mac also those in folders added under Settings › General › Spotlight.
Outputs are never indexed, and code only with **Include code**. Files
over 5 MB are left out. A notebook's entry is updated when it is saved,
and the index is checked when the app comes to the front, so moved and
deleted notebooks leave it. Turning **Show notebooks in Spotlight** off
removes every entry. The index stays on the device.

## Crash reports

Off until you say yes. On first launch the app asks once whether to send
crash reports ("Don't Send" is the default); Settings > General on the
Mac, or Settings on iPad and iPhone, changes it. When on, crashes in the
app and in its embedded server go to Ganymede's Sentry with the stack,
the app's version, the OS and the device model. Breadcrumbs,
screenshots, sessions, the device name, paths under your home folder and
notebook content are left out in the app before anything is sent. The
page's own error reports follow the same choice. Ganymede's
[privacy page](https://ganymede-server.com/docs/privacy) has the rules.

The test buttons (an error, a Swift crash, a Rust panic) are in
[Developer settings](#developer-settings), and work only while crash
reports are on.

## Developer settings

Settings has a Developer tab on the Mac, and a Developer row on iPad and
iPhone, that stays hidden until **Show Developer Settings** is turned on
at the bottom of General (on iPad and iPhone, in Settings, above Help).
It is off by default, and turning it off hides the tab again. It holds:

- **Crash Report Tests.** Buttons that send a test error or crash the app
  with a Swift crash or a Rust panic, to check what a real failure sends.
  They are off while crash reports are, and the report of a crash goes out
  the next time the app launches. They were in General's crash report
  section.
