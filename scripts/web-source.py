#!/usr/bin/env python3
"""Export or compare the private AkiTTY Web sources used by AX Code Desktop."""

import argparse
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys


REPOSITORY = "https://github.com/defai-digital/akitty"
PACKAGE = "packages/akitty-web"
ROOT_FILES = {
    "ENGINE_LICENSES.txt", "LICENSE", "LICENSE-GHOSTTY", "PROVENANCE.md", "README.md",
    "akitty-vt.wasm", "scripts/build-wasm.sh", "tsconfig.json", "vitest.config.ts", "wasm-provenance.json",
}
HOST_FILES = {"package.json", "UPSTREAM.md", "scripts/verify-source.mjs"}
MAX_FILE, MAX_TOTAL = 1024 * 1024, 4 * 1024 * 1024


def git(*args):
    return subprocess.check_output(["git", "--no-replace-objects", *args],
                                   cwd=Path(__file__).resolve().parent, timeout=15)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def check_identity(data, version):
    package = json.loads(data)
    exports = {".": {"types": "./types/index.d.ts", "default": "./lib/index.ts"},
               "./akitty-vt.wasm": "./akitty-vt.wasm"}
    if (package.get("name") != "@ax-code/akitty-web" or package.get("private") is not True
            or package.get("type") != "module" or package.get("license") != "MIT"
            or package.get("version") != version or package.get("exports") != exports):
        raise ValueError("Unexpected Web package identity, exports or version")


def check_tag(commit, tag):
    if not re.fullmatch(r"v[0-9]{1,6}(\.[0-9]{1,6}){2}", tag):
        raise ValueError("Expected a native release tag")
    try:
        tagged = git("rev-parse", "--verify", "--quiet", "refs/tags/" + tag + "^{commit}")
    except subprocess.CalledProcessError as error:
        raise ValueError("Missing local release tag") from error
    if tagged.decode().strip() != commit:
        raise ValueError("Release tag does not identify this commit")


def allowed_mode(name, mode):
    # The Rust linker marks the WASM executable. Desktop imports it as
    # a data asset and only preserves execute permission on the builder.
    if name == "akitty-vt.wasm":
        return mode in ("100644", "100755")
    return mode == ("100755" if name == "scripts/build-wasm.sh" else "100644")


def snapshot(commit, version, tag=None):
    if not re.fullmatch("[0-9a-f]{40}", commit) or not re.fullmatch(r"[0-9]{1,6}(\.[0-9]{1,6}){2}", version):
        raise ValueError("Supply the full commit hash and the Web package version")
    if git("cat-file", "-t", commit) != b"commit\n":
        raise ValueError("Expected a commit object")
    if tag is not None:
        check_tag(commit, tag)
    files = {}
    total = 0
    # Derive paths, modes and bytes from the pinned tree. Never use a
    # candidate manifest as an instruction to open a file or run a builder.
    tree = git("ls-tree", "--full-tree", "-rlz", commit + ":" + PACKAGE)
    for record in tree.rstrip(b"\0").split(b"\0"):
        metadata, name = record.decode("utf-8").split("\t", 1)
        if name not in ROOT_FILES | {"package.json"} and not name.startswith(("lib/", "types/", "test/")):
            continue
        mode, kind, blob, size = metadata.split()
        if (not re.fullmatch(r"(?:[A-Za-z0-9_-]+/){0,8}[A-Za-z0-9_-][A-Za-z0-9_.-]*", name)
                or len(name) > 180 or not allowed_mode(name, mode) or kind != "blob"
                or not re.fullmatch("[0-9a-f]{40}", blob) or not 0 <= int(size) <= MAX_FILE):
            raise ValueError("Invalid source file in the pinned tree")
        total += int(size)
        if total > MAX_TOTAL or len(files) >= 200:
            raise ValueError("Web source snapshot is too large")
        data = git("cat-file", "blob", blob)
        if len(data) != int(size):
            raise ValueError(f"Size mismatch for {name}")
        files[name] = data
    required = ROOT_FILES | {"package.json", "lib/index.ts", "types/index.d.ts", "test/setup.ts"}
    if not required.issubset(files):
        raise ValueError("Missing required Web source files")
    check_identity(files.pop("package.json"), version)
    stamp = json.loads(files["wasm-provenance.json"])
    if (stamp.get("schema") != 1 or stamp.get("engine") != "akitty-vt" or stamp.get("abi") != 1
            or stamp.get("artifact") != "akitty-vt.wasm" or stamp.get("sha256") != digest(files["akitty-vt.wasm"])):
        raise ValueError("Unexpected Web engine or WASM digest")
    manifest = dict(repository=REPOSITORY, commit=commit, directory=PACKAGE, version=version,
                    files={name: digest(contents) for name, contents in sorted(files.items())})
    if tag is not None:
        manifest["releaseTag"] = tag
    files["SOURCE.json"] = (json.dumps(manifest, indent=2) + "\n").encode()
    return files


def export(root, files, version):
    # Roll back only paths we created. A partial write must not leave a
    # seemingly complete import or overwrite an earlier host snapshot.
    with ExitStack() as pending:
        root.mkdir(mode=0o700)
        pending.callback(root.rmdir)
        folders = {root}
        for name, data in files.items():
            path = root / name
            for parent in reversed(Path(name).parents):
                folder = root / parent
                if folder not in folders:
                    folder.mkdir()
                    pending.callback(folder.rmdir)
                    folders.add(folder)
            with path.open("xb") as output:
                pending.callback(path.unlink)
                output.write(data)
            if name == "scripts/build-wasm.sh":
                path.chmod(0o755)
        verify(root, files, version)
        pending.pop_all()


def verify(root, files, version, desktop=False):
    if not stat.S_ISDIR(root.lstat().st_mode):
        raise ValueError("Expected a Web source directory")
    remaining = set(files) | (HOST_FILES if desktop else set())
    directories = {str(parent) for name in remaining for parent in Path(name).parents if parent != Path(".")}

    def visit(folder):
        for path in folder.iterdir():
            name = path.relative_to(root).as_posix()
            mode = path.lstat().st_mode
            if desktop and name == "node_modules" and stat.S_ISDIR(mode):
                continue  # The host's dependency installation is outside the snapshot.
            if name in directories and stat.S_ISDIR(mode):
                visit(path)
                continue
            if name not in remaining or not stat.S_ISREG(mode):
                raise ValueError(f"Unexpected path or file type: {name}")
            remaining.remove(name)
            if bool(mode & 0o111) != (name == "scripts/build-wasm.sh") and name not in HOST_FILES:
                raise ValueError(f"Wrong executable bit: {name}")
            with open(path, "rb", opener=lambda file, flags: os.open(file, flags | os.O_NOFOLLOW | os.O_NONBLOCK)) as source:
                if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
                    raise ValueError(f"Expected a regular file: {name}")
                data = source.read(MAX_FILE + 1)
            if len(data) > MAX_FILE:
                raise ValueError(f"Excessive source file: {name}")
            if name == "package.json":
                check_identity(data, version)
            elif name == "UPSTREAM.md":
                pins = json.loads(files["SOURCE.json"])
                link = f"{REPOSITORY}/tree/{pins['commit']}/{PACKAGE}"
                note = data.decode("utf-8")
                if (not re.search(r"(?:^|[\s(<`])" + re.escape(link) + r"(?=$|[\s)>`])", note)
                        or not re.search(r"(?<![\w.])" + re.escape(version) + r"(?![\w.\-+])", note)):
                    raise ValueError("Desktop provenance must name the selected commit and package version")
            elif name == "scripts/verify-source.mjs":
                if not data.strip():
                    raise ValueError("Missing Desktop verification hook")
            elif data != files[name]:
                raise ValueError(f"Source mismatch: {name}")

    visit(root)
    if remaining:
        raise ValueError("Missing source files: " + ", ".join(sorted(remaining)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["export", "verify", "verify-desktop"])
    parser.add_argument("commit", help="full SHA of an independently selected AkiTTY commit")
    parser.add_argument("version", help="expected private Web version, for example 0.6.12")
    parser.add_argument("directory", type=Path)
    parser.add_argument("--release-tag", help="include and check this local release tag in SOURCE.json")
    args = parser.parse_args()
    files = snapshot(args.commit, args.version, args.release_tag)
    if args.action == "export":
        export(args.directory, files, args.version)
    else:
        verify(args.directory, files, args.version, desktop=args.action == "verify-desktop")
    print(f"AkiTTY Web {args.version}: {len(files) - 1} files verified at {args.commit}")
    print(f"SOURCE.json SHA-256 {digest(files['SOURCE.json'])}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, AttributeError, subprocess.SubprocessError) as error:
        sys.exit(f"Web source check failed: {error}")
