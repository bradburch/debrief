---
name: drive-debrief-ui
description: Drive the running Debrief app through AppleScript and System Events accessibility — open the main window, switch tabs, press controls, read the Settings pane. Use when verifying a UI change in the real app rather than stopping at "it builds".
---

# Driving the Debrief UI

The UI is drivable — don't stop at "it builds." `Debrief` is a `MenuBarExtra` plus `Window(id: "main")`, so it launches with **zero windows**; open the main window with:

```applescript
tell application "Debrief" to activate
delay 1
tell application "System Events" to tell process "Debrief" to click menu item "Debrief" of menu 1 of menu bar item "Window" of menu bar 1
```

**The `activate` is load-bearing.** Without it the click reports success and the window
count stays 0 — a silent no-op, not an error.

Debrief is **not** `LSUIElement`: it has a Dock icon as well as the menu-bar item, so
`tell process "Dock" to click UI element "Debrief" of list 1` opens the window too. Dropping
that key did **not** make the `Window` scene open at launch — the app still starts at zero
windows, which is why `AppDelegate.openMainWindow` is armed from the menu-bar *label* (the
only view rendered from launch) rather than from `MainWindow`.

Then drive it via System Events accessibility. Useful paths (macOS 15, verified):
- sidebar tabs: `outline 1 of scroll area 1 of group 1 of splitter group 1 of group 1 of window 1` → `select row N` (1=Sessions, 2=Pipeline, 3=Trends, 4=Settings)
- detail pane: `group 2 of splitter group 1 of group 1 of window 1`

Two things that will waste your time here. **`window 1` is not always the main window**: an
open MenuBarExtra popover is an `AXSystemDialog` that sorts ahead of it, so every path above
silently resolves against the popover (`-1719`, "Invalid index") until you dismiss it — filter
on `subrole is "AXStandardWindow"` if a popover might be up. And **toolbar items need a
generous delay**: reading `toolbar 1 of window 1` within ~1.5s of a tab switch or a window
reopen returns just the sidebar-toggle button, which reads exactly like "my `.toolbar` never
rendered". Three seconds was enough; compare against a tab known to have items.

AppleScript gotchas that cost real time: `right`, `st`, `line`, and other reserved words silently break scripts with confusing syntax errors; `entire contents` is flaky on large trees and returns empty rather than erroring — prefer explicit paths and `count of (groups of x)` style probes; compare a known-good state against the state under test rather than trusting one absolute reading.

Driving the app for real (all verified the hard way): `tell application "Debrief" to activate` can silently fail mid-session (frontmost never changes, then everything throws -1719/-1728) — `tell application "System Events" to set frontmost of process "Debrief" to true` is reliable and also opens the main window via the reopen handler. AX reports **0 windows** while the app is not frontmost, so activate and act in the same script. **Do not `click` controls** — a click pair once stopped a recording *and* started a second one 0.65s later while leaving the target field untouched; `perform action "AXPress"` on a freshly resolved element is reliable. `set value of <text field>` updates only the AX value, not the SwiftUI binding (the value reads back but never lands) — focus the field and `keystroke` instead, then confirm via a rendered label. AX reads can lag ~5s, so take time claims from `manifest.json` or `log show`, never from what the script displayed.

On the Settings pane specifically, `entire contents` **errors outright** (`-1700`, "can't make into type specifier"). What works is counting the Form's sections — `count of UI elements of scroll area 1 of group 2 of splitter group 1 of group 1 of window 1` returns one `group` per `Section`, so an added section is visible as the count changing. `screencapture` is not a fallback: the shell lacks Screen Recording, so it fails with "could not create image from display".
