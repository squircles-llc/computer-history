#!/bin/sh
# Lists the licences of the Swift packages the app resolves, read from the packages' own files,
# as JSON: { "licenses": [ cargo-about's shape ], "notices": { package: text } }. A package's
# licence files are those at its top level named LICENSE, LICENCE, COPYING or NOTICE, and every
# file in a top-level folder whose name holds "license". packages.json says, for each package,
# which of them apply to what the app builds, under which licence, with the checksum of the text
# that was read; the others are listed as not built, with the reason. It fails when a package is
# not in packages.json, when a licence file is in neither list, when a text differs from the one
# read (a new version: read it again and update the checksum), or when a licence is not one
# that about.toml accepts.
#
# Usage: swift-packages.sh <Package.resolved> <checkouts folder> <packages.json> <about.toml>
set -eu

resolved=$1
checkouts=$2
config=$3
accepted=$(sed -n 's/^accepted = \[\(.*\)\]/\1/p' "$4" | tr -d ' "' | tr ',' '\n')

fail() {
    echo "error: $*" >&2
    exit 1
}

result='{"licenses":[],"notices":{}}'
# The loops read lines from here-documents, not from pipes, so that they run in this shell and
# what they add to $result stays.
while IFS= read -r pin; do
    [ -n "$pin" ] || continue
    identity=$(printf '%s' "$pin" | jq -r '.identity')
    location=$(printf '%s' "$pin" | jq -r '.location')
    version=$(printf '%s' "$pin" | jq -r '.state.version // (.state.revision[0:7])')
    entry=$(jq -c --arg identity "$identity" '.packages[$identity] // empty' "$config")
    [ -n "$entry" ] || fail "the Swift package $identity is not in Acknowledgments/packages.json. Read its licence files and add it."
    name=$(printf '%s' "$entry" | jq -r '.name')
    folder="$checkouts/$(basename "$location" .git)"
    [ -d "$folder" ] || fail "the checkout of $name was not found at $folder."

    # Every licence file of the package must have been read.
    files=$(cd "$folder" && {
        find . -maxdepth 1 -type f \( -iname 'licen[cs]e*' -o -iname 'copying*' -o -iname 'notice*' \)
        find . -mindepth 1 -maxdepth 1 -type d -iname '*licen[cs]e*' -exec find {} -type f \;
    } | sed 's|^\./||' | sort)
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        printf '%s' "$entry" | jq -e --arg file "$file" \
            '([.licenses[].path, .notices[].path] | index($file)) != null or (.notBuilt | has($file))' >/dev/null ||
            fail "$name has the licence file $file, which Acknowledgments/packages.json does not list. Read it and list it."
    done <<FILES
$files
FILES

    items=$(printf '%s' "$entry" | jq -c '(.licenses[] | . + {kind: "license"}), (.notices[] | . + {kind: "notice"})')
    while IFS= read -r item; do
        [ -n "$item" ] || continue
        path=$(printf '%s' "$item" | jq -r '.path')
        [ -f "$folder/$path" ] || fail "$name has no file $path, which Acknowledgments/packages.json lists."
        checksum=$(shasum -a 256 "$folder/$path" | cut -d ' ' -f 1)
        [ "$checksum" = "$(printf '%s' "$item" | jq -r '.sha256')" ] ||
            fail "$name's $path is not the text that was read. Read it again and update its checksum in Acknowledgments/packages.json."
        part=$(printf '%s' "$item" | jq -r '.part // empty')
        label="$name $version${part:+ ($part)}"
        if [ "$(printf '%s' "$item" | jq -r '.kind')" = notice ]; then
            result=$(printf '%s' "$result" | jq --arg label "$label" --rawfile text "$folder/$path" '.notices += {($label): $text}')
            continue
        fi
        license=$(printf '%s' "$item" | jq -r '.license')
        printf '%s\n' "$accepted" | grep -qx "$license" ||
            fail "$name's $path is under $license, which Acknowledgments/about.toml does not accept."
        title=$(jq -r --arg license "$license" '.licenseNames[$license] // empty' "$config")
        [ -n "$title" ] || fail "Acknowledgments/packages.json gives no name for the licence $license."
        result=$(printf '%s' "$result" | jq --arg id "$license" --arg title "$title" --arg label "$name" --arg version "$version${part:+ ($part)}" \
            --rawfile text "$folder/$path" '.licenses += [{id: $id, name: $title, text: $text, used_by: [{crate: {name: $label, version: $version}}]}]')
    done <<ITEMS
$items
ITEMS
done <<PINS
$(jq -c '.pins[]' "$resolved")
PINS
printf '%s\n' "$result"
