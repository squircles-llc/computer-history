#!/bin/sh
# Validates a CycloneDX bill of materials against the JSON schema of its specification version,
# with cyclonedx-cli, the CycloneDX project's own tool, which carries the schemas. The tool is
# not kept in the repository. The bill of materials of this repository names its release: the
# component cyclonedx-cli, with the file for each platform as an external reference of the type
# distribution and the file's SHA-256. That file is downloaded into the folder given and used
# only when it has that checksum.
#
# Usage: validate-bom.sh <bom.json> <folder to keep the tool in>
set -eu

bom=$1
folder=$2
source=$(dirname "$0")/../bom.json

case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) asset=cyclonedx-linux-x64 ;;
    Darwin-arm64) asset=cyclonedx-osx-arm64 ;;
    *) asset=none ;;
esac
distribution=$(jq -c --arg asset "$asset" 'first(.components[] | select(.name == "cyclonedx-cli") | . as $tool
    | .externalReferences[] | select(.type == "distribution" and (.url | endswith("/" + $asset)))
    | {url, release: $tool.version, checksum: first(.hashes[] | select(.alg == "SHA-256") | .content)}) // empty' "$source")
[ -n "$distribution" ] || { echo "error: $source names no file of cyclonedx-cli for $(uname -s) on $(uname -m)." >&2; exit 1; }
url=$(printf '%s' "$distribution" | jq -r '.url')
release=$(printf '%s' "$distribution" | jq -r '.release')
checksum=$(printf '%s' "$distribution" | jq -r '.checksum')

sha256() {
    if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d ' ' -f 1
}

tool="$folder/$asset-$release"
if [ ! -f "$tool" ] || [ "$(sha256 "$tool")" != "$checksum" ]; then
    mkdir -p "$folder"
    curl -fsSL --max-time 300 -o "$tool" "$url"
    if [ "$(sha256 "$tool")" != "$checksum" ]; then
        rm -f "$tool"
        echo "error: the download of cyclonedx-cli $release does not have the checksum that $source names." >&2
        exit 1
    fi
    chmod +x "$tool"
fi

# The specification version is the file's own, so that the file is never checked against another.
version=$(jq -r '.specVersion' "$bom")
"$tool" validate --input-file "$bom" --input-format json --input-version "v$(printf '%s' "$version" | tr . _)" --fail-on-errors
