#!/usr/bin/env python3
"""Run a finite macOS endurance check. Observe only the child launched here and its descendants."""
import argparse
import ctypes
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import time

lib = ctypes.CDLL("/usr/lib/libproc.dylib")
lib.proc_listchildpids.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
lib.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]


def descendants(parent):
    seen = {parent: "Macubernetes"}
    pending = [parent]
    while pending:
        proc = pending.pop()
        pids = (ctypes.c_int * 64)()
        if lib.proc_listchildpids(proc, pids, ctypes.sizeof(pids)) <= 0:
            continue
        for child in pids:
            if child <= 1 or child in seen:
                continue
            path = ctypes.create_string_buffer(4096)
            if lib.proc_pidpath(child, path, len(path)) <= 0:
                continue
            name = Path(os.fsdecode(path.value)).name
            if name in ("kube-engine", "kube-lab", "ssh"):
                seen[child] = name
                pending.append(child)
    return seen


def snapshot(root):
    names = descendants(root)
    usage = subprocess.run(
        ["/bin/ps", "-o", "pid=,rss=,pcpu=", "-p", ",".join(map(str, names))],
        capture_output=True, text=True, env={"LC_ALL": "C"}, check=False)
    samples = []
    for line in usage.stdout.splitlines():
        pid, rss, cpu = line.split()
        if int(pid) not in names:
            continue
        descriptors = subprocess.run(
            ["/usr/sbin/lsof", "-nP", "-a", "-p", pid, "-Ff"],
            capture_output=True, text=True, check=False)
        count = sum(r.startswith("f") and r[1:].isdigit() for r in descriptors.stdout.splitlines())
        samples.append({"name": names[int(pid)], "rssKiB": int(rss), "cpu": float(cpu), "fd": count})
    app = [s for s in samples if s["name"] != "kube-lab"]
    return {"rssKiB": sum(s["rssKiB"] for s in app), "cpu": round(sum(s["cpu"] for s in app), 2),
            "fd": sum(s["fd"] for s in app), "processes": samples}


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--idle", type=int, default=1800, help="seconds without UI actions")
    parser.add_argument("--mixed", type=int, default=28800, help="seconds of mixed interaction")
    parser.add_argument("--pods", type=int, choices=(1000, 10000), default=1000)
    args = parser.parse_args()
    bundle = args.app.resolve(strict=True) / "Contents"
    plist = plistlib.loads((bundle / "Info.plist").read_bytes())
    if plist.get("CFBundleIdentifier") != "com.vibecodingworks.macubernetes":
        parser.error("expected a Macubernetes app")
    if not 0 <= args.idle <= 1800 or not 0 <= args.mixed <= 28800:
        parser.error("expected idle 0...1800 and mixed 0...28800")
    with tempfile.TemporaryDirectory(prefix="khq-", dir="/tmp") as folder:
        env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": folder, "TMPDIR": folder,
               "KH_QA_ROOT": folder, "KH_QA_PODS": str(args.pods),
               "KH_QA_IDLE_SECONDS": str(args.idle), "KH_QA_MIXED_SECONDS": str(args.mixed)}
        start = time.monotonic()
        testlog = Path(folder) / "qa.log"
        with testlog.open("wb") as f:
            process = subprocess.Popen([bundle / "MacOS/Macubernetes", "--self-check"], env=env,
                                       stdout=f, stderr=subprocess.STDOUT)
            try:
                while process.poll() is None:
                    elapsed = int(time.monotonic() - start)
                    print(json.dumps({"elapsed": elapsed, **snapshot(process.pid)}), flush=True)
                    if elapsed > args.idle + args.mixed + 360:
                        raise TimeoutError("isolated endurance check timed out")
                    try:
                        process.wait(timeout=30 if elapsed > 90 else 10)
                    except subprocess.TimeoutExpired:
                        pass
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
        output = testlog.read_text(errors="replace")
        for row in output.splitlines():
            if row.startswith(("BEGIN ", "FAIL ", "PASS endurance", "PASS Macubernetes", "SAMPLE ")):
                print(row)
        for label, seconds in (("mixed", args.mixed), ("idle", args.idle)):
            if seconds and "PASS endurance " + label not in output:
                raise SystemExit("Missing endurance result for " + label)
        if process.returncode != 0 or "PASS Macubernetes" not in output:
            raise SystemExit("Self-check did not finish successfully")


if __name__ == "__main__":
    run()
