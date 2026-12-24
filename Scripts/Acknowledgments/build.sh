#!/bin/sh
# Writes the app's acknowledgments into its resources as Acknowledgments.json: the Rust
# packages of the word index (each under the package the word index takes that brings it in),
# the source files copied from other projects and the models the app runs, each with its licence and its notices (MakeAcknowledgments.swift). Run by the app
# target's script phase. It fails the build when a licence is not one that about.toml accepts,
# a licence text cannot be found or a template's placeholder would reach the app, so that
# nothing ships without its notice.
set -eu

# Xcode gives scripts a short PATH. Cargo is where rustup or Homebrew's rustup put it.
PATH="${CARGO_HOME:-$HOME/.cargo}/bin:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
if ! command -v cargo-about >/dev/null; then
    echo "error: cargo-about was not found. Install it with \`brew install cargo-about\` (see README.md)." >&2
    exit 1
fi

# The Rust packages of the word index, listed by cargo-about.
cd "$SRCROOT/Packages/WordIndex"

set --
platforms=""
for architecture in $ARCHS; do
    case "$architecture" in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
        *) echo "error: no Rust target for architecture $architecture" >&2; exit 1 ;;
    esac
    set -- "$@" --target "$target"
    platforms="$platforms --filter-platform $target"
done

# Licence texts are read from the packages' own files only, never from a web service, so the
# same lock file always gives the same acknowledgments.
listing="$TARGET_TEMP_DIR/CargoAbout.json"
cargo fetch --locked
cargo about generate --offline --locked --fail "$@" --format json \
    --config "$SRCROOT/Scripts/Acknowledgments/about.toml" --output-file "$listing"
# Which packages the word index takes itself and which come with them, from Cargo's graph.
graph="$TARGET_TEMP_DIR/CargoMetadata.json"
# shellcheck disable=SC2086
cargo metadata --locked --offline --format-version 1 $platforms > "$graph"

xcrun swift "$SRCROOT/Scripts/Acknowledgments/MakeAcknowledgments.swift" \
    --cargo-about "$listing" --cargo-metadata "$graph" --bom "$SRCROOT/bom.json" --accepted "$SRCROOT/Scripts/Acknowledgments/about.toml" \
    --repository "$SRCROOT" --output "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Acknowledgments.json"
