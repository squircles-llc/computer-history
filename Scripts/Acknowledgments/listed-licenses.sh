#!/bin/sh
# Lists the licences that the bill of materials (bom.json, CycloneDX) records, as JSON:
# { "licenses": [ cargo-about's shape ], "notices": { source: text } }. Two kinds of component
# have their licence texts in the repository:
#
# - Swift packages the project takes by version. The texts of their licences are in
#   Scripts/Acknowledgments/PackageLicenses/, as the packages are not kept in the repository.
# - Source files copied from other projects. They keep their own licence and are in a folder of
#   their own, with the licence's text in a file named LICENSE, LICENCE, COPYING or NOTICE.
#   evidence.occurrences[].location names the folder.
# - Models, which are installed beside the app and not kept in the repository. The texts of
#   their licences are in Scripts/Acknowledgments/ModelLicenses/.
#
# For each such component:
#
#   pedigree.ancestors[0]                    the project, and as its version the commit or revision used
#                                            (a package's own version where it is used as it is)
#   externalReferences of the type license   each licence file that was read, with its SHA-256
#   licenses[].license                       the licence's SPDX identifier, and as its url the file with its text
#
# A file that was read and that no licence names as its text is a notice, passed on as it is.
# Components under the same text are listed under it once. Paths are from the top of the
# repository. The script fails when a copied source's folder has a licence file that the
# component does not list, when a listed file is missing, when a text differs from the one
# read (read it again and update the checksum), or when a licence is not one that about.toml
# accepts.
#
# Usage: listed-licenses.sh <repository folder> <bom.json> <about.toml>
set -eu

repository=$1
bom=$2
accepted=$(sed -n 's/^accepted = \[\(.*\)\]/\1/p' "$3" | tr -d ' "' | tr ',' '\n')

fail() {
    echo "error: $*" >&2
    exit 1
}

# The name a licence is shown under: the SPDX licence list's name for its identifier.
title() {
    case "$1" in
        MIT) echo "MIT License" ;;
        Apache-2.0) echo "Apache License 2.0" ;;
        BSD-2-Clause) echo "BSD 2-Clause \"Simplified\" License" ;;
        BSD-3-Clause) echo "BSD 3-Clause \"New\" or \"Revised\" License" ;;
        Zlib) echo "zlib License" ;;
        Unicode-3.0) echo "Unicode License v3" ;;
        *) fail "listed-licenses.sh has no name for the licence $1." ;;
    esac
}

result='{"licenses":[],"notices":{}}'
# The loops read lines from here-documents, not from pipes, so that they run in this shell and
# what they add to $result stays.
while IFS= read -r source; do
    [ -n "$source" ] || continue
    name=$(printf '%s' "$source" | jq -r '.pedigree.ancestors[0].name // .name')
    version=$(printf '%s' "$source" | jq -r '.pedigree.ancestors[0].version // .version // "" | .[0:7]')
    [ -n "$version" ] || fail "bom.json does not say which commit or version of $name is used."

    # Every licence file of the component's folders must have been read.
    while IFS= read -r location; do
        [ -n "$location" ] || continue
        [ -d "$repository/$location" ] || fail "the folder of $name was not found at $repository/$location."
        files=$(cd "$repository" && find "$location" -type f \( -iname 'licen[cs]e*' -o -iname 'copying*' -o -iname 'notice*' \) | sort)
        while IFS= read -r file; do
            [ -n "$file" ] || continue
            printf '%s' "$source" | jq -e --arg file "$file" 'any(.externalReferences[]?; .type == "license" and .url == $file)' >/dev/null ||
                fail "$name has the licence file $file, which bom.json does not list. Read it and list it."
        done <<FILES
$files
FILES
    done <<LOCATIONS
$(printf '%s' "$source" | jq -r '.evidence.occurrences[]?.location')
LOCATIONS

    while IFS= read -r item; do
        [ -n "$item" ] || continue
        path=$(printf '%s' "$item" | jq -r '.url')
        [ -f "$repository/$path" ] || fail "$name has no file $path, which bom.json lists."
        checksum=$(shasum -a 256 "$repository/$path" | cut -d ' ' -f 1)
        [ "$checksum" = "$(printf '%s' "$item" | jq -r 'first(.hashes[]? | select(.alg == "SHA-256") | .content) // ""')" ] ||
            fail "$name's $path is not the text that was read. Read it again and update its checksum in bom.json."
        license=$(printf '%s' "$source" | jq -r --arg path "$path" 'first(.licenses[]?.license | select(.url == $path) | .id) // ""')
        if [ -z "$license" ]; then
            result=$(printf '%s' "$result" | jq --arg label "$name $version" --rawfile text "$repository/$path" '.notices += {($label): $text}')
            continue
        fi
        printf '%s\n' "$accepted" | grep -qx "$license" ||
            fail "$name's $path is under $license, which Scripts/Acknowledgments/about.toml does not accept."
        heading=$(title "$license")
        result=$(printf '%s' "$result" | jq --arg id "$license" --arg title "$heading" --arg label "$name" --arg version "$version" \
            --rawfile text "$repository/$path" '.licenses += [{id: $id, name: $title, text: $text, used_by: [{crate: {name: $label, version: $version}}]}]')
    done <<ITEMS
$(printf '%s' "$source" | jq -c '.externalReferences[]? | select(.type == "license")')
ITEMS
done <<SOURCES
$(jq -c '.components[] | select(any(.externalReferences[]?; .type == "license"))' "$bom")
SOURCES
printf '%s' "$result" | jq '.licenses |= (group_by([.id, .text]) | map(.[0] + {used_by: (map(.used_by[]) | unique_by(.crate))}))'

