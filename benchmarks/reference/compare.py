"""Compare two AkiTTY revisions with the official libghostty-vt on Apple Silicon."""

import argparse
import ctypes as c
import datetime
import hashlib
import itertools
import json
import platform
import re
import shutil
import statistics
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
FIXTURE = HERE.parent / "workloads.json"
GHOSTTY_SHA256 = "c0f9631277f726154c8f521954d17cdc41aac4626fc0df8cf925a19ee58e829b"
GRIDS, FEEDS, WARMUPS, SAMPLES = 32, 4, 3, 24


def output(*args):
    return subprocess.check_output(args, text=True, cwd=ROOT).strip()


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fingerprints():
    crate = ROOT / "crates/akitty-vt"
    sources = [*crate.rglob("*.rs"), crate / "Cargo.toml", ROOT / "Cargo.toml",
               ROOT / "Cargo.lock", FIXTURE, *HERE.glob("*.c"), HERE / "akitty.rs", Path(__file__)]
    return {str(p.resolve().relative_to(ROOT)): sha(p) for p in sorted(sources)}


def compile_adapter(tmp, name, *inputs):
    target = tmp / f"{name}.dylib"
    subprocess.run(["clang", "-O3", "-dynamiclib", HERE / "timer.c", *inputs, "-o", target], check=True)
    return target


def build_rust(tmp, name, source):
    work = tmp / name
    work.mkdir()
    shutil.copy(HERE / "akitty.rs", work / "lib.rs")
    (work / "Cargo.toml").write_text(f"""[workspace]
[package]
name = "feed"
version = "0.0.0"
edition = "2024"
[lib]
path = "lib.rs"
crate-type = ["staticlib"]
[dependencies]
akitty-vt = {{ path = {json.dumps(str(source / "crates/akitty-vt"))} }}
[profile.release]
lto = "thin"
codegen-units = 1
""")
    # Inherit the workspace pins. Cargo prunes unrelated workspace packages.
    shutil.copy(source / "Cargo.lock", work / "Cargo.lock")
    subprocess.run(["cargo", "build", "--offline", "--release", "--target-dir", "target"],
                   cwd=work, check=True)
    return compile_adapter(tmp, name, work / "target/release/libfeed.a")


def build(tmp, archive, revision, dev):
    if sha(archive) != GHOSTTY_SHA256:
        raise ValueError("Expected the official libghostty-vt 1.0.1 XCFramework ZIP")
    subprocess.run(["ditto", "-x", "-k", archive, tmp], check=True)
    ghost = tmp / "ghostty-vt.xcframework/macos-arm64_x86_64"
    old = tmp / "baseline"
    old.mkdir()
    snapshot = subprocess.check_output(["git", "archive", revision, "Cargo.toml", "Cargo.lock",
                                        "crates", "rust-toolchain.toml"], cwd=ROOT)
    subprocess.run(["tar", "-xf", "-", "-C", old], input=snapshot, check=True)
    paths = {
        "before": build_rust(tmp, "before", old),
        "after": build_rust(tmp, "after", ROOT),
        "ghostty": compile_adapter(tmp, "ghostty", HERE / "ghostty.c",
                                   "-I", ghost / "Headers", ghost / "libghostty-vt.a"),
    }
    if dev:
        paths["ghostty_dev"] = compile_adapter(tmp, "ghostty_dev", HERE / "ghostty.c",
                                               "-I", dev / "include", dev / "lib/libghostty-vt.a")
    return paths


def load(name, path):
    lib = c.CDLL(str(path))
    if name.startswith("ghostty"):
        lib.verify_build.argtypes = [c.c_char_p]
        lib.verify_build.restype = c.c_bool
        version = b"1.0.1" if name == "ghostty" else b"1.0.2-dev+f3e1f65bb"
        if not lib.verify_build(version):
            raise ValueError(f"Expected {version} with ReleaseFast and SIMD")
    measure = lib.measure
    measure.argtypes = [c.c_char_p, c.c_size_t, c.c_int, c.c_int, c.POINTER(c.c_uint32)]
    measure.restype = c.c_uint64
    return measure


def compare(engines, payload, probe=False):
    grids, feeds = (1, 1) if probe else (GRIDS, FEEDS)
    orders = [tuple(engines)] if probe else list(itertools.permutations(engines))
    if not probe and len(engines) == 3:
        orders *= 2
    size = grids * feeds * len(payload)
    buf = (c.c_uint32 * (5 + 40 * 120 * 33))()
    expected = None
    runs = []
    rates = {k: [] for k in engines}
    for order in orders:
        for engine in order:
            times = []
            for i in range(1 if probe else WARMUPS + SAMPLES):
                ns = engines[engine](payload, len(payload), grids, feeds, buf)
                if not 5 < buf[4] <= len(buf) or (not probe and not ns):
                    raise ValueError(f"Invalid sample for {engine}")
                state = c.string_at(buf, 4 * buf[4])
                if expected is None:
                    expected = state
                if expected != state:
                    raise ValueError(f"Grid state mismatch for {engine} after {payload[:60]!r}")
                if i >= WARMUPS:
                    times.append(ns)
            if not probe:
                rate = size * 1e9 / (1048576 * statistics.median(times))
                rates[engine].append(rate)
                runs.append(dict(engine=engine, mib_s=round(rate, 4), ns=times))
    result = dict(cursor_history_screen=buf[:4], state_sha256=hashlib.sha256(expected).hexdigest())
    if not probe:
        result.update(bytes_per_sample=size, runs=runs,
                      median_mib_s={k: round(statistics.median(v), 2) for k, v in rates.items()})
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("result", type=Path)
    parser.add_argument("--baseline", default="b11a2f429d7a5248732b338fa949290bdfccc304")
    parser.add_argument("--dev", type=Path, help="Zig installation prefix for libghostty-vt at f3e1f65bb")
    args = parser.parse_args()
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        parser.error("Run on Apple Silicon macOS")
    if args.result.exists():
        parser.error("Choose a new result path")
    cfg = json.loads(FIXTURE.read_text())
    if [cfg[k] for k in ("cols", "rows", "history", "grapheme_support")] != [120, 40, 1000, True]:
        raise ValueError("The adapters require 120x40, history 1000 and grapheme support")
    before = output("git", "rev-parse", "--verify", "--end-of-options", args.baseline + "^{commit}")
    inputs = fingerprints()
    with tempfile.TemporaryDirectory() as directory:
        paths = build(Path(directory), args.archive.resolve(), before, args.dev)
        engines = {k: load(k, v) for k, v in paths.items()}
        result = dict(date=str(datetime.date.today()), baseline=before,
                      head=output("git", "rev-parse", "HEAD"),
                      modified_vt=bool(output("git", "status", "--porcelain", "crates/akitty-vt")),
                      cpu=output("sysctl", "-n", "machdep.cpu.brand_string"),
                      macos=output("sw_vers", "-productVersion"), build=output("sw_vers", "-buildVersion"),
                      rust=output("rustc", "-V"), clang=output("clang", "--version").splitlines()[0],
                      libghostty_vt="1.0.1", xcframework_sha256=GHOSTTY_SHA256, inputs=inputs,
                      dylib_sha256={k: sha(p) for k, p in paths.items()},
                      grids=GRIDS, feeds=FEEDS, warmups=WARMUPS, samples=SAMPLES, probes={}, workloads={})
        if args.dev:
            result["dev"] = dict(version="1.0.2-dev+f3e1f65bb",
                                 sha256=sha(args.dev / "lib/libghostty-vt.a"))
        for probe in ["\x1b[38;2;80;180;240mX", "\x1b[?1049hX", "中", "中é", "中é👩🏽‍💻", "中é👩🏽‍💻🇯🇵"]:
            result["probes"][probe] = compare(engines, probe.encode(), probe=True)
        for case in cfg["workloads"]:
            pattern = case["pattern"].encode()
            payload = pattern * (cfg["chunk_bytes"] // len(pattern))
            data = compare(engines, payload)
            result["workloads"][case["id"]] = data
            print(case["id"], data["median_mib_s"], flush=True)
    if inputs != fingerprints() or result["head"] != output("git", "rev-parse", "HEAD"):
        raise ValueError("Inputs changed during timing")
    with args.result.open("x") as file:
        # Keep each pass's raw nanosecond timings on a single line.
        pretty = json.dumps(result, ensure_ascii=False, indent=2)
        file.write(re.sub(r'\[\s*\d+(?:,\s*\d+)*\s*\]', lambda m: json.dumps(json.loads(m[0])), pretty))
        file.write("\n")


if __name__ == "__main__":
    main()
