#!/usr/bin/env python3
"""TASK-418 real-drag checks. NEEDS THE SCREEN UNLOCKED: it posts HID mouse
events (moves the user's pointer), opens a Finder window and a throwaway
receiver app, and captures the popover. Run it in a batched session with the
user's consent; see README.md.

  1. Launches the harness build (probe on, endpoint on, fresh data dir),
     places window 1 at x=300, downloads detour-task418-report.pdf.
  2. receiver: drags the row's icon onto DropReceiver; expects one file, the
     PDF's name, size and "%PDF" bytes, a copy-only source mask; the original
     stays and the popover's row is still draggable.
  3. finder: drags it into a Finder window on a temp folder; expects a real
     copy there (same size and bytes, not an alias), the original still in
     ~/Downloads.
  4. page: drags it onto the fixture page's drop zone and onto its
     <input type=file> in Detour; expects the page to report the file.
  5. autohide: hides the sidebar (auto-hide), reveals it at the edge, opens
     the popover, drags to the receiver, then clicks the page: records the
     popover's and the sidebar's state after the drop and after the click.
  6. shots: the popover in light and dark (screencapture -l).
  Each step's verdict goes to summary.txt; probe snapshots to the output dir.

usage: drag-checks.py <harness Detour.app> <out-dir> <bin-dir with drag, winlist, DropReceiver>
                      [steps, comma-separated; default receiver,finder,page,autohide,shots]

TASK418_DRY_RUN=1 runs everything except posting events (and opening
Finder): each drag only hit-checks its press and release points and prints
the windows there, and the checks of a drag's effect become notes. It works
with the screen locked; run it first to catch geometry problems.
"""
import glob
import importlib.machinery
import importlib.util
import json
import os
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
sys.path.insert(0, HERE)


def load(name, path):
    sys.dont_write_bytecode = True
    loader = importlib.machinery.SourceFileLoader(name, path)
    spec = importlib.util.spec_from_loader(name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


locked = load("locked_checks", os.path.join(HERE, "locked-checks.py"))
client = load("detour_mcp", os.path.join(REPO, "scripts", "detour-mcp"))


def screen_locked():
    out = subprocess.run(["ioreg", "-n", "Root", "-d1", "-w0"], capture_output=True, text=True).stdout
    return '"CGSSessionScreenIsLocked"=Yes' in out.replace(" ", "") or '"IOConsoleLocked"=Yes' in out.replace(" ", "")


def main():
    if len(sys.argv) < 4:
        print(__doc__)
        return 2
    dry = os.environ.get("TASK418_DRY_RUN") == "1"
    if screen_locked() and not dry:
        print("The screen is locked: nothing here can run (HID events no-op, nothing paints). "
              "TASK418_DRY_RUN=1 checks the geometry.")
        return 2
    app, out_dir, bin_dir = (os.path.abspath(p) for p in sys.argv[1:4])
    steps = (sys.argv[4] if len(sys.argv) > 4 else "receiver,finder,page,autohide,shots").split(",")
    os.makedirs(out_dir, exist_ok=True)
    run = secrets.token_hex(3)
    data_dir = f"DetourVerify418d-{run}"
    support = os.path.expanduser(f"~/Library/Application Support/{data_dir}")
    endpoint_file = os.path.join(support, "mcp-endpoint.json")
    probe = os.path.join(out_dir, "probe.json")
    port = 8418
    base = f"http://127.0.0.1:{port}"
    original = os.path.expanduser("~/Downloads/detour-task418-report.pdf")
    # In the home folder: Finder asks for an administrator password to copy
    # into a temp folder under /private/var/folders, and the drop then waits
    # on that prompt (2026-12-12).
    finder_dir = tempfile.mkdtemp(prefix="task418-finder-", dir=os.path.expanduser("~"))
    receiver_log = os.path.join(out_dir, "receiver.log")
    results = []
    processes = []

    def check(name, ok, detail=""):
        results.append((name, bool(ok), detail))
        print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail else ""), flush=True)

    def note(name, detail):
        results.append((name, None, detail))
        print(f"NOTE {name}  [{detail}]", flush=True)

    def snap():
        try:
            with open(probe) as f:
                return json.load(f)
        except (OSError, ValueError):
            return None

    def save_snap(name):
        if os.path.exists(probe):
            shutil.copy(probe, os.path.join(out_dir, f"probe-{name}.json"))

    def windows():
        return json.loads(subprocess.run([os.path.join(bin_dir, "winlist")], capture_output=True, text=True).stdout)

    def top_at(point, wins=None):
        """The window a click at `point` (Cocoa) would reach, as drag sees it:
        the window server's hit test, not window bounds (the Dock's window
        spans the display; see drag.swift). `wins` is unused, kept for callers."""
        out = subprocess.run([os.path.join(bin_dir, "winlist"), "hit", f"{point[0]:.1f}", f"{point[1]:.1f}"],
                             capture_output=True, text=True).stdout
        hit = json.loads(out or "{}")
        return hit or None

    def effect(name, ok, detail=""):
        """A check of what a drag did: a note in a dry run, where nothing is posted."""
        if dry:
            note(name + " (dry run: not checked)", detail)
        else:
            check(name, ok, detail)

    def drag(from_pt, to_pt, press_pid, drop_owner, hover=0.8):
        r = subprocess.run([os.path.join(bin_dir, "drag"), *(f"{v:.1f}" for v in (*from_pt, *to_pt)),
                            str(press_pid), str(drop_owner), str(hover)], capture_output=True, text=True)
        print("   drag:", r.stdout.strip().replace("\n", " | "), flush=True)
        return r.returncode

    def open_popover():
        """Activates Detour and opens window 1's popover (the probe's trigger),
        once more if the first one never reaches the window server's list
        (seen in a locked-screen dry run: the first popover of a launch was
        not on screen at the icon's point after 5 s, later ones were)."""
        pop = open_popover_once()
        _, icon = report_icon(pop) if pop else (None, None)
        if icon and (top_at(icon) or {}).get("pid") != pid:
            print("   the popover is not on screen at the icon yet: opening it again", flush=True)
            pop = open_popover_once()
        return pop

    def open_popover_once():
        open(probe + ".open", "w").close()
        locked.wait_for(lambda: not os.path.exists(probe + ".open"), 5)
        time.sleep(0.8)
        s = snap()
        pops = [p for p in (s or {}).get("popovers", []) if p["isVisible"]]
        if not pops:
            return None
        # Several can be up (a transient popover closes on a click elsewhere,
        # which a dry run never makes): the frontmost per the window server.
        order = [w["number"] for w in windows()]
        pops.sort(key=lambda p: order.index(p["windowNumber"]) if p["windowNumber"] in order else 10**6,
                  reverse=True)
        # The window server lists the popover only once it has faded in
        # (seen in a dry run: the first press point was still over the app
        # behind it); wait until the icon's point is over Detour.
        _, icon = report_icon(pops[-1])
        if icon:
            locked.wait_for(lambda: (top_at(icon) or {}).get("pid") == pid, 5, step=0.2)
        return pops[-1]

    def report_icon(pop):
        row = next((r for r in pop["rows"] if r["item"] == "detour-task418-report.pdf"), None)
        if not row:
            return None, None
        x, y, w, h = row["iconScreenRect"]
        return row, (x + w / 2, y + h / 2)

    server = subprocess.Popen([sys.executable, "-I", os.path.join(HERE, "fixture_server.py"), str(port)],
                              stdout=subprocess.DEVNULL, stderr=open(os.path.join(out_dir, "server.log"), "w"))
    processes.append(server)
    detour = None
    try:
        env = dict(os.environ, DETOUR_DATA_DIR=data_dir, DETOUR_MCP="1", DETOUR_TASK418_PROBE=probe)
        detour = subprocess.Popen([os.path.join(app, "Contents/MacOS/Detour")], env=env,
                                  stdout=open(os.path.join(out_dir, "app.log"), "w"), stderr=subprocess.STDOUT)
        if not locked.wait_for(lambda: os.path.exists(endpoint_file), 30):
            print("Detour did not open its endpoint")
            return 1
        time.sleep(2)
        with open(endpoint_file) as f:
            endpoint = json.load(f)
        session = client.Session(endpoint["url"], endpoint["token"], "task418-drag")
        session.open()

        def call(tool, **arguments):
            result = session.call(tool, arguments)
            if result.get("isError"):
                raise RuntimeError(f"{tool}: {result.get('structuredContent')}")
            return result.get("structuredContent")

        pid = detour.pid
        screen = json.loads(subprocess.run([os.path.join(bin_dir, "winlist"), "screen"],
                                           capture_output=True, text=True).stdout)
        # Detour at x=300 (clear of the Dock), the receiver to its right, not
        # overlapping it: Detour comes forward whenever the popover opens.
        call("set_window_frame", window_id=1, x=300, y=80, width=900, height=720)
        if screen[0] + screen[2] < 1220 + 360 + 8:
            print(f"the screen ({screen}) is too narrow for the receiver beside the window")
            return 1
        call("open_url", window_id=1, url=f"{base}/upload.html")
        time.sleep(2)
        call("open_url", window_id=1, url=f"{base}/detour-task418-report.pdf")
        if not locked.wait_for(lambda: os.path.exists(original), 15):
            print("the download did not complete")
            return 1
        original_bytes = open(original, "rb").read()

        if "receiver" in steps or "autohide" in steps:
            wins = [w for w in windows() if w["pid"] == pid and w["layer"] == 0]
            main = max(wins, key=lambda w: w["cocoa"][2] * w["cocoa"][3])
            mx, my, mw, mh = main["cocoa"]
            frame = (mx + mw + 20, my + mh - 300, 360, 240)
            receiver = subprocess.Popen([os.path.join(bin_dir, "DropReceiver"), receiver_log, *(str(v) for v in frame)])
            processes.append(receiver)
            time.sleep(1.5)
            receiver_point = (frame[0] + frame[2] / 2, frame[1] + frame[3] / 2)

        def receiver_drops():
            if not os.path.exists(receiver_log):
                return []
            return [json.loads(l) for l in open(receiver_log) if '"drop"' in l]

        if "receiver" in steps:
            pop = open_popover()
            row, icon = report_icon(pop) if pop else (None, None)
            check("receiver: the popover shows report.pdf, draggable", row and row["dragURL"] == original,
                  json.dumps(row))
            if icon:
                before = len(receiver_drops())
                code = drag(icon, receiver_point, pid, receiver.pid)
                time.sleep(1)
                drops = receiver_drops()[before:]
                ok = code == 0 and len(drops) == 1 and len(drops[0]["files"]) == 1
                f = drops[0]["files"][0] if ok else {}
                check("receiver: press and release points hit-checked", code == 0, f"exit={code}")
                effect("receiver: got the file itself", ok and f["name"] == "detour-task418-report.pdf"
                      and f["size"] == len(original_bytes) and f["head"].startswith("%PDF"), json.dumps(drops))
                effect("receiver: the source offered copy only", ok and drops[0]["sourceMask"] == ["copy"],
                      json.dumps(drops[0]["sourceMask"] if drops else None))
                check("receiver: the original is still in Downloads", os.path.exists(original))
                s = snap()
                save_snap("after-receiver")
                note("receiver: popover after the drop", json.dumps([(p["isVisible"], p["frame"]) for p in s["popovers"]]))

        if "finder" in steps and dry:
            note("finder", "skipped in a dry run (it opens a Finder window)")
        elif "finder" in steps:
            subprocess.run(["open", "-a", "Finder", finder_dir])
            def finder_windows():
                return [w for w in windows() if w["owner"] == "Finder" and w["layer"] == 0
                        and os.path.basename(finder_dir) in w["name"]]
            locked.wait_for(lambda: bool(finder_windows()), 8, step=0.25)
            time.sleep(0.5)
            fw = finder_windows()
            if not fw:
                check("finder: a Finder window on the temp folder", False, "not found (Screen Recording for titles?)")
            else:
                fx, fy, fwid, fh = fw[0]["cocoa"]
                pop = open_popover()
                # Finder's window may now be behind Detour's; bring the popover
                # up first, then aim at a part of the Finder window that is on
                # top (drag refuses otherwise).
                row, icon = report_icon(pop) if pop else (None, None)
                # A point of the Finder window's file area that nothing covers
                # (Detour came forward with the popover).
                wins = windows()
                # The file list, not Finder's sidebar (its left ~200 pt: a drop
                # there lands on a sidebar folder or nowhere) and not the
                # toolbar or the path bar: middle-right first.
                candidates = [(fx + fwid * i / 8, fy + fh * j / 8) for j in (4, 3, 5, 2) for i in (5, 6, 4, 7)]
                target = next((p for p in candidates if (top_at(p, wins) or {}).get("owner") == "Finder"), None)
                if not target:
                    check("finder: part of the Finder window is uncovered", False, json.dumps(fw[0]["cocoa"]))
                if icon and target:
                    code = drag(icon, target, pid, "Finder")
                    time.sleep(2)
                    copied = os.path.join(finder_dir, "detour-task418-report.pdf")
                    data = open(copied, "rb").read() if os.path.exists(copied) else b""
                    check("finder: a copy landed in the folder", code == 0 and data == original_bytes,
                          f"exit={code} files={os.listdir(finder_dir)} size={len(data)}")
                    check("finder: the original stayed in Downloads (copied, not moved)",
                          os.path.exists(original) and open(original, "rb").read() == original_bytes)
                    check("finder: the copy is not a symlink or alias", os.path.exists(copied)
                          and not os.path.islink(copied) and data.startswith(b"%PDF"))
                    s = snap()
                    save_snap("after-finder")
                    note("finder: popover after the drop", json.dumps([(p["isVisible"]) for p in s["popovers"]]))

        if "page" in steps:
            tab = next(w["selected_tab_id"] for w in call("list_windows")["windows"] if w["window_id"] == 1)
            for selector, expect in (("#drop", "drop:"), ("#f", "input:")):
                call("evaluate_js", context=tab, expression="document.title = 'upload: none'")
                pop = open_popover()
                row, icon = report_icon(pop) if pop else (None, None)
                rect = call("evaluate_js", context=tab, expression=(
                    f"(() => {{ const r = document.querySelector('{selector}').getBoundingClientRect();"
                    " return [r.x, r.y, r.width, r.height]; })()"))
                rect = rect.get("value", rect) if isinstance(rect, dict) else rect
                if isinstance(rect, str):
                    rect = json.loads(rect)
                s = snap()
                web = s["browserWindows"][0]["webViewScreenRect"]
                if not icon or not web or not isinstance(rect, list):
                    check(f"page {selector}: geometry", False, f"icon={icon} web={web} rect={rect}")
                    continue
                wx, wy, ww, wh = web
                target = (wx + rect[0] + rect[2] / 2, wy + wh - (rect[1] + rect[3] / 2))
                code = drag(icon, target, pid, pid)
                time.sleep(1.5)
                title = call("evaluate_js", context=tab, expression="document.title")
                title = title.get("value", title) if isinstance(title, dict) else title
                check(f"page {selector}: press and release points hit-checked", code == 0,
                      f"target={target} over {(top_at(target) or {}).get('owner')}")
                effect(f"page {selector}: the page got the file", code == 0 and str(title).startswith(expect)
                      and "detour-task418-report.pdf" in str(title) and str(len(original_bytes)) in str(title),
                      f"exit={code} title={title}")
                save_snap(f"after-page-{selector[1:]}")

        if "autohide" in steps:
            def move(x, y):
                subprocess.run([os.path.join(bin_dir, "drag"), "move", f"{x:.1f}", f"{y:.1f}"])

            def sidebar():
                s = snap()
                return s["browserWindows"][0], [p["isVisible"] for p in s["popovers"]]

            call("run_menu_item", window_id=1, path=["View", "Toggle Sidebar"])
            time.sleep(1.5)
            w, _ = sidebar()
            check("autohide: the sidebar is auto-hidden", w["autoHides"] and w["sidebarCollapsed"], json.dumps(w))
            wx, wy, ww, wh = w["frame"]
            page_point = (wx + ww * 0.6, wy + wh * 0.3)
            # The left edge: hover reveal. The edge strip only reports an
            # enter (an active app, a pointer crossing into it), so walk in
            # from the page rather than jump there.
            edge = (wx + 3, wy + wh / 2)
            # The strip's tracking area is .activeInActiveApp: a click on the
            # page first, so Detour is the active app (after the Finder step
            # Finder is, and the enter would only come when Detour activates).
            drag(page_point, page_point, pid, pid)
            time.sleep(0.5)
            asn = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True).stdout.strip()
            front = subprocess.run(["lsappinfo", "info", "-only", "name", asn], capture_output=True, text=True).stdout.strip()
            note("autohide: before the hover", f"front app {front}; hit at the edge {json.dumps(top_at(edge))}")
            for x in (wx + ww * 0.3, wx + 80, wx + 40, wx + 20, wx + 10, edge[0]):
                move(x, edge[1])
                time.sleep(0.08)
            # Then onto the sidebar as it slides in, as a hand would: a pointer
            # left resting in the strip loses the sidebar again (TASK-420).
            # Small moves inside it every 0.2 s for 3 s, the state sampled at
            # each: a timeline, since a reveal that is lost again lasts ~1 s.
            timeline, t0 = [], time.time()
            xs = [wx + 30, wx + 60, wx + 90, wx + 70]
            for i in range(15):
                move(xs[i % len(xs)], edge[1])
                time.sleep(0.2)
                st, _ = sidebar()
                timeline.append((round(time.time() - t0, 2), st["openedByHover"], st["sidebarCollapsed"],
                                 st["hidePending"], st["heldOpen"], st["downloadButtonScreenRect"][0]))
            note("autohide: timeline (t, openedByHover, collapsed, hidePending, heldOpen, button x)", json.dumps(timeline))
            w, _ = sidebar()
            if not (w["openedByHover"] and not w["sidebarCollapsed"]):
                # The posted moves gave no enter: reveal through the probe, which
                # calls what the tracking area calls, with the pointer resting
                # where the sidebar comes in.
                note("autohide: the pointer walk did not reveal; revealing through the probe",
                     "sidebarHoverZoneEntered(.edge)")
                open(probe + ".reveal", "w").close()
                locked.wait_for(lambda: (lambda st: st["openedByHover"] and not st["sidebarCollapsed"])(sidebar()[0]),
                                3, step=0.2)
                time.sleep(0.4)
                w, _ = sidebar()
            effect("autohide: revealed by the edge hover", w["openedByHover"] and not w["sidebarCollapsed"],
                   json.dumps(w))
            pop = open_popover()
            row, icon = report_icon(pop) if pop else (None, None)
            w, pops = sidebar()
            effect("autohide: popover open, sidebar held", bool(icon) and w["heldOpen"], json.dumps([w, pops]))
            if icon:
                before = len(receiver_drops())
                code = drag(icon, receiver_point, pid, receiver.pid)
                time.sleep(2)
                effect("autohide: the drop reached the receiver", code == 0 and len(receiver_drops()) == before + 1)
                w, pops = sidebar()
                save_snap("autohide-after-drop")
                note("autohide: right after the drop (pointer over the receiver)", json.dumps([w, pops]))
                move(*page_point)
                time.sleep(3)
                w, pops = sidebar()
                save_snap("autohide-pointer-on-page")
                note("autohide: 3 s with the pointer on the page", json.dumps([w, pops]))
                code = drag(page_point, page_point, pid, pid)  # a click on the page
                time.sleep(3)
                w, pops = sidebar()
                save_snap("autohide-after-page-click")
                effect("autohide: after a click on the page neither the popover nor the sidebar is stuck",
                      code == 0 and not any(pops) and w["sidebarCollapsed"] and not w["heldOpen"],
                      json.dumps([w, pops]))
            call("run_menu_item", window_id=1, path=["View", "Toggle Sidebar"])
            time.sleep(1)

        if "shots" in steps and dry:
            note("shots", "skipped in a dry run")
        elif "shots" in steps:
            for appearance in ("light", "dark"):
                call("set_appearance", appearance=appearance)
                time.sleep(1)
                pop = open_popover()
                if pop:
                    path = os.path.join(out_dir, f"popover-{appearance}.png")
                    subprocess.run(["screencapture", "-o", "-x", "-l", str(pop["windowNumber"]), path])
                    note(f"shots: {appearance}", path)
            call("set_appearance", appearance="light")
        return 0 if all(ok for _, ok, _ in results if ok is not None) else 1
    finally:
        for process in [detour, *processes]:
            if process and process.poll() is None:
                process.send_signal(signal.SIGTERM)
                try:
                    process.wait(10)
                except subprocess.TimeoutExpired:
                    process.kill()
        locked.remove_webkit_storage(support, data_dir)
        shutil.rmtree(support, ignore_errors=True)
        for key in (f"NSWindow Frame BrowserWindow-{data_dir}",
                    f"NSSplitView Subview Frames BrowserSplitView-{data_dir}"):
            subprocess.run(["defaults", "delete", "com.detourbrowser.mac", key], capture_output=True)
        subprocess.run(["defaults", "delete", f"com.detourbrowser.mac.{data_dir}"], capture_output=True)
        plist = os.path.expanduser(f"~/Library/Preferences/com.detourbrowser.mac.{data_dir}.plist")
        if os.path.exists(plist):
            os.remove(plist)
        for path in glob.glob(os.path.expanduser("~/Downloads/detour-task418-*")):
            os.remove(path)
        # Close the Finder window first: with its folder gone it stays on
        # screen as the parent ("T"), and the next run's folder then opens
        # as a tab in it, where the window lookup cannot see it.
        name = os.path.basename(finder_dir)
        subprocess.run(["osascript", "-e", "\n".join([
            'tell application "Finder"',
            f'repeat while (count of (every Finder window whose name is "{name}")) > 0',
            f'close (first Finder window whose name is "{name}")',
            'end repeat', 'end tell'])], capture_output=True)
        shutil.rmtree(finder_dir, ignore_errors=True)
        with open(os.path.join(out_dir, "summary.txt"), "w") as f:
            for name, ok, detail in results:
                f.write({True: "PASS ", False: "FAIL ", None: "NOTE "}[ok] + name
                        + (f"  [{detail}]" if detail else "") + "\n")


if __name__ == "__main__":
    sys.exit(main())
