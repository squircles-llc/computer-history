#!/bin/sh
# Writes the notices of the open-source software built into the app into its resources: the
# Rust packages of the word index, the source files copied from other projects and the models
# the app runs. Run by the app target's script phase. It fails the build when a licence is not one that about.toml
# accepts or a licence text cannot be found, so that nothing ships without its notice.
set -eu

# Xcode gives scripts a short PATH. Cargo is where rustup or Homebrew's rustup put it.
PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
if ! command -v cargo-about >/dev/null; then
    echo "error: cargo-about was not found. Install it with \`brew install cargo-about\` (see README.md)." >&2
    exit 1
fi

# The Rust packages of the word index, listed by cargo-about.
cd "$SRCROOT/Packages/WordIndex"

set --
for architecture in $ARCHS; do
    case "$architecture" in
        arm64) set -- "$@" --target aarch64-apple-darwin ;;
        x86_64) set -- "$@" --target x86_64-apple-darwin ;;
        *) echo "error: no Rust target for architecture $architecture" >&2; exit 1 ;;
    esac
done

# Licence texts are read from the packages' own files only, never from a web service, so the
# same lock file always gives the same notices.
listing="$TARGET_TEMP_DIR/Acknowledgments.json"
cargo fetch --locked
cargo about generate --offline --locked --fail "$@" --format json \
    --config "$SRCROOT/Scripts/Acknowledgments/about.toml" --output-file "$listing"

# The Apache License asks for a package's NOTICE file to be passed on with it; cargo-about
# does not read those files.
notices='{}'
jq -r '.crates[].package | "\(.name) \(.version)\t\(.manifest_path)"' "$listing" |
while IFS="$(printf '\t')" read -r package manifest; do
    for file in "$(dirname "$manifest")"/NOTICE*; do
        if [ -f "$file" ]; then printf '%s\t%s\n' "$package" "$file"; fi
    done
done > "$TARGET_TEMP_DIR/Notices.tsv"
while IFS="$(printf '\t')" read -r package file; do
    notices=$(printf '%s' "$notices" | jq --arg package "$package" --rawfile text "$file" '. + {($package): $text}')
done < "$TARGET_TEMP_DIR/Notices.tsv"

# The source files copied into the app's sources from other projects, and the models.
copied="$TARGET_TEMP_DIR/ListedLicenses.json"
"$SRCROOT/Scripts/Acknowledgments/listed-licenses.sh" "$SRCROOT" "$SRCROOT/bom.json" \
    "$SRCROOT/Scripts/Acknowledgments/about.toml" > "$copied"
jq --slurpfile copied "$copied" '.licenses += $copied[0].licenses' "$listing" > "$listing.all"
notices=$(printf '%s' "$notices" | jq --slurpfile copied "$copied" '. + $copied[0].notices')

jq -r --argjson notices "$notices" -f "$SRCROOT/Scripts/Acknowledgments/Acknowledgments.jq" "$listing.all" \
    > "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Acknowledgments.html"
