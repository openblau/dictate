#!/bin/bash
set -euo pipefail

# Builds the pinned universal (arm64 + x86_64) TinyASR.xcframework from
# dkaraush/tinyasr using a minimal sparse checkout (only Cargo.toml, LICENSE,
# include/, and src/ — never downloading the 1.3 GB models/ tree from GitHub).

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPOSITORY_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd -P)"
PACKAGE_DIR="$REPOSITORY_ROOT/Dictate"
INFO_TEMPLATE="$PACKAGE_DIR/Info.plist"
CANONICAL_DEPENDENCY_MANIFEST="$REPOSITORY_ROOT/dependencies.env"
DEPENDENCY_MANIFEST="${DICTATE_DEPENDENCY_MANIFEST:-$CANONICAL_DEPENDENCY_MANIFEST}"

fail() {
    echo "error: $*" >&2
    exit 1
}

[[ -r "$DEPENDENCY_MANIFEST" ]] || fail "dependency manifest is not readable: $DEPENDENCY_MANIFEST"
[[ -r "$INFO_TEMPLATE" ]] || fail "canonical Info.plist is not readable: $INFO_TEMPLATE"

# shellcheck source=/dev/null
source "$DEPENDENCY_MANIFEST"
[[ -n "${BACKEND_REPOSITORY:-}" ]] || fail "dependency manifest does not define BACKEND_REPOSITORY"
[[ "${BACKEND_REVISION:-}" =~ ^[0-9a-f]{40}$ ]] || fail "BACKEND_REVISION must be a 40-character immutable Git commit"

MINIMUM_SYSTEM_VERSION="$(plutil -extract LSMinimumSystemVersion raw -expect string -o - "$INFO_TEMPLATE")" || \
    fail "canonical Info.plist must define a string LSMinimumSystemVersion"

VENDOR_DIR="$PACKAGE_DIR/Vendor"
XCFRAMEWORK_PATH="$VENDOR_DIR/TinyASR.xcframework"
LICENSE_PATH="$VENDOR_DIR/TinyASR-Apache-2.0.txt"
STAMP_PATH="$VENDOR_DIR/.tinyasr-build-stamp"
EXPECTED_STAMP="${BACKEND_REPOSITORY}@${BACKEND_REVISION}|macos=${MINIMUM_SYSTEM_VERSION}|archs=arm64+x86_64"

if [[ "${DICTATE_FORCE_REBUILD_TINYASR:-0}" != '1' && -d "$XCFRAMEWORK_PATH" && -r "$LICENSE_PATH" && -r "$STAMP_PATH" ]]; then
    if [[ "$(cat "$STAMP_PATH")" == "$EXPECTED_STAMP" ]]; then
        STATIC_LIB="$XCFRAMEWORK_PATH/macos-arm64_x86_64/libtinyasr.a"
        if [[ -f "$STATIC_LIB" ]]; then
            ACTUAL_ARCHS="$(lipo -archs "$STATIC_LIB" 2>/dev/null | tr ' ' '\n' | LC_ALL=C sort | paste -sd ' ' -)"
            if [[ "$ACTUAL_ARCHS" == 'arm64 x86_64' ]]; then
                echo "Verified cached TinyASR.xcframework ($BACKEND_VERSION)"
                exit 0
            fi
        fi
    fi
fi

if ! command -v cargo >/dev/null 2>&1 && [[ -d "${HOME:-}/.cargo/bin" ]]; then
    PATH="$HOME/.cargo/bin:$PATH"
    export PATH
fi

for command_name in git cargo rustc lipo xcodebuild plutil; do
    command -v "$command_name" >/dev/null 2>&1 || \
        fail "required build tool is unavailable: $command_name (install Rust via https://rustup.rs)"
done

RUST_SYSROOT="$(rustc --print sysroot)"
for target in aarch64-apple-darwin x86_64-apple-darwin; do
    if [[ ! -d "$RUST_SYSROOT/lib/rustlib/$target/lib" ]]; then
        command -v rustup >/dev/null 2>&1 || \
            fail "missing Rust target $target and rustup is unavailable"
        echo "==> Installing Rust target $target..."
        rustup target add "$target"
    fi
done

SRC_CACHE="$PACKAGE_DIR/.build/tinyasr-src"
mkdir -p "$PACKAGE_DIR/.build"

if [[ -d "$SRC_CACHE/.git" ]]; then
    CURRENT_HEAD="$(git -C "$SRC_CACHE" rev-parse HEAD 2>/dev/null || true)"
else
    CURRENT_HEAD=''
fi

if [[ "$CURRENT_HEAD" != "$BACKEND_REVISION" ]]; then
    echo "==> Fetching pinned tinyasr source ($BACKEND_REPOSITORY@$BACKEND_REVISION)..."
    rm -rf -- "$SRC_CACHE"
    mkdir -p "$SRC_CACHE"
    git -C "$SRC_CACHE" init --quiet
    git -C "$SRC_CACHE" remote add origin "https://github.com/${BACKEND_REPOSITORY}.git"
    git -C "$SRC_CACHE" config core.sparseCheckout true
    git -C "$SRC_CACHE" sparse-checkout set --no-cone /Cargo.toml /LICENSE /include/ /src/
    git -C "$SRC_CACHE" fetch --quiet --filter=blob:none --depth=1 origin "$BACKEND_REVISION"
    FETCHED_HEAD="$(git -C "$SRC_CACHE" rev-parse FETCH_HEAD)"
    [[ "$FETCHED_HEAD" == "$BACKEND_REVISION" ]] || \
        fail "fetched commit ($FETCHED_HEAD) does not match pinned BACKEND_REVISION ($BACKEND_REVISION)"
    git -C "$SRC_CACHE" checkout --quiet --detach "$BACKEND_REVISION"
fi

[[ -r "$SRC_CACHE/Cargo.toml" && -r "$SRC_CACHE/LICENSE" && -r "$SRC_CACHE/include/tinyasr.h" && -r "$SRC_CACHE/include/tinylid.h" ]] || \
    fail "pinned tinyasr checkout is missing expected source or headers"

CARGO_TARGET_DIR="$PACKAGE_DIR/.build/tinyasr-cargo-target"
export MACOSX_DEPLOYMENT_TARGET="$MINIMUM_SYSTEM_VERSION"

echo "==> Building libtinyasr.a (arm64 + x86_64, macOS $MINIMUM_SYSTEM_VERSION+)..."
cargo build \
    --manifest-path "$SRC_CACHE/Cargo.toml" \
    --target-dir "$CARGO_TARGET_DIR" \
    --release \
    --features c-api \
    --target aarch64-apple-darwin
cargo build \
    --manifest-path "$SRC_CACHE/Cargo.toml" \
    --target-dir "$CARGO_TARGET_DIR" \
    --release \
    --features c-api \
    --target x86_64-apple-darwin

ARM64_LIB="$CARGO_TARGET_DIR/aarch64-apple-darwin/release/libtinyasr.a"
X86_64_LIB="$CARGO_TARGET_DIR/x86_64-apple-darwin/release/libtinyasr.a"
[[ -f "$ARM64_LIB" ]] || fail "missing arm64 static library: $ARM64_LIB"
[[ -f "$X86_64_LIB" ]] || fail "missing x86_64 static library: $X86_64_LIB"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dictate-tinyasr-xcf.XXXXXX")"
cleanup() {
    rm -rf -- "$WORK_DIR"
}
trap cleanup EXIT HUP INT TERM

mkdir -p "$WORK_DIR/headers" "$WORK_DIR/lib"
cp -- "$SRC_CACHE/include/tinyasr.h" "$WORK_DIR/headers/tinyasr.h"
cp -- "$SRC_CACHE/include/tinylid.h" "$WORK_DIR/headers/tinylid.h"
cat > "$WORK_DIR/headers/module.modulemap" <<'EOF'
module CTinyASR {
    header "tinyasr.h"
    header "tinylid.h"
    export *
}
EOF

lipo -create "$ARM64_LIB" "$X86_64_LIB" -output "$WORK_DIR/lib/libtinyasr.a"
xcodebuild -create-xcframework \
    -library "$WORK_DIR/lib/libtinyasr.a" \
    -headers "$WORK_DIR/headers" \
    -output "$WORK_DIR/TinyASR.xcframework" >/dev/null

mkdir -p "$VENDOR_DIR"
rm -rf -- "$XCFRAMEWORK_PATH"
mv -- "$WORK_DIR/TinyASR.xcframework" "$XCFRAMEWORK_PATH"
cp -- "$SRC_CACHE/LICENSE" "$LICENSE_PATH"
chmod u+w "$LICENSE_PATH"
printf '%s\n' "$EXPECTED_STAMP" > "$STAMP_PATH"

echo "==> Built Universal TinyASR.xcframework: $XCFRAMEWORK_PATH"
