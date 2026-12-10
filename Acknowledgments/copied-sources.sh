#!/bin/sh
# Lists the licences of the source files copied into the repository from other projects, as
# JSON: { "licenses": [ cargo-about's shape ], "notices": { source: text } }. Copied files
# keep their own licence and are in a folder of their own, with the licence's text in a file
# named LICENSE, LICENCE, COPYING or NOTICE and the commit copied in another.
# copied-sources.json says, for each project copied from, that folder, the file in it that
# holds the commit, and which licence files were read, under which licence, with the checksum
# of each text. It fails when a folder has a licence file that copied-sources.json does not
# list, when a listed file is missing, when a text differs from the one read (read it again
# and update the checksum), or when a licence is not one that about.toml accepts.
#
# Usage: copied-sources.sh <repository folder> <copied-sources.json> <about.toml>
set -eu

repository=$1
config=$2
accepted=$(sed -n 's/^accepted = \[\(.*\)\]/\1/p' "$3" | tr -d ' "' | tr ',' '\n')

fail() {
    echo "error: $*" >&2
    exit 1
}

result='{"licenses":[],"notices":{}}'
# The loops read lines from here-documents, not from pipes, so that they run in this shell and
# what they add to $result stays.
while IFS= read -r source; do
    [ -n "$source" ] || continue
    name=$(printf '%s' "$source" | jq -r '.name')
    folder=$repository/$(printf '%s' "$source" | jq -r '.folder')
    [ -d "$folder" ] || fail "the folder of $name was not found at $folder."
    commit=$folder/$(printf '%s' "$source" | jq -r '.commit')
    [ -f "$commit" ] || fail "$name has no file $(basename "$commit"), which Acknowledgments/copied-sources.json names for the commit copied."
    version=$(head -n 1 "$commit" | cut -c 1-7)

    # Every licence file of the folder must have been read.
    files=$(cd "$folder" && find . -type f \( -iname 'licen[cs]e*' -o -iname 'copying*' -o -iname 'notice*' \) | sed 's|^\./||' | sort)
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        printf '%s' "$source" | jq -e --arg file "$file" '[.licenses[].path, .notices[].path] | index($file) != null' >/dev/null ||
            fail "$name has the licence file $file, which Acknowledgments/copied-sources.json does not list. Read it and list it."
    done <<FILES
$files
FILES

    items=$(printf '%s' "$source" | jq -c '(.licenses[] | . + {kind: "license"}), (.notices[] | . + {kind: "notice"})')
    while IFS= read -r item; do
        [ -n "$item" ] || continue
        path=$(printf '%s' "$item" | jq -r '.path')
        [ -f "$folder/$path" ] || fail "$name has no file $path, which Acknowledgments/copied-sources.json lists."
        checksum=$(shasum -a 256 "$folder/$path" | cut -d ' ' -f 1)
        [ "$checksum" = "$(printf '%s' "$item" | jq -r '.sha256')" ] ||
            fail "$name's $path is not the text that was read. Read it again and update its checksum in Acknowledgments/copied-sources.json."
        if [ "$(printf '%s' "$item" | jq -r '.kind')" = notice ]; then
            result=$(printf '%s' "$result" | jq --arg label "$name $version" --rawfile text "$folder/$path" '.notices += {($label): $text}')
            continue
        fi
        license=$(printf '%s' "$item" | jq -r '.license')
        printf '%s\n' "$accepted" | grep -qx "$license" ||
            fail "$name's $path is under $license, which Acknowledgments/about.toml does not accept."
        title=$(jq -r --arg license "$license" '.licenseNames[$license] // empty' "$config")
        [ -n "$title" ] || fail "Acknowledgments/copied-sources.json gives no name for the licence $license."
        result=$(printf '%s' "$result" | jq --arg id "$license" --arg title "$title" --arg label "$name" --arg version "$version" \
            --rawfile text "$folder/$path" '.licenses += [{id: $id, name: $title, text: $text, used_by: [{crate: {name: $label, version: $version}}]}]')
    done <<ITEMS
$items
ITEMS
done <<SOURCES
$(jq -c '.sources[]' "$config")
SOURCES
printf '%s\n' "$result"
