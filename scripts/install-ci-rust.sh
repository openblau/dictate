#!/bin/bash
set -euo pipefail

# Installs a standalone, SHA-256 digest-pinned Rust toolchain (rustc, cargo,
# aarch64-apple-darwin std, x86_64-apple-darwin std) into a per-job cache
# directory so self-hosted CI runners never depend on rustup or mutate $HOME.

RUST_VERSION='1.92.0'
RUSTC_SHA256='15dee753c9217dff4cf45d734b29dc13ce6017d8a55fe34eed75022b39a63ff0'
CARGO_SHA256='bce6e7def37240c5a63115828017a9fc0ebcb31e64115382f5943b62b71aa34a'
STD_ARM64_SHA256='ea619984fcb8e24b05dbd568d599b8e10d904435ab458dfba6469e03e0fd69aa'
STD_X86_64_SHA256='6ce143bf9e83c71e200f4180e8774ab22c8c8c2351c88484b13ff13be82c8d57'

DIST_BASE='https://static.rust-lang.org/dist'
CACHE_ROOT="${DICTATE_CI_TOOL_CACHE:-${HOME:?}/.cache/dictate-tools}"
INSTALL_ROOT="$CACHE_ROOT/rust-$RUST_VERSION"
BIN_DIR="$INSTALL_ROOT/bin"

for command_name in curl shasum tar; do
    command -v "$command_name" >/dev/null 2>&1 || {
        echo "error: required installer command is unavailable: $command_name" >&2
        exit 1
    }
done

toolchain_is_valid() {
    [[ -x "$BIN_DIR/rustc" && -x "$BIN_DIR/cargo" ]] || return 1
    [[ -d "$INSTALL_ROOT/lib/rustlib/aarch64-apple-darwin/lib" ]] || return 1
    [[ -d "$INSTALL_ROOT/lib/rustlib/x86_64-apple-darwin/lib" ]] || return 1
    "$BIN_DIR/rustc" --version | grep -Fq "rustc $RUST_VERSION " || return 1
}

if toolchain_is_valid; then
    printf '%s\n' "$BIN_DIR"
    exit 0
fi

rm -rf -- "$INSTALL_ROOT"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dictate-ci-rust.XXXXXX")"
cleanup() {
    rm -rf -- "$TEMP_DIR"
}
trap cleanup EXIT HUP INT TERM

STAGE_ROOT="$TEMP_DIR/prefix"
mkdir -p "$STAGE_ROOT"

install_component() {
    local archive_name="$1"
    local expected_sha256="$2"
    local url="$DIST_BASE/$archive_name"
    local archive_path="$TEMP_DIR/$archive_name"
    local extract_dir="$TEMP_DIR/extract-${archive_name%.tar.xz}"
    local actual_sha256

    curl --fail --location --retry 3 --retry-all-errors --silent --show-error \
        --output "$archive_path" "$url"
    actual_sha256="$(shasum -a 256 "$archive_path" | awk '{print $1}')"
    [[ "$actual_sha256" == "$expected_sha256" ]] || {
        echo "error: checksum mismatch for $url" >&2
        return 1
    }

    mkdir -p "$extract_dir"
    tar -xJf "$archive_path" -C "$extract_dir" --strip-components=1
    "$extract_dir/install.sh" --prefix="$STAGE_ROOT" --disable-ldconfig >/dev/null
    rm -rf -- "$archive_path" "$extract_dir"
}

install_component "rustc-$RUST_VERSION-aarch64-apple-darwin.tar.xz" "$RUSTC_SHA256"
install_component "cargo-$RUST_VERSION-aarch64-apple-darwin.tar.xz" "$CARGO_SHA256"
install_component "rust-std-$RUST_VERSION-aarch64-apple-darwin.tar.xz" "$STD_ARM64_SHA256"
install_component "rust-std-$RUST_VERSION-x86_64-apple-darwin.tar.xz" "$STD_X86_64_SHA256"

mkdir -p "$CACHE_ROOT"
mv -- "$STAGE_ROOT" "$INSTALL_ROOT"
toolchain_is_valid || {
    rm -rf -- "$INSTALL_ROOT"
    echo "error: installed Rust toolchain did not report version $RUST_VERSION with arm64 and x86_64 targets" >&2
    exit 1
}

printf '%s\n' "$BIN_DIR"
