#!/bin/sh
# Writes the notices of the open-source software built into the app into its resources, from
# the packages the build links: the Rust packages of the word index and the Swift packages. Run by the app target's script phase. It fails the build when a
# package's licence is not one that about.toml accepts or its licence text cannot be found, so
# that no package ships without its notice.
set -eu

# Xcode gives scripts a short PATH. Cargo is where rustup or Homebrew's rustup put it.
PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
if ! command -v cargo-about >/dev/null; then
    echo "error: cargo-about was not found. Install it with \`brew install cargo-about\` (see README.md)." >&2
    exit 1
fi

# The Rust packages of the word index, listed by cargo-about.
cd "$SRCROOT/WordIndex"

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
    --config "$SRCROOT/Acknowledgments/about.toml" --output-file "$listing"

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

# The Swift packages, from the checkouts Xcode resolved. They are in the folder SourcePackages
# beside Build in the derived data, which holds the intermediate files.
derived=$OBJROOT
while [ ! -d "$derived/SourcePackages/checkouts" ]; do
    [ "$derived" != / ] || { echo "error: the checkouts of the Swift packages were not found above $OBJROOT" >&2; exit 1; }
    derived=$(dirname "$derived")
done
swift="$TARGET_TEMP_DIR/SwiftPackages.json"
"$SRCROOT/Acknowledgments/swift-packages.sh" "$SRCROOT/App.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" \
    "$derived/SourcePackages/checkouts" "$SRCROOT/Acknowledgments/packages.json" "$SRCROOT/Acknowledgments/about.toml" > "$swift"
jq --slurpfile swift "$swift" '.licenses += $swift[0].licenses' "$listing" > "$listing.all"
notices=$(printf '%s' "$notices" | jq --slurpfile swift "$swift" '. + $swift[0].notices')

jq -r --argjson notices "$notices" -f "$SRCROOT/Acknowledgments/Acknowledgments.jq" "$listing.all" \
    > "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Acknowledgments.html"
