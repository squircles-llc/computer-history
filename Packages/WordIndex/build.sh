#!/bin/sh
# Builds the word index's static library with Cargo, for the architectures Xcode asks
# for, and puts it where the app target's linker looks. Run by the app target's script
# phase; Cargo itself decides what has to be compiled again.
set -eu

# Xcode gives scripts a short PATH. Cargo is where rustup or Homebrew's rustup put it.
PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$PATH"
if ! command -v cargo >/dev/null; then
    echo "error: Cargo was not found. Install Rust with rustup (see README.md)." >&2
    exit 1
fi

cd "$SRCROOT/Packages/WordIndex"
output="$TARGET_TEMP_DIR/WordIndex"
export CARGO_TARGET_DIR="$output/target"
export MACOSX_DEPLOYMENT_TARGET

# The libraries built, one for each architecture, as this script's arguments.
set --
for architecture in $ARCHS; do
    case "$architecture" in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
        *) echo "error: no Rust target for architecture $architecture" >&2; exit 1 ;;
    esac
    cargo build --release --locked --target "$target"
    set -- "$@" "$CARGO_TARGET_DIR/$target/release/libwordindex.a"
done
lipo -create "$@" -output "$output/libwordindex.a"
