#!/bin/sh
# Compiles the word index for one architecture into one object file. Run by the build rule
# of the WordIndex target, whose source is Cargo.toml: Xcode runs it for each architecture it
# builds, archives the object into libWordIndex.a and links that into the app, in every action
# (build, test, archive, and the export of localizations, which runs no script phase).
#
# With `lto = "fat"` and one codegen unit, rustc writes the crate, its packages and the
# standard library as one object; the system's compiler runtime gives the one builtin it calls.
# The dependency file names the Rust sources rustc read and the files that decide the build,
# so that Xcode runs the rule again only when one of them changes.
set -eu

# Xcode gives scripts a short PATH. Cargo is where rustup or Homebrew's rustup put it.
PATH="${CARGO_HOME:-$HOME/.cargo}/bin:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$PATH"
if ! command -v cargo >/dev/null; then
    echo "error: Cargo was not found. Install Rust with rustup (see README.md)." >&2
    exit 1
fi

# The app runs on Apple silicon only, the one target rust-toolchain.toml installs.
if [ "$CURRENT_ARCH" != arm64 ]; then
    echo "error: the word index is built for arm64 only, not $CURRENT_ARCH" >&2
    exit 1
fi

package="$INPUT_FILE_DIR"
# The rule's output, and its dependency file beside it, under the name the rule gives. rustc
# writes its own dependency file first, which is then written again for Xcode.
object="$SCRIPT_OUTPUT_FILE_0"
dependencies="${object%.o}.d"
rustc_dependencies="${object%.o}.rustc.d"
# rustc reads `--emit` as a list split at commas, so a path there cannot hold one.
case "$object" in
    *,*) echo "error: the build folder's path holds a comma, which rustc cannot take: $object" >&2; exit 1 ;;
esac
mkdir -p "$(dirname "$object")"
export CARGO_TARGET_DIR="$TARGET_TEMP_DIR/Cargo"
export MACOSX_DEPLOYMENT_TARGET

cd "$package"

# With WORD_INDEX_CACHE_DIR set (in Local.xcconfig, as a folder outside the build folder), an
# object built once is kept there under the digest of everything that decides it: the package's
# files, the compiler's version, the deployment target, and the settings by which Cargo and
# rustc can be told to build otherwise (their environment and Cargo's configuration files). A
# build folder that finds its digest there copies the object instead of compiling it, which
# takes a minute; the object holds no path of the build folder or of the checkout, so it is the
# same for every copy of the project. Any step of the digest that fails ends the build.
digest() {
    manifest="$(mktemp)"
    files="$(mktemp)"
    find Cargo.toml Cargo.lock rust-toolchain.toml build.sh src -type f > "$files" || return 1
    LC_ALL=C sort "$files" | while IFS= read -r file; do
        sum="$(shasum -a 256 < "$file")" || exit 1
        printf '%s %s\n' "$sum" "$file"
    done > "$manifest" || return 1
    rustc -vV >> "$manifest" || return 1
    printf '%s %s\n' "$MACOSX_DEPLOYMENT_TARGET" "$CURRENT_ARCH" >> "$manifest"
    env | grep -E '^(RUSTFLAGS|RUSTC|RUSTC_[A-Z_]*|CARGO_[A-Z_]*)=' | grep -v '^CARGO_TARGET_DIR=' | LC_ALL=C sort >> "$manifest"
    folder="$PWD"
    while :; do
        for config in "$folder/.cargo/config" "$folder/.cargo/config.toml"; do
            [ -f "$config" ] && { printf '%s\n' "$config"; cat "$config"; } >> "$manifest"
        done
        [ "$folder" = / ] && break
        folder="$(dirname "$folder")"
    done
    for config in "${CARGO_HOME:-$HOME/.cargo}/config" "${CARGO_HOME:-$HOME/.cargo}/config.toml"; do
        [ -f "$config" ] && { printf '%s\n' "$config"; cat "$config"; } >> "$manifest"
    done
    result="$(shasum -a 256 < "$manifest" | cut -c1-64)" || return 1
    rm -f "$manifest" "$files"
    [ ${#result} -eq 64 ] || return 1
    printf '%s\n' "$result"
}

cache_entry=
if [ -n "${WORD_INDEX_CACHE_DIR:-}" ]; then
    key="$(digest)" || { echo "error: the word index's inputs could not be read for its digest" >&2; exit 1; }
    cache_entry="$WORD_INDEX_CACHE_DIR/$key"
fi

if [ -n "$cache_entry" ] && [ -f "$cache_entry.o" ]; then
    cp "$cache_entry.d" "$rustc_dependencies"
    cp -c "$cache_entry.o" "$object" 2>/dev/null || cp "$cache_entry.o" "$object"
else
    cargo rustc --release --locked --target aarch64-apple-darwin --manifest-path "$INPUT_FILE_PATH" -- \
        --emit "obj=$object,dep-info=$rustc_dependencies"
    # Kept only if nothing it was built from changed while it was built, as a file saved in
    # the meantime would: the object would not be the one of the digest.
    if [ -n "$cache_entry" ] && [ "$(digest)" = "$key" ]; then
        # Each file is copied beside its place and renamed into it, the object last, so that a
        # build running at the same time finds a whole entry or none.
        mkdir -p "$WORD_INDEX_CACHE_DIR"
        for extension in d o; do
            source_file="$rustc_dependencies"; [ "$extension" = o ] && source_file="$object"
            staging="$(mktemp "$WORD_INDEX_CACHE_DIR/.staging.XXXXXX")"
            cp "$source_file" "$staging"
            mv -f "$staging" "$cache_entry.$extension"
        done
    fi
fi

# rustc names its sources relative to the package; Xcode reads the paths of a dependency
# file relative to the project, so they are written out in full. In a makefile a space is
# escaped with a backslash and a dollar sign is doubled; the list is split at the spaces that
# are not escaped.
escape() { printf '%s' "$1" | sed -e 's/\$/$$/g' -e 's/ /\\ /g'; }
space="$(printf '\001')"
sources="$(sed -n 's|^[^:]*\.o: *||p' "$rustc_dependencies" | sed -e "s/\\\\ /$space/g" -e 's/\$\$/$/g' |
    tr ' ' '\n' | tr "$space" ' ' | sed '/^$/d')"
if [ -z "$sources" ]; then
    echo "error: rustc's dependency file names no source for $object" >&2
    exit 1
fi
{
    printf '%s:' "$(escape "$object")"
    printf '%s\n' "$sources" | while IFS= read -r source; do
        case "$source" in /*) ;; *) source="$package/$source" ;; esac
        printf ' \\\n  %s' "$(escape "$source")"
    done
    for file in Cargo.lock rust-toolchain.toml build.sh; do
        printf ' \\\n  %s' "$(escape "$package/$file")"
    done
    printf '\n'
} > "$dependencies"
