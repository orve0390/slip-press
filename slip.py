#!/usr/bin/env python3
"""Helper for the `slip` command: prepares a slip for rendering, then saves and prints the result.

Run `slip`, not this file. `slip` calls it twice around a headless Chrome render:
  slip.py encode SLIP.txt [options]          -> prints the #render= fragment for index.html
  slip.py finish DOM.html SLIP.txt [options] -> saves the PNG, reports its length, prints it unless --preview

Chrome is started by the zsh `slip` script rather than from Python: launched with Python among its parent
processes, headless Chrome took about 5 s longer to finish, for reasons not pinned down.
"""
import argparse, base64, json, os, re, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.abspath(__file__))
APP = os.path.join(ROOT, "mac", "CatPrint.app")
OUT = os.path.join(ROOT, "out")
HEAT = 32768   # 0x8000: full black on this printer
SPEED = 32
PACE_MS = 30   # about the printer's own print speed; with the pause signal honoured, its buffer never overfills


def options(argv):
    ap = argparse.ArgumentParser(prog="slip")
    ap.add_argument("file", help="slip text file")
    ap.add_argument("--font", choices=["mono", "sans"], default="mono")
    ap.add_argument("--size", choices=["s", "m", "l"], default="m")
    ap.add_argument("--no-date", action="store_true")
    ap.add_argument("--frame", action="store_true")
    ap.add_argument("--bold", action="store_true")
    ap.add_argument("--preview", action="store_true", help="render only, don't print")
    ap.add_argument("--copies", type=int, default=1)
    return ap.parse_args(argv)


def read_text(path):
    if not os.path.isfile(path):
        sys.exit(f"No slip file at {path}.")
    text = open(path, encoding="utf-8").read().strip()
    if not text:
        sys.exit("The slip text is empty.")
    return text


def encode(a):
    payload = {"t": read_text(a.file), "f": a.font, "z": a.size, "d": not a.no_date, "fr": a.frame,
               "l": "bold" if a.bold else "normal"}
    print(base64.urlsafe_b64encode(json.dumps(payload).encode()).decode().rstrip("="))


def send(png_path):
    # Another session may be printing: wait for it instead of cutting it off (the printer takes one job at a time).
    busy = lambda: subprocess.run(["pgrep", "-f", "CatPrint.app/Contents/MacOS/catprint"], capture_output=True).returncode == 0
    if busy():
        print("Waiting for another print to finish…", flush=True)
        for _ in range(300):
            if not busy():
                break
            time.sleep(1)
        else:
            sys.exit("Another print job is still running after 5 minutes. Check the printer, then try again.")
    fd, log = tempfile.mkstemp(prefix="slip-catprint-", suffix=".log")   # one log per job
    os.close(fd)
    subprocess.run(["open", "-n", "-W", "--stdout", log, "--stderr", log, APP, "--args",
                    png_path, "384", str(HEAT), str(SPEED), str(PACE_MS)], timeout=360)
    out = open(log).read()
    if "done sending" not in out:
        sys.exit("Printing failed: the printer wasn't found. Turn it on, make sure no phone or browser tab is "
                 "connected to it, and try again." + (f"\nLog: {log}" if out.strip() else ""))
    pauses = out.count("<- 51 78 ae 01 01 00 10")
    print(f"Log: {log}" + (f" (printer asked to pause {pauses}×)" if pauses else ""))


def finish(dom_path, a):
    dom = open(dom_path, encoding="utf-8", errors="replace").read()
    m = re.search(r"SLIPMM=([\d.]+)\s+SLIPPNG=data:image/png;base64,([A-Za-z0-9+/=]+)", dom)
    if not m:
        sys.exit("Rendering failed: Chrome returned no slip image. Check the Mac is online (fonts load from Google).")
    mm, png = float(m.group(1)), base64.b64decode(m.group(2))
    text = read_text(a.file)
    title = (re.search(r"^#\s+(.+)$", text, re.M) or [None, "slip"])[1]
    slug = re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")[:50] or "slip"
    os.makedirs(OUT, exist_ok=True)
    path = os.path.join(OUT, time.strftime("%Y%m%d-%H%M%S-") + slug + ".png")
    open(path, "wb").write(png)
    fits = "fits a passport page" if mm <= 114 else ("fits a regular page" if mm <= 200 else "too long for a regular page")
    print(f"PNG: {path}")
    print(f"Length: {mm:.0f} mm ({fits})")
    if a.preview:
        return
    for i in range(a.copies):
        send(path)
        print(f"Printed {'copy ' + str(i + 1) if a.copies > 1 else 'slip'}.")
        if i + 1 < a.copies:
            time.sleep(2)


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "encode":
        encode(options(sys.argv[2:]))
    elif len(sys.argv) > 3 and sys.argv[1] == "finish":
        finish(sys.argv[2], options(sys.argv[3:]))
    else:
        sys.exit(__doc__)
