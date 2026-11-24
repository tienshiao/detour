#!/usr/bin/env python3
"""TASK-418 checks that work with the screen locked: the Downloads popover's
rows and their proxy icons, read through the harness probe (Task418Probe.swift,
built into a harness build, see README.md), with real downloads from a
loopback fixture and seeded rows.

  1. A fresh data directory; a first launch creates the database; four rows
     are seeded into the download table: completed with an EMPTY path,
     completed whose file is gone, completed whose file is there, failed with
     a partial file present.
  2. A second launch with the probe on: window 1 loads the fixture page, then
     downloads detour-task418-report.pdf (completes), -notes.zzqq (unknown
     type, completes) and -slow.zip (still running); a Private window opened by
     the probe downloads -notes.zzqq too. The probe opens every window's
     Downloads popover.
  3. Checks each row's icon (draggable or dimmed, has an image), that the
     Private window's popover lists only its download and the normal one does
     not list it, and that the icons follow a dark appearance.

Leaves probe.json and a summary in the output directory. Cleans up the data
directory, the WebKit stores, the defaults keys and ~/Downloads/detour-task418-*.
Needs the sandbox off. Usage:

  locked-checks.py /path/to/harness/Detour.app <output-dir>
"""
import glob
import importlib.machinery
import importlib.util
import json
import os
import secrets
import shutil
import signal
import sqlite3
import subprocess
import sys
import time
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))


def load_client():
    sys.dont_write_bytecode = True
    path = os.path.join(REPO, "scripts", "detour-mcp")
    loader = importlib.machinery.SourceFileLoader("detour_mcp", path)
    spec = importlib.util.spec_from_loader("detour_mcp", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


WEBKIT_NAMESPACE = uuid.UUID("9DC6C971-6D72-44C8-9541-D6DEBE44E0A3")
WEBKIT_DIR = os.path.expanduser("~/Library/WebKit/com.detourbrowser.mac")


def remove_webkit_storage(support, data_dir):
    db = os.path.join(support, "browser.db")
    if not os.path.exists(db):
        return
    try:
        connection = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
        try:
            rows = connection.execute("SELECT identifier, profileID FROM webKitStorageIdentifier").fetchall()
        finally:
            connection.close()
    except sqlite3.Error:
        return
    for identifier, profile_id in rows:
        try:
            ident, profile = uuid.UUID(identifier), uuid.UUID(profile_id)
        except (ValueError, TypeError, AttributeError):
            continue
        if ident.version != 5 or ident != uuid.uuid5(WEBKIT_NAMESPACE, f"{data_dir}/{str(profile).upper()}"):
            continue
        for path in (os.path.join(WEBKIT_DIR, "WebsiteDataStore", str(ident)),
                     os.path.join(WEBKIT_DIR, "WebExtensions", str(ident).upper())):
            if os.path.isdir(path):
                shutil.rmtree(path, ignore_errors=True)


def wait_for(predicate, timeout, step=0.25):
    end = time.time() + timeout
    while time.time() < end:
        value = predicate()
        if value:
            return value
        time.sleep(step)
    return None


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    app = os.path.abspath(sys.argv[1])
    out_dir = os.path.abspath(sys.argv[2])
    os.makedirs(out_dir, exist_ok=True)
    run = secrets.token_hex(3)
    data_dir = f"DetourVerify418-{run}"
    support = os.path.expanduser(f"~/Library/Application Support/{data_dir}")
    endpoint_file = os.path.join(support, "mcp-endpoint.json")
    probe = os.path.join(out_dir, "probe.json")
    client = load_client()
    port = 8418
    base = f"http://127.0.0.1:{port}"
    server = subprocess.Popen([sys.executable, "-I", os.path.join(HERE, "fixture_server.py"), str(port)],
                              stdout=subprocess.DEVNULL, stderr=open(os.path.join(out_dir, "server.log"), "w"))
    seed_dir = os.path.join(out_dir, "seed")
    os.makedirs(seed_dir, exist_ok=True)
    present = os.path.join(seed_dir, "detour-task418-present.txt")
    partial = os.path.join(seed_dir, "detour-task418-partial.mov")
    for path in (present, partial):
        with open(path, "w") as f:
            f.write("seeded\n")
    results = []
    detour = None

    def check(name, ok, detail=""):
        results.append((name, bool(ok), detail))
        print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail else ""))

    def launch(extra_env):
        env = dict(os.environ, DETOUR_DATA_DIR=data_dir, DETOUR_MCP="1", **extra_env)
        log = open(os.path.join(out_dir, f"app-{len(results)}-{int(time.time())}.log"), "w")
        process = subprocess.Popen([os.path.join(app, "Contents/MacOS/Detour")], env=env, stdout=log, stderr=log)
        if not wait_for(lambda: os.path.exists(endpoint_file), 30):
            raise RuntimeError("Detour did not open its endpoint")
        time.sleep(2)
        return process

    def stop(process):
        if process and process.poll() is None:
            process.send_signal(signal.SIGTERM)
            try:
                process.wait(15)
            except subprocess.TimeoutExpired:
                process.kill()

    def read_probe():
        try:
            with open(probe) as f:
                return json.load(f)
        except (OSError, ValueError):
            return None

    try:
        # 1. Create the database, then seed rows.
        detour = launch({})
        stop(detour)
        detour = None
        db = sqlite3.connect(os.path.join(support, "browser.db"))
        now = time.strftime("%Y-%m-%d %H:%M:%S.000", time.gmtime())
        rows = [
            ("detour-task418-seed-empty.pdf", "", "completed", now),
            ("detour-task418-gone.txt", os.path.join(seed_dir, "detour-task418-gone.txt"), "completed", now),
            ("detour-task418-present.txt", present, "completed", now),
            ("detour-task418-partial.mov", partial, "failed", None),
        ]
        for name, dest, state, completed in rows:
            db.execute("INSERT INTO download (id, filename, sourceURL, destinationURL, totalBytes, bytesWritten, "
                       "state, createdAt, completedAt) VALUES (?,?,?,?,?,?,?,?,?)",
                       (str(uuid.uuid4()).upper(), name, None, dest, 7, 7, state, now, completed))
        db.commit()
        db.close()

        # 2. Relaunch with the probe; download.
        # The endpoint reaches Private windows only with this opt-in, here in
        # the run's own defaults domain (deleted below).
        subprocess.run(["defaults", "write", f"com.detourbrowser.mac.{data_dir}", "AutomationAllowPrivate",
                        "-bool", "YES"], check=True)
        detour = launch({"DETOUR_TASK418_PROBE": probe, "DETOUR_TASK418_OPEN_POPOVER": "1"})
        with open(endpoint_file) as f:
            endpoint = json.load(f)
        session = client.Session(endpoint["url"], endpoint["token"], "task418-checks")
        session.open()

        def call(tool, **arguments):
            result = session.call(tool, arguments)
            if result.get("isError"):
                raise RuntimeError(f"{tool}: {result.get('structuredContent')}")
            return result.get("structuredContent")

        call("open_url", window_id=1, url=f"{base}/upload.html")
        time.sleep(2)
        for name in ("report.pdf", "notes.zzqq", "slow.zip"):
            call("open_url", window_id=1, url=f"{base}/detour-task418-{name}")
            time.sleep(1.5)
        # A Private window downloads too. A page first: a tab whose first
        # navigation is a download closes (DownloadOpenedTab).
        call("run_menu_item", window_id=1, path=["File", "New Private Window"])
        time.sleep(2)
        listed = call("list_windows")
        with open(os.path.join(out_dir, "windows.json"), "w") as f:
            json.dump(listed, f, indent=1)
        private_ids = [w["window_id"] for w in listed.get("windows", []) if w.get("is_private")]
        if private_ids:
            call("open_url", window_id=private_ids[0], url=f"{base}/upload.html")
            time.sleep(2)
            call("open_url", window_id=private_ids[0], url=f"{base}/detour-task418-notes.zzqq")
        else:
            print("no Private window listed:", json.dumps(listed)[:400])

        def settled():
            snap = read_probe()
            if not snap:
                return None
            states = {i["filename"]: i["state"] for i in snap["items"]}
            if states.get("detour-task418-report.pdf") != "completed":
                return None
            # The Private copy is renamed "detour-task418-notes (1).zzqq".
            if sum(1 for i in snap["items"] if i["filename"].startswith("detour-task418-notes")
                   and i["state"] == "completed") < 2:
                return None
            if len(snap["popovers"]) < 2:
                return None
            return snap

        snap = wait_for(settled, 40)
        if not snap:
            snap = read_probe() or {}
            check("downloads completed and both popovers open", False, json.dumps(snap.get("items")))
            return 1
        shutil.copy(probe, os.path.join(out_dir, "probe-light.json"))

        windows = {w["windowNumber"]: w for w in snap["browserWindows"]}
        normal = [w for w in snap["browserWindows"] if w["scope"] == "normal"]
        private = [w for w in snap["browserWindows"] if w["scope"] != "normal"]
        check("one normal and one Private window", len(normal) == 1 and len(private) == 1,
              json.dumps([w["scope"] for w in snap["browserWindows"]]))

        def rows_of(window):
            pops = [p for p in snap["popovers"] if p["parentWindow"] == window["windowNumber"]]
            return pops[0]["rows"] if pops else []

        def row(rows_, name):
            return next((r for r in rows_ if r["item"] == name), None)

        normal_rows = rows_of(normal[0]) if normal else []
        expect = {
            "detour-task418-report.pdf": True,
            "detour-task418-notes.zzqq": True,
            "detour-task418-slow.zip": False,
            "detour-task418-seed-empty.pdf": False,
            "detour-task418-gone.txt": False,
            "detour-task418-present.txt": True,
            "detour-task418-partial.mov": False,
        }
        for name, draggable in expect.items():
            r = row(normal_rows, name)
            if r is None:
                check(f"normal popover lists {name}", False, json.dumps([x["item"] for x in normal_rows]))
                continue
            ok = (r["dragURL"] is not None) == draggable and r["hasImage"] and \
                (r["alpha"] == 1 if draggable else r["alpha"] < 1)
            check(f"{name}: {'draggable' if draggable else 'dimmed, not draggable'}, has an icon", ok,
                  f"dragURL={r['dragURL']} alpha={r['alpha']:.2f} image={r['imageSize']} reps={r['imageReps']} "
                  f"state={r['itemState']} labels={r['labels']}")
        report = row(normal_rows, "detour-task418-report.pdf")
        if report:
            check("report.pdf drags the file in ~/Downloads",
                  report["dragURL"] == os.path.expanduser("~/Downloads/detour-task418-report.pdf"), report["dragURL"])
        empty = [i for i in snap["items"] if i["filename"] == "detour-task418-seed-empty.pdf"]
        check("the row saved with an empty path loads with no destination",
              len(empty) == 1 and empty[0]["destination"] is None, json.dumps(empty))
        private_rows = rows_of(private[0]) if private else []
        check("the Private popover lists only its own download",
              [r["item"] for r in private_rows] == ["detour-task418-notes (1).zzqq"],
              json.dumps([r["item"] for r in private_rows]))
        if private_rows:
            r = private_rows[0]
            check("the Private download's icon drags its file", r["dragURL"] is not None and r["alpha"] == 1,
                  f"dragURL={r['dragURL']}")
        check("the normal popover does not list the Private download",
              not any(r["item"] == "detour-task418-notes (1).zzqq" for r in normal_rows))

        # 3. Dark appearance.
        call("set_appearance", appearance="dark")
        dark = wait_for(lambda: (lambda s: s if s and all("Dark" in r["appearance"] for p in s["popovers"]
                                                           for r in p["rows"]) else None)(read_probe()), 10)
        check("rows follow a dark appearance", dark is not None)
        if dark:
            shutil.copy(probe, os.path.join(out_dir, "probe-dark.json"))
        call("set_appearance", appearance="light")
        return 0 if all(ok for _, ok, _ in results) else 1
    finally:
        stop(detour)
        server.terminate()
        remove_webkit_storage(support, data_dir)
        shutil.rmtree(support, ignore_errors=True)
        for key in (f"NSWindow Frame BrowserWindow-{data_dir}", f"NSSplitView Subview Frames BrowserSplitView-{data_dir}"):
            subprocess.run(["defaults", "delete", "com.detourbrowser.mac", key], capture_output=True)
        subprocess.run(["defaults", "delete", f"com.detourbrowser.mac.{data_dir}"], capture_output=True)
        plist = os.path.expanduser(f"~/Library/Preferences/com.detourbrowser.mac.{data_dir}.plist")
        if os.path.exists(plist):
            os.remove(plist)
        for path in glob.glob(os.path.expanduser("~/Downloads/detour-task418-*")):
            os.remove(path)
        with open(os.path.join(out_dir, "summary.txt"), "w") as f:
            for name, ok, detail in results:
                f.write(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail else "") + "\n")


if __name__ == "__main__":
    sys.exit(main())
