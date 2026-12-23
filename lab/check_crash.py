#!/usr/bin/env python3
"""Short macOS cleanup check. Only the --self-check child created here receives SIGKILL."""
import argparse
from collections import Counter
from contextlib import ExitStack
import ctypes
import os
from pathlib import Path
import plistlib
import pty
import re
import select
import signal
import socket
import subprocess
import tempfile
import time


lib = ctypes.CDLL("/usr/lib/libproc.dylib")
lib.proc_listchildpids.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
lib.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]


def executable(pid):
    path = ctypes.create_string_buffer(4096)
    if lib.proc_pidpath(pid, path, len(path)) > 0:
        return Path(os.fsdecode(path.value))


def children(parent):
    pids = (ctypes.c_int * 64)()
    lib.proc_listchildpids(parent, pids, ctypes.sizeof(pids))
    return {pid: path for pid in pids if pid > 1 and (path := executable(pid))}


def wait_for_streams(app, output):
    # A PTY makes Swift flush each completed milestone. Do not copy raw output.
    markers = (b"PASS two instance terminals before stall ",
               b"PASS SSH interactive terminal, dual independent loopback forwards and HTTP GET")
    deadline = time.monotonic() + 120
    data = b""
    while app.poll() is None and time.monotonic() < deadline:
        if not select.select([output], [], [], 0.25)[0]:
            continue
        chunk = os.read(output, 8192)
        if not chunk:
            break
        data = (data + chunk)[-16384:]
        if all(marker in data for marker in markers):
            return
    raise SystemExit("FAIL self-check did not reach concurrent terminals and forwards")


def lsof(pids, *filters):
    result = subprocess.run(
        ["/usr/sbin/lsof", "-nP", "-a", "-p", ",".join(map(str, pids)), *filters, "-Fpn"],
        capture_output=True, text=True, timeout=3, check=True)
    pid = None
    for line in result.stdout.splitlines():
        if line.startswith("p"):
            pid = int(line[1:])
        if line.startswith("n") and pid in pids:
            yield pid, line[1:]


def observe(app, root):
    direct = children(app.pid)
    engines = [pid for pid, path in direct.items() if path.name == "kube-engine"]
    if len(engines) != 1:
        raise SystemExit("FAIL expected one engine")
    engine = engines[0]
    guards = children(engine)
    tree = {**direct, **guards}
    for pid, path in guards.items():
        if path.name == "kube-engine":
            tree.update(children(pid))
    expected = Counter({"kube-engine": 2, "kube-lab": 1, "ssh": 1, "zsh": 2})
    tracked = {pid: path for pid, path in tree.items() if path.name in expected}
    if Counter(path.name for path in tracked.values()) != expected:
        raise SystemExit("FAIL expected engine, SSH guard, ssh, lab and two zsh processes")

    sockets = [Path(name) for _, name in lsof([engine], "-U")
               if re.fullmatch(r"(?:/private)?/tmp/kh-[0-9A-Fa-f-]{36}/rpc", name)]
    if len(set(sockets)) != 1 or not sockets[0].is_socket():
        raise SystemExit("FAIL missing engine Unix socket")
    runtime = sockets[0].parent
    configs = list(runtime.glob("context-*/kubeconfig"))
    homes = list(runtime.glob("context-*/home-*"))
    labs = list(root.glob("macubernetes-lab-*"))
    if (len(configs) != 2 or len(homes) != 2 or len(labs) != 1
            or {p.parent for p in configs} != {p.parent for p in homes}
            or not all(p.is_dir() for p in homes)
            or not all(p.is_file() and p.stat().st_mode & 0o777 == 0o600 for p in configs)
            or not (labs[0] / "kubeconfig").is_file()):
        raise SystemExit("FAIL missing isolated context files or Lab")

    ports = {}
    for pid, name in lsof(tracked, "-iTCP", "-sTCP:LISTEN"):
        if not re.fullmatch(r"127\.0\.0\.1:[0-9]+", name):
            raise SystemExit("FAIL unexpected non-loopback listener")
        ports[int(name.split(":")[1])] = pid
    # Two local HTTPS context proxies, two Pod forwards, the SSH tunnel,
    # and three Lab endpoints (SSH plus the two Kubernetes simulators).
    if (list(ports.values()).count(engine) != 4
            or Counter(tracked[pid].name for pid in ports.values()) != {"kube-engine": 4, "ssh": 1, "kube-lab": 3}):
        raise SystemExit("FAIL missing concurrent loopback listeners")
    if app.poll() is not None or any(executable(pid) != path for pid, path in tracked.items()):
        raise SystemExit("FAIL process tree changed before crash")
    return tracked, [*configs, *homes, *sockets, runtime, *labs], ports


def check_cleanup(app, tracked, paths, ports):
    start = time.monotonic()
    app.kill()
    if app.wait(timeout=5) != -signal.SIGKILL:
        raise SystemExit("FAIL child did not exit via SIGKILL")
    while True:
        alive = [path.name for pid, path in tracked.items() if executable(pid) == path]
        remaining = sum(os.path.lexists(p) for p in paths)
        if not alive and not remaining:
            break
        if time.monotonic() - start > 6:
            raise SystemExit(f"FAIL leaked processes {alive} or {remaining} paths")
        time.sleep(0.01)
    with ExitStack() as stack:
        for port in ports:
            listener = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_STREAM))
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind(("127.0.0.1", port))
            listener.listen(1)
    elapsed = (time.monotonic() - start) * 1000
    print(f"PASS forced exit in {elapsed:.1f} ms: {len(tracked)} descendants gone, two terminal homes and "
          f"kubeconfigs, Unix socket, runtime and Lab removed, {len(ports)} loopback ports rebound")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    args = parser.parse_args()
    bundle = args.app.resolve(strict=True) / "Contents"
    info = plistlib.loads((bundle / "Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != "com.vibecodingworks.macubernetes":
        parser.error("expected a Macubernetes app")
    with tempfile.TemporaryDirectory(prefix="kh-exit-", dir="/tmp") as root:
        env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": root, "TMPDIR": root, "KH_QA_ROOT": root}
        output, slave = pty.openpty()
        try:
            app = subprocess.Popen([bundle / "MacOS/Macubernetes", "--self-check"], env=env,
                                   stdin=subprocess.DEVNULL, stdout=slave, stderr=slave)
            try:
                wait_for_streams(app, output)
                check_cleanup(app, *observe(app, Path(root)))
            finally:
                if app.poll() is None:
                    app.kill()
                    app.wait(timeout=5)
        finally:
            os.close(slave)
            os.close(output)


if __name__ == "__main__":
    main()
