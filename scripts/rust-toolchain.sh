# Source this file from repository-root build scripts.
# Prefer rustup; accept an exact-version distribution toolchain as well.
akitty_rust_version="$(sed -n 's/^channel = "\([0-9][0-9.]*\)"$/\1/p' rust-toolchain.toml)"
[[ $akitty_rust_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    echo 'rust-toolchain.toml must pin a Rust patch version.' >&2
    exit 1
}
akitty_rust_path="$PATH"
export PATH="$HOME/.cargo/bin:$PATH"
export AKITTY_RUST_DISTRIBUTION=false
if command -v rustup >/dev/null 2>&1 &&
    akitty_rustc="$(rustup which --toolchain "$akitty_rust_version" rustc 2>/dev/null)" &&
    akitty_rustdoc="$(rustup which --toolchain "$akitty_rust_version" rustdoc 2>/dev/null)"; then
    export RUSTUP_TOOLCHAIN="$akitty_rust_version"
    export RUSTC="$akitty_rustc" RUSTDOC="$akitty_rustdoc"
    # Cargo subcommands also resolve tools through PATH. A same-version Homebrew
    # Clippy can otherwise use its own sysroot and miss rustup's WASM libraries.
    export PATH="$(dirname "$RUSTC"):$PATH"
else
    export AKITTY_RUST_DISTRIBUTION=true
    export PATH="$akitty_rust_path"
    export RUSTC="$(command -v rustc || true)"
    export RUSTDOC="$(command -v rustdoc || true)"
fi
[[ -n $RUSTC && $("$RUSTC" --version) == "rustc $akitty_rust_version "* ]] || {
    echo "Rust $akitty_rust_version is required; install the pinned toolchain." >&2
    exit 1
}
[[ $(cargo --version) == "cargo $akitty_rust_version "* ]] || {
    echo "Cargo $akitty_rust_version is required; install the pinned toolchain." >&2
    exit 1
}
