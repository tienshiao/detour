# TASK-418 runtime harness (Downloads proxy icons)

The automation endpoint cannot address popovers, so these checks use a probe
compiled into a **harness build** (never committed into `Detour/`), plus
loopback fixtures and, for the real drags, HID-posted events.

| File | What |
|---|---|
| `Task418Probe.swift` | Env-gated probe: writes the Downloads popovers' rows (icon draggable or not, alpha, image, screen rect), each window's sidebar state and its web view's screen rect to JSON every 0.25 s; opens popovers on request |
| `appdelegate-hook.patch` | The one line that starts it |
| `fixture_server.py` | Loopback server: attachments (`detour-task418-*`) and `upload.html` (file input + drop zone that report what they got) |
| `locked-checks.py` | Everything that works with the screen locked (rows, icons, empty saved path, Private window, dark appearance name) |
| `DropReceiver.swift`, `drag.swift`, `winlist.swift` | A throwaway drop target app, a hit-checked HID drag driver, a window lister (`winlist hit x y`: the window a click there would reach) |
| `drag-checks.py` | The real drags (receiver app, Finder, the page's drop zone and file input, auto-hide sidebar) and light/dark captures. **Screen unlocked only.** |

## Runbook

Run from the TASK-418 worktree (or main once merged), sandbox off, inside
`scripts/screen-lock.sh acquire <name>` … `release`.

```zsh
S=<scratch dir>; mkdir -p $S/bin $S/modcache
H=docs/harness/task418

# 1. Harness build (revert afterwards; never commit Detour/App/Task418Probe.swift).
cp $H/Task418Probe.swift Detour/App/ && git apply $H/appdelegate-hook.patch && xcodegen generate
scripts/xcb-locked.sh -scheme Detour -configuration Debug -derivedDataPath .derived build
APP="$PWD/.derived/Build/Products/Debug/Detour.app"

# 2. Tools.
for n in drag winlist DropReceiver; do
  swiftc -O -module-cache-path $S/modcache -o $S/bin/$n $H/$n.swift -framework AppKit
done

# 3. Locked-screen checks (fine either way).
python3 -I $H/locked-checks.py "$APP" $S/locked

# 4. Real drags: ONLY with the screen unlocked and the user told the pointer will move.
ioreg -n Root -d1 -w0 | grep -oE '"CGSSessionScreenIsLocked" ?= ?[A-Za-z]+'   # must be No
python3 -I $H/drag-checks.py "$APP" $S/drag $S/bin                 # or a subset:
python3 -I $H/drag-checks.py "$APP" $S/drag $S/bin receiver,finder
cat $S/drag/summary.txt; open $S/drag/popover-light.png $S/drag/popover-dark.png

# 5. Revert the harness.
rm Detour/App/Task418Probe.swift && git checkout -- Detour/App/AppDelegate.swift && xcodegen generate
```

Hit checks use the window server's own hit test
(`NSWindow.windowNumber(at:)`), not window bounds: the Dock's window spans
the whole display, and a stuck `screencaptureui` can too (quit it if `drag`
reports "Screenshot" under every point). The Finder folder is made in the
home directory: in a temp folder under `/private/var/folders` Finder asks
for an administrator password and the drop waits on it. Posted pointer moves
do not produce the sidebar edge strip's enter, so the autohide step reveals
the sidebar through the probe (`<probe>.reveal`, which calls
`sidebarHoverZoneEntered(.edge)`) when its pointer walk did not, and says so.

Both scripts clean up after themselves: the data directory, its WebKit
stores and defaults keys, `~/Downloads/detour-task418-*`, the Finder folder and
its window. `drag` refuses to press unless the press point is over Detour's
window and the release point over the named target (and anything left of
x = 62, the Dock); if the target is gone at release time it cancels by
releasing back on the icon.

What `drag-checks.py` records:

- **receiver**: the file arrives with its name, size and `%PDF` bytes; the
  source mask the receiver saw is `copy` only; the original stays.
- **finder**: a real copy lands in the temp folder, the original stays in
  `~/Downloads`. If Finder makes an alias or moves the file instead, that is
  the finding: report it, do not widen the mask.
- **page**: `#drop` (a drop zone) and `#f` (`<input type=file>`) on the
  fixture page in Detour report the file's name and size in the title.
- **autohide**: hides the sidebar, reveals it with the pointer at the
  window's left edge, opens the popover, drags to the receiver, then notes
  the popover and sidebar state right after the drop, after 3 s with the
  pointer on the page, and after a click on the page (expected: popover
  closed, sidebar collapsed, not held). AC #6.
- **shots**: the popover window (`screencapture -l`) in light and dark.
  Look at the PNGs: the icons of draggable rows at full strength, others
  dimmed.

Not scripted: a plain click on a completed row opening the file (opens an
app on the Mac; covered by `DownloadProxyIconTests` driving the real table),
and Mail/TextEdit as targets (drop on a TextEdit rich-text document by hand
if wanted: `open -a TextEdit` a new document, drag the icon in, expect the
file attached).
