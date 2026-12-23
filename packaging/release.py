#!/usr/bin/env python3
"""Build and verify two single-architecture DMGs. Never upload or tag a release."""
import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import platform
import plistlib
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
APP = "Macubernetes.app"
BUNDLE = "com.vibecodingworks.macubernetes"
ARCHES = {"arm64": "Apple Silicon", "x86_64": "Intel"}
PROGRAMS = ("MacOS/Macubernetes", "Helpers/kube-engine", "Helpers/kube-lab")
VERSION = r"[0-9]+\.[0-9]+\.[0-9]+"
PRODUCT = re.compile(
    rf"Macubernetes-({VERSION})(?:-rc\.[0-9]+)?"
    r"(?:\.app|-macOS-(?:arm64|x86_64|universal)\.(?:zip|dmg)(?:\.sha256)?)"
)


def version_key(version):
    if not re.fullmatch(VERSION, version):
        raise ValueError(f"Invalid version: {version}")
    return tuple(map(int, version.split(".")))


def app_version(app):
    if app.is_symlink() or not all((app / "Contents" / name).is_file() for name in PROGRAMS):
        raise ValueError(f"Unrecognized application: {app}")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if info["CFBundleIdentifier"] != BUNDLE or info["CFBundleExecutable"] != "Macubernetes":
        raise ValueError(f"Unrecognized application: {app}")
    return info["CFBundleShortVersionString"]


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def release_name(info):
    version = info["CFBundleShortVersionString"]
    version_key(version)
    label = info.get("CFBundleGetInfoString", "")
    candidate = re.fullmatch(rf"Macubernetes {re.escape(version)} RC([1-9][0-9]*)", label)
    if candidate:
        return f"{version}-rc.{candidate[1]}"
    if " RC" in label:
        raise ValueError(f"Unexpected RC label: {label}")
    return version


def verify(app, version, arch):
    if app_version(app) != version:
        raise ValueError(f"Wrong version: {app}")
    expected = plistlib.loads((ROOT / "packaging/Info.plist").read_bytes())
    actual = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if actual["CFBundleVersion"] != expected["CFBundleVersion"] or release_name(actual) != release_name(expected):
        raise ValueError(f"Wrong release build: {app}")
    run("codesign", "--verify", "--strict", "--deep", app)
    for name in PROGRAMS:
        binary = app / "Contents" / name
        if subprocess.check_output(["lipo", "-archs", binary], text=True).strip() != arch:
            raise ValueError(f"Expected only {arch} in {binary}")


def make_image(stage, version, arch, test):
    folder = stage / arch
    verify(folder / APP, version, arch)
    name = release_name(plistlib.loads((folder / APP / "Contents/Info.plist").read_bytes()))
    image = stage / f"Macubernetes-{name}-macOS-{arch}.dmg"
    (folder / "Applications").symlink_to("/Applications")
    run("hdiutil", "create", "-quiet", "-format", "UDZO", "-fs", "HFS+",
        "-volname", f"Macubernetes {version} ({ARCHES[arch]})", "-srcfolder", folder, image)
    run("hdiutil", "verify", "-quiet", image)
    mount = stage / "mounted"
    mount.mkdir(exist_ok=True)
    run("hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount, image)
    try:
        if os.readlink(mount / "Applications") != "/Applications":
            raise ValueError("Incorrect Applications link")
        verify(mount / APP, version, arch)
        if test:
            run(mount / APP / "Contents/MacOS/Macubernetes", "--self-check", timeout=300)
    finally:
        run("hdiutil", "detach", "-quiet", mount)
    print(hashlib.sha256(image.read_bytes()).hexdigest(), image.name, flush=True)
    return image


def publish_local(output, stage, products, version):
    # Only manage this project's named build outputs. Never traverse user directories.
    previous = []
    for path in output.iterdir():
        match = PRODUCT.fullmatch(path.name)
        if not match and path.name != APP:
            continue
        # Keep newer work-in-progress builds outside this release's cleanup.
        if match and version_key(match[1]) > version_key(version) and "-rc." in path.name:
            continue
        if path.is_symlink():
            raise ValueError(f"Refusing to replace a link: {path}")
        if path.suffix == ".app":
            found = app_version(path)
            if match and found != match[1]:
                raise ValueError(f"Unexpected bundle version in {path}")
            if subprocess.run(["/usr/sbin/lsof", "-t", path / "Contents/MacOS/Macubernetes"],
                              stdout=subprocess.DEVNULL).returncode != 1:
                raise RuntimeError(f"Close {path} before replacing it")
        elif path.is_file():
            found = match[1]
        else:
            raise ValueError(f"Unexpected output: {path}")
        if version_key(found) > version_key(version):
            raise ValueError(f"Refusing to replace newer build {path}")
        previous.append(path)

    # Keep the previous set until all three replacements are installed.
    backup = stage / "previous"
    backup.mkdir()
    installed = []
    try:
        for path in previous:
            path.rename(backup / path.name)
        for src in products:
            installed.append(src.rename(output / src.name))
    except BaseException:
        for path in reversed(installed):
            path.rename(stage / path.name)
        for path in backup.iterdir():
            path.rename(output / path.name)
        raise
    for path in installed:
        print(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "dist")
    parser.add_argument("--built-apps", type=Path, help="Reuse arm64/ and x86_64/ Macubernetes.app builds")
    parser.add_argument("--test-both", action="store_true", help="Run Intel tests under Rosetta as well")
    parser.add_argument("swift_flags", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    version = plistlib.loads((ROOT / "packaging/Info.plist").read_bytes())["CFBundleShortVersionString"]
    version_key(version)
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    host = platform.machine()
    if host not in ARCHES:
        raise ValueError(f"Unsupported build host: {host}")
    flags = args.swift_flags
    if flags[:1] == ["--"]:
        flags = flags[1:]
    with tempfile.TemporaryDirectory(dir=output, prefix=".macubernetes-") as tmp:
        stage = Path(tmp)
        images = []
        for arch in ARCHES:
            (stage / arch).mkdir()
            app = stage / arch / APP
            if args.built_apps:
                run("ditto", args.built_apps / arch / APP, app)
            else:
                run(ROOT / "packaging/build.sh", app, *flags, env=dict(os.environ, MACUBERNETES_ARCH=arch))
            images.append(make_image(stage, version, arch, args.test_both or arch == host))
        lock = os.open(output, os.O_RDONLY)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            publish_local(output, stage, [*images, stage / host / APP], version)
        finally:
            os.close(lock)


if __name__ == "__main__":
    main()
