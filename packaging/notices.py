#!/usr/bin/env python3
"""Generate THIRD_PARTY_NOTICES.txt after resolving Swift packages on the release Mac.

Run from the repository root with python3 packaging/notices.py. Pass --checkouts
when using a non-default SwiftPM scratch directory. Go only lists production
dependencies. curl retrieves three checksum-pinned upstream license files.
"""
import argparse
from collections import defaultdict
import hashlib
import json
from pathlib import Path
import re
import subprocess
from textwrap import dedent

ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / "THIRD_PARTY_NOTICES.txt"
DOCUMENT = re.compile(r"(?:licen[cs]e|notices?|patents|copying|copyright)(?:[._-][\w.-]+)?$", re.I)
COPYRIGHT = re.compile(r"^[ /#*\t;]*(Copyright\s+(?:\([cC]\)\s*|©\s*)?\d{4}.*)", re.M | re.I)
PERMISSION = re.compile(r"permission is hereby granted|redistribution and use in source|"
                        r"permission to use, copy|permission is granted to anyone|"
                        r"binary distributions include the above copyright", re.I)
COMMENTS = re.compile(r"/\*(.*?)\*/|((?:^[ \t]*//[^\n]*(?:\n|$))+)", re.M | re.S)


def add_file(documents, root, file):
    if not file.is_file() or file.is_symlink() or not DOCUMENT.fullmatch(file.name):
        return
    if file.suffix in (".go", ".swift", ".h", ".c"):
        return
    documents[file.read_text(encoding="utf-8").strip()].add(file.relative_to(root).as_posix())


def add_headers(documents, root, files):
    """Keep copyright lines and complete permissive notices embedded in source comments."""
    owners = set()
    for file in files:
        text = file.read_text(encoding="utf-8", errors="replace")
        owners.update(line.rstrip(" */\t") for line in COPYRIGHT.findall(text))
        if not PERMISSION.search(text):
            continue
        for match in COMMENTS.finditer(text):
            comment = match.group(1) or match.group(2)
            if not PERMISSION.search(comment):
                continue
            lines = re.sub(r"^[ \t]*(?://|\*) ?", "", comment, flags=re.M)
            # Extract the notice without the mathematical documentation following it.
            if "Sun Microsystems" in lines and "is preserved." in lines:
                start = lines.index("Copyright (C)")
                lines = lines[start:lines.index("is preserved.") + len("is preserved.")]
            documents[dedent(lines).strip()].add(file.relative_to(root).as_posix() + " (notice)")
    if owners:
        documents["\n".join(sorted(owners))].add("Source copyright notices")


def add_remote(documents, project, revision, expected):
    url = f"https://raw.githubusercontent.com/{project}/{revision}/LICENSE"
    data = subprocess.check_output(["curl", "-fsS", "--retry", "2", "--max-time", "25", url])
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError(f"Review changed upstream license at {url}")
    documents[data.decode("utf-8").strip()].add(url)


def swift_packages(checkouts):
    pins = json.loads((ROOT / "Package.resolved").read_text())["pins"]
    state = json.loads((checkouts.parent / "workspace-state.json").read_text())["object"]
    local = {entry["packageRef"]["identity"]: entry for entry in state["dependencies"]}
    for pin in sorted(pins, key=lambda p: p["identity"]):
        name, version = pin["identity"], pin["state"]
        entry = local[name]
        if entry["state"]["checkoutState"]["revision"] != version["revision"]:
            raise ValueError(f"SwiftPM checkout for {name} does not match Package.resolved")
        root = checkouts / entry["subpath"]
        docs = defaultdict(set)
        for file in root.iterdir():
            add_file(docs, root, file)
        sources = []
        for file in (root / "Sources").rglob("*"):
            if file.is_symlink() or not file.is_file():
                continue
            if name == "swift-protobuf" and file.relative_to(root).parts[1] == "protobuf":
                continue  # C++ protoc build tool, not the Swift runtime
            add_file(docs, root, file)
            if file.suffix in (".swift", ".h", ".c", ".cc", ".inc", ".S"):
                sources.append(file)
        add_headers(docs, root, sources)

        # Some Swift packages refer to upstream license files without shipping them.
        if name in ("swift-crypto", "swift-nio-ssl"):
            revision = re.search(r"BoringSSL Commit: ([a-f0-9]{40})", (root / "Package.swift").read_text())[1]
            add_remote(docs, "google/boringssl", revision,
                       "827c8d8fc207c2392794eef9e00fe246f9f61fdcc132556c275be3dd8c3cd97f")
        if name == "swift-nio":
            header = (root / "Sources/CNIOAtomics/src/cpp_magic.h").read_text()
            revision = re.search(r"18sg/uSHET/blob/([a-f0-9]{40})/", header)[1]
            add_remote(docs, "18sg/uSHET", revision,
                       "62a279b6a64b37680b691436c3ac1c0f6e8eeb81d8ad0a05c1dfc68f2c9ca28a")
        yield f"{name} {version['version']}", pin["location"] + " @ " + version["revision"], docs


def go_packages():
    roots, files, helpers = {}, defaultdict(set), defaultdict(set)
    fields = ["GoFiles", "CgoFiles", "CFiles", "HFiles", "SFiles", "CXXFiles"]
    for helper in ("engine", "lab"):
        def go(*args):
            return subprocess.check_output(["go", *args], cwd=ROOT / helper, text=True)

        env = json.loads(go("env", "-json", "GOROOT", "GOVERSION", "GOOS"))
        if env["GOOS"] != "darwin":
            raise ValueError("Regenerate notices for the macOS target")
        records = go("list", "-mod=readonly", "-deps", "-json=Standard,Dir,Module," + ",".join(fields), ".")
        for pkg in json.loads("[" + records.replace("}\n{", "},{") + "]"):
            if pkg.get("Standard"):
                name, root = "Go runtime and standard library " + env["GOVERSION"], Path(env["GOROOT"])
            else:
                module = pkg["Module"]
                if module.get("Main"):
                    continue
                if module.get("Replace"):
                    raise ValueError(f"Review replacement for {module['Path']}")
                name = module["Path"] + " " + module["Version"]
                root = Path(module["Dir"])
            roots[name] = root
            helpers[name].add("kube-" + helper)
            for field in fields:
                files[name].update(Path(pkg["Dir"]) / file for file in pkg.get(field, []))

    for name, root in sorted(roots.items()):
        docs = defaultdict(set)
        # Also cover third-party forks nested below module and runtime roots.
        folders = {root}
        for file in files[name]:
            folder = file.parent
            file.relative_to(root)
            while folder not in folders:
                folders.add(folder)
                folder = folder.parent
        for folder in folders:
            for file in folder.iterdir():
                add_file(docs, root, file)
        add_headers(docs, root, files[name])
        yield name, ", ".join(sorted(helpers[name])), docs


def generate(checkouts):
    parts = [
        "Macubernetes\nThird-party notices\n===================",
        "The Swift inventory covers all pinned SwiftPM packages, including packages\n"
        "that may be unused on a particular platform. The Go inventory covers the\n"
        "production imports of the two macOS helpers and their runtime.\n\n"
        "Document numbers refer to the full texts below. Identical texts are printed\n"
        "once. These notices describe upstream components only.",
    ]
    identifiers = {}
    for heading, packages in (("Swift packages", swift_packages(checkouts)),
                              ("Go dependencies", go_packages())):
        parts.append(heading + "\n" + "-" * len(heading))
        for name, origin, docs in packages:
            names = {source for names in docs.values() for source in names}
            if not any(re.fullmatch(r"LICEN[CS]E(?:\.txt|\.md)?", source, re.I) for source in names):
                raise ValueError(f"Missing primary license for {name}")
            lines = [name, "  " + origin]
            for text, sources in sorted(docs.items(), key=lambda pair: sorted(pair[1])):
                index = identifiers.setdefault(text, len(identifiers) + 1)
                lines.extend(f"  [{index:03d}] {source}" for source in sorted(sources))
            parts.append("\n".join(lines))
    parts.append("License texts and notices\n=========================")
    for text, index in identifiers.items():
        parts.append(f"[{index:03d}]\n" + "-" * 72 + "\n" + text)
    return "\n\n".join(parts) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkouts", type=Path, default=ROOT / ".build/checkouts")
    parser.add_argument("--check", action="store_true", help="Fail if notices are stale")
    args = parser.parse_args()
    notices = generate(args.checkouts.resolve())
    if args.check:
        if OUTPUT.read_text(encoding="utf-8") != notices:
            raise SystemExit("THIRD_PARTY_NOTICES.txt needs regeneration")
    else:
        OUTPUT.write_text(notices, encoding="utf-8")
    print(f"{OUTPUT.name} ready")
