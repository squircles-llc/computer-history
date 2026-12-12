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
PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$PATH"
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
cargo rustc --release --locked --target aarch64-apple-darwin --manifest-path "$INPUT_FILE_PATH" -- \
    --emit "obj=$object,dep-info=$rustc_dependencies"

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
